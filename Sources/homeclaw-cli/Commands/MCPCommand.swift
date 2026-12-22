import ArgumentParser
import Foundation
import MCP

struct MCPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp", abstract: "Serve HomeClaw tools over MCP stdio"
    )

    // Exercise the signed CLI against an isolated App Group listener without
    // replacing the running app's socket or accepting arbitrary filesystem paths.
    @Option(help: .hidden) var testSocketID: UInt64?
    @Flag(help: .hidden) var relayCapabilities = false

    func run() throws {
        if relayCapabilities {
            print("migration-preview-guard")
            return
        }
        let socketID = testSocketID
        Task.detached {
            do {
                try await Self.serve(testSocketID: socketID)
                Self.exit()
            } catch {
                Self.exit(withError: error)
            }
        }
        dispatchMain()
    }

    private static func serve(testSocketID: UInt64?) async throws {
        let testPath: String?
        if let testSocketID {
            #if SWIFT_PACKAGE && DEBUG
            // CI's package build has no App Group entitlement. Keep its
            // synthetic listener separate from every production socket.
            testPath = "/tmp/homeclaw-mcp-\(getuid())-\(testSocketID).sock"
            #else
            guard let group = FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: "group.com.shahine.homeclaw"
            ) else { throw SocketClient.ClientError.appNotRunning }
            testPath = group.appendingPathComponent("mcp-\(testSocketID).sock").path
            #endif
        } else {
            testPath = nil
        }

        let server = await Self.makeServer { request in
            try await exchange(request, paths: testPath.map { [$0] } ?? SocketClient.socketPaths)
        }
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
    }

    static func exchange(_ request: Data, paths: [String]) async throws -> Data {
        let cancellation = SocketClient.ExchangeCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Keep blocking socket I/O off the SDK's cooperative executor.
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try SocketClient.exchange(
                            request, paths: paths, timeout: .seconds(30), cancellation: cancellation
                        )
                    })
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private struct Reply<T: Decodable>: Decodable {
        let success: Bool
        let data: T?
        let error: String?
        let error_code: String?
    }

    static func makeServer(exchange: @escaping @Sendable (Data) async throws -> Data) async -> Server {
        let server = Server(name: "homeclaw", version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
        await server.setHandler(for: ListTools.self) { _, _ in
            do {
                let data = try await exchange(Data(#"{"command":"mcp_tools"}"#.utf8))
                let reply = try JSONDecoder().decode(Reply<[Tool]>.self, from: data)
                guard reply.success, let tools = reply.data else {
                    throw CommandFailure(reply.error ?? "Invalid tool list from HomeClaw")
                }
                return .init(tools: tools)
            } catch SocketClient.ClientError.appNotRunning {
                // Clients may discover tools before the app starts at login.
                let tools = try JSONDecoder().decode([Tool].self, from: MCPToolDescriptors.allToolsJSON)
                return .init(tools: tools)
            } catch {
                throw MCPError.internalError(error.localizedDescription)
            }
        }
        await server.setHandler(for: CallTool.self) { params, _ in
            do {
                let arguments = params.arguments ?? [:]
                if let dryRun = arguments["dry_run"] {
                    let action = arguments["action"]?.stringValue
                    let legacy = MCPToolDescriptors.acceptsLegacyDryRun(tool: params.name, action: action)
                    guard dryRun == .bool(true) || dryRun == .bool(false)
                            || (legacy && (dryRun == .string("true") || dryRun == .string("false"))) else {
                        throw CommandFailure("dry_run must be a boolean")
                    }
                    if dryRun == .bool(true) || dryRun == .string("true") {
                        guard MCPToolDescriptors.allowsDryRun(tool: params.name, action: action) else {
                            throw CommandFailure(MCPToolDescriptors.unsupportedDryRun)
                        }
                        // Older relay apps can ignore dry_run for migrations.
                        if params.name == "homekit_automations", action == "migrate_actions",
                           arguments["apply"] == .bool(true) || arguments["apply"] == .string("true") {
                            throw CommandFailure("apply and dry_run cannot both be true")
                        }
                    }
                }
                let request: Value = [
                    "command": "mcp_call",
                    "args": ["name": .string(params.name), "arguments": .object(arguments)],
                ]
                let data = try await exchange(JSONEncoder().encode(request))
                let reply = try JSONDecoder().decode(Reply<Value>.self, from: data)
                guard reply.success else {
                    let message = reply.error ?? "Unknown error from HomeClaw"
                    let details: Value? = reply.error_code.map { ["error": .string(message), "error_code": .string($0)] }
                    return .init(content: [.text(message)], structuredContent: details, isError: true)
                }
                guard let value = reply.data else { throw SocketClient.ClientError.invalidResponse }
                if case .string(let text) = value { return .text(text) }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
                return .text(String(decoding: try encoder.encode(value), as: UTF8.self))
            } catch {
                return .text(error.localizedDescription, isError: true)
            }
        }
        return server
    }
}
