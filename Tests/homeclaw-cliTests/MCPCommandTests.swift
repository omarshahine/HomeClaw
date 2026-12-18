import Foundation
import MCP
import Testing
@testable import homeclaw_cli

@Suite("Swift MCP stdio relay")
struct MCPCommandTests {
    @Test func listCallAndCodedError() async throws {
        let server = await MCPCommand.makeServer { data in
            let message = try JSONDecoder().decode(Value.self, from: data)
            switch message {
            case ["command": "mcp_tools"]:
                return Data(#"{"success":true,"data":[{"name":"fixture","inputSchema":{"type":"object"}}]}"#.utf8)
            case ["command": "mcp_call", "args": ["name": "fixture", "arguments": ["dry_run": true, "items": [1, "two"]]]]:
                return Data(#"{"success":true,"data":{"ready":true}}"#.utf8)
            case ["command": "mcp_call", "args": ["name": "fixture", "arguments": [:]]]:
                return Data(#"{"success":false,"error":"unverified","error_code":"write_unknown"}"#.utf8)
            default:
                Issue.record("Unexpected relay envelope")
                throw SocketClient.ClientError.invalidResponse
            }
        }
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        let client = Client(name: "fixture", version: "1")
        _ = try await client.connect(transport: local)
        let list = try await client.listTools()
        #expect(list.tools.map(\.name) == ["fixture"])
        let ok = try await client.callTool(name: "fixture", arguments: ["dry_run": true, "items": [1, "two"]])
        #expect(!ok.isError)
        let text = try #require(ok.content.first?.textValue)
        #expect(try JSONDecoder().decode(Value.self, from: Data(text.utf8)) == ["ready": true])
        let failed = try await client.callTool(name: "fixture")
        #expect(failed.isError)
        #expect(failed.content.first?.textValue == "unverified")
        #expect(failed.structuredContent == ["error": "unverified", "error_code": "write_unknown"])
        await client.disconnect()
        await server.stop()
    }

    @Test func socketTrustAndDeadline() throws {
        let path = "/tmp/\(UUID().uuidString)"
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &address.sun_path) { ptr in
            path.withCString { _ = memcpy(ptr, $0, path.utf8.count) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0)
        defer { unlink(path) }
        try #require(listen(fd, 1) == 0)
        try SocketClient.validateSocket(path)
        #expect(throws: SocketClient.ClientError.self) { try SocketClient.validateSocket(path, owner: getuid() &+ 1) }
        #expect(throws: SocketClient.ClientError.self) { try SocketClient.validateSocket("/dev/null") }
        try #require(symlink(path, path + ".link") == 0)
        defer { unlink(path + ".link") }
        #expect(throws: SocketClient.ClientError.self) { try SocketClient.validateSocket(path + ".link") }
        #expect(throws: CommandFailure.self) {
            _ = try SocketClient.exchange(Data("{}".utf8), path: path, timeout: .milliseconds(50))
        }
    }

    @Test func spawnedCLIHandlesHandshakeAndEOF() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/homeclaw-cli")
        let input = Pipe(), output = Pipe()
        process.arguments = ["mcp"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let request = #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"fixture","version":"1"}}}"#
        try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
        var descriptor = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        try #require(poll(&descriptor, 1, 10000) > 0)
        try input.fileHandleForWriting.close()
        let data = try #require(try output.fileHandleForReading.readToEnd())
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let response = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try #require(response["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-11-25")
        #expect((result["capabilities"] as? [String: Any])?["tools"] != nil)
    }
}
