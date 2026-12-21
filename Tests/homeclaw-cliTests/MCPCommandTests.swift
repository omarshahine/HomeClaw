import Foundation
import MCP
import Synchronization
import Testing
@testable import homeclaw_cli

@Suite("Swift MCP stdio relay")
struct MCPCommandTests {
    @Test func rejectsMigrationFlagConflictsBeforeRelay() async throws {
        let server = await MCPCommand.makeServer { data in
            let message = try JSONDecoder().decode(Value.self, from: data)
            let envelope = message.objectValue?["args"]?.objectValue
            let arguments = envelope?["arguments"]?.objectValue
            #expect(arguments?["apply"] == .bool(true))
            #expect(arguments?["dry_run"] == .bool(false))
            return Data(#"{"success":true,"data":"forwarded"}"#.utf8)
        }
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        let client = Client(name: "fixture", version: "1")
        _ = try await client.connect(transport: local)

        for apply: Value in [.bool(true), .string("true")] {
            let result = try await client.callTool(
                name: "homekit_automations", arguments: ["action": "migrate_actions", "apply": apply, "dry_run": true]
            )
            #expect(result.isError)
            #expect(result.content.first?.textValue == "apply and dry_run cannot both be true")
        }
        let malformed = try await client.callTool(
            name: "homekit_automations", arguments: ["action": "migrate_actions", "apply": true, "dry_run": "true"]
        )
        #expect(malformed.isError)
        #expect(malformed.content.first?.textValue == "dry_run must be a boolean")
        let allowed = try await client.callTool(
            name: "homekit_automations", arguments: ["action": "migrate_actions", "apply": true, "dry_run": false]
        )
        #expect(!allowed.isError)
        #expect(allowed.content.first?.textValue == "forwarded")
        await client.disconnect()
        await server.stop()
    }

    @Test func listCallAndCodedError() async throws {
        let server = await MCPCommand.makeServer { data in
            let message = try JSONDecoder().decode(Value.self, from: data)
            switch message {
            case ["command": "mcp_tools"]:
                return Data(#"{"success":true,"data":[{"name":"fixture","inputSchema":{"type":"object"}}]}"#.utf8)
            case ["command": "mcp_call", "args": ["name": "homekit_accessories", "arguments": ["action": "control", "dry_run": true]]]:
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
        let ok = try await client.callTool(name: "homekit_accessories", arguments: ["action": "control", "dry_run": true])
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

    @Test func rejectsUnsupportedWritePreviewsBeforeRelay() async throws {
        let server = await MCPCommand.makeServer { data in
            let message = try JSONDecoder().decode(Value.self, from: data)
            let arguments = message.objectValue?["args"]?.objectValue?["arguments"]?.objectValue
            #expect(arguments?["dry_run"] == .bool(false))
            return Data(#"{"success":true,"data":"forwarded"}"#.utf8)
        }
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        let client = Client(name: "fixture", version: "1")
        _ = try await client.connect(transport: local)

        for (tool, action) in [
            ("homekit_scenes", "trigger"), ("homekit_automations", "enable"),
            ("homekit_automations", "disable"), ("homekit_config", "set"),
            ("homekit_webhook", "setup"), ("homekit_webhook", "test"), ("homekit_webhook", "reset"),
        ] {
            let result = try await client.callTool(
                name: tool, arguments: ["action": .string(action), "dry_run": true]
            )
            #expect(result.isError)
            #expect(result.content.first?.textValue == "This tool action does not support dry_run")
        }
        let malformed = try await client.callTool(
            name: "homekit_accessories", arguments: ["action": "control", "dry_run": 1]
        )
        #expect(malformed.isError)
        #expect(malformed.content.first?.textValue == "dry_run must be a boolean")
        let allowed = try await client.callTool(
            name: "homekit_scenes", arguments: ["action": "trigger", "dry_run": false]
        )
        #expect(!allowed.isError)
        #expect(allowed.content.first?.textValue == "forwarded")
        await client.disconnect()
        await server.stop()
    }

    @Test func supportedWriteToolsRelayPreviewsWithoutApplying() async throws {
        let home = MockHome()
        let server = await MCPCommand.makeServer { try await home.exchange($0) }
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        let client = Client(name: "fixture", version: "1")
        _ = try await client.connect(transport: local)

        let previews = [
            ("homekit_accessories", "control"),
            ("homekit_scenes", "update"),
            ("homekit_manage", "create_room"),
            ("homekit_automations", "delete"),
        ]
        for (tool, action) in previews {
            let result = try await client.callTool(name: tool, arguments: ["action": .string(action), "dry_run": true])
            #expect(!result.isError)
            #expect(result.content.first?.textValue == "preview")
        }
        #expect(await home.previewedActions == previews.map { "\($0.0)/\($0.1)" })
        #expect(await home.writes == 0)
        await client.disconnect()
        await server.stop()
    }

    private actor MockHome {
        private(set) var previewedActions: [String] = []
        private(set) var writes = 0

        func exchange(_ data: Data) throws -> Data {
            let message = try JSONDecoder().decode(Value.self, from: data)
            let envelope = message.objectValue?["args"]?.objectValue
            let arguments = envelope?["arguments"]?.objectValue
            if arguments?["dry_run"] == .bool(true) {
                let tool = try #require(envelope?["name"]?.stringValue)
                let action = try #require(arguments?["action"]?.stringValue)
                previewedActions.append("\(tool)/\(action)")
                return Data(#"{"success":true,"data":"preview"}"#.utf8)
            }
            writes += 1
            return Data(#"{"success":true,"data":"applied"}"#.utf8)
        }
    }

    @Test func listsToolsBeforeAppStartsAndCallsAfterItConnects() async throws {
        let missingPath = "/tmp/\(UUID().uuidString)"
        let relay = StartingAppRelay(missingPath: missingPath)
        let server = await MCPCommand.makeServer { try await relay.exchange($0) }
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        let client = Client(name: "fixture", version: "1")
        _ = try await client.connect(transport: local)

        let list = try await client.listTools()
        let expected = try JSONDecoder().decode([Tool].self, from: MCPToolDescriptors.allToolsJSON)
        #expect(list.tools == expected)
        #expect(list.tools.contains { $0.name == "homekit_status" })
        let offline = try await client.callTool(name: "homekit_status")
        #expect(offline.isError)
        #expect(offline.content.first?.textValue == "HomeClaw is not running. Launch the app first.")

        await relay.start()
        let online = try await client.callTool(name: "homekit_status")
        #expect(!online.isError)
        #expect(online.content.first?.textValue == "ready")
        await client.disconnect()
        await server.stop()
    }

    private actor StartingAppRelay {
        let missingPath: String
        private var started = false

        init(missingPath: String) { self.missingPath = missingPath }

        func start() { started = true }

        func exchange(_ request: Data) throws -> Data {
            guard started else { return try SocketClient.exchange(request, paths: [missingPath]) }
            let message = try JSONDecoder().decode(Value.self, from: request)
            #expect(message == ["command": "mcp_call", "args": ["name": "homekit_status", "arguments": [:]]])
            return Data(#"{"success":true,"data":"ready"}"#.utf8)
        }
    }

    private func bindSocket(_ path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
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
        if bound != 0 { close(fd) }
        try #require(bound == 0)
        return fd
    }

    @Test func socketTrustAndDeadline() throws {
        let path = "/tmp/\(UUID().uuidString)"
        let fd = try bindSocket(path)
        defer { close(fd) }
        defer { unlink(path) }
        try #require(listen(fd, 1) == 0)
        try SocketClient.validateSocket(path)
        #expect(throws: SocketClient.ClientError.self) { try SocketClient.validateSocket(path, owner: getuid() &+ 1) }
        #expect(throws: SocketClient.ClientError.self) { try SocketClient.validateSocket("/dev/null") }
        try #require(symlink(path, path + ".link") == 0)
        defer { unlink(path + ".link") }
        #expect(throws: SocketClient.ClientError.self) { try SocketClient.validateSocket(path + ".link") }
        #expect(throws: SocketClient.ClientError.self) {
            _ = try SocketClient.exchange(Data("{}".utf8), paths: [path + ".link", path], timeout: .milliseconds(50))
        }
        #expect(throws: CommandFailure.self) {
            _ = try SocketClient.exchange(Data("{}".utf8), paths: [path, "/dev/null"], timeout: .milliseconds(50))
        }
    }

    @Test func mismatchedPeerReceivesNoRequestBytes() throws {
        let path = "/tmp/\(UUID().uuidString)"
        let listener = try bindSocket(path)
        defer { close(listener); unlink(path) }
        try #require(listen(listener, 1) == 0)
        try SocketClient.validateSocket(path)

        // Keep the path trusted but require a different identity on the connection.
        #expect(throws: SocketClient.ClientError.self) {
            _ = try SocketClient.exchange(
                Data("{}".utf8), path: path, deadline: .now + .seconds(1), expectedPeerUID: getuid() &+ 1
            )
        }
        try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
        let client = accept(listener, nil, nil)
        try #require(client >= 0)
        defer { close(client) }
        var byte: UInt8 = 0
        #expect(recv(client, &byte, 1, MSG_DONTWAIT) == 0)
    }

    @Test func cancelledMCPExchangeSendsNoRequestBytes() async throws {
        let path = "/tmp/\(UUID().uuidString)"
        let listener = try bindSocket(path)
        defer { close(listener); unlink(path) }
        try #require(listen(listener, 1) == 0)

        let exchange = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MCPCommand.exchange(Data(#"{"command":"mcp_call"}"#.utf8), paths: [path])
        }
        await #expect(throws: CancellationError.self) { try await exchange.value }

        try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
        let client = accept(listener, nil, nil)
        if client >= 0 {
            defer { close(client) }
            var byte: UInt8 = 0
            #expect(recv(client, &byte, 1, MSG_DONTWAIT) == 0)
        } else {
            #expect(errno == EAGAIN || errno == EWOULDBLOCK)
        }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingAfterRelayDispatchDoesNotSendAgain() async throws {
        let (received, signalReceived) = AsyncStream<Void>.makeStream()
        let (cancelled, signalCancelled) = AsyncStream<Void>.makeStream()
        let (replies, releaseReply) = AsyncStream<Void>.makeStream()
        defer { releaseReply.finish() }
        let replyReady = Task {
            var iterator = replies.makeAsyncIterator()
            _ = await iterator.next()
        }
        let sends = Mutex(0)
        let server = await MCPCommand.makeServer { data in
            let message = try JSONDecoder().decode(Value.self, from: data)
            if message == ["command": "mcp_tools"] {
                return Data(#"{"success":true,"data":[]}"#.utf8)
            }
            #expect(message.objectValue?["command"] == .string("mcp_call"))
            sends.withLock { $0 += 1 }
            await withTaskCancellationHandler {
                signalReceived.yield(())
                // Like a dispatched socket exchange, this still gets a reply.
                await replyReady.value
            } onCancel: {
                signalCancelled.yield(())
            }
            return Data(#"{"success":true,"data":"late reply"}"#.utf8)
        }
        let (local, remote) = InMemoryTransport.makePair()
        try await server.start(transport: remote)
        let client = Client(name: "fixture", version: "1")
        _ = try await client.connect(transport: local)

        let call = Task { try await client.callTool(name: "homekit_accessories", arguments: ["action": "control"]) }
        var receivedIterator = received.makeAsyncIterator()
        _ = await receivedIterator.next()
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }

        var cancelledIterator = cancelled.makeAsyncIterator()
        _ = await cancelledIterator.next()
        releaseReply.finish()
        #expect(try await client.listTools().tools.isEmpty)
        await client.disconnect()
        await server.stop()
        #expect(sends.withLock { $0 } == 1)
    }

    @Test func staleSocketFallsBackBeforeDispatch() throws {
        let path = "/tmp/\(UUID().uuidString)"
        let stale = path + ".stale"
        close(try bindSocket(stale))
        defer { unlink(stale) }
        let listener = try bindSocket(path)
        defer { close(listener); unlink(path) }
        try #require(listen(listener, 1) == 0)
        // Leave the fallback unanswered. The timeout ends the exchange, then
        // inspect the queued connection to prove the request reached it.
        let request = Data(#"{"command":"mcp_tools"}"#.utf8)
        #expect(throws: CommandFailure.self) {
            _ = try SocketClient.exchange(request, paths: [path + ".missing", stale, path], timeout: .milliseconds(100))
        }
        try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
        let client = accept(listener, nil, nil)
        try #require(client >= 0)
        defer { close(client) }
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = recv(client, &bytes, bytes.count, MSG_DONTWAIT)
        try #require(count > 0)
        #expect(Data(bytes.prefix(count)) == request + Data([10]))
    }

    @Test(.timeLimit(.minutes(1))) func cancellationAfterSocketDispatchLetsTheOriginalReplyFinish() async throws {
        let path = "/tmp/\(UUID().uuidString)"
        let listener = try bindSocket(path)
        defer { close(listener); unlink(path) }
        try #require(listen(listener, 1) == 0)
        let request = Data(#"{"command":"mcp_call"}"#.utf8)
        let response = Data("{\"success\":true,\"data\":\"fixture\"}\n".utf8)
        let exchange = Task { try await MCPCommand.exchange(request, paths: [path]) }
        defer { exchange.cancel() }

        var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        try #require(poll(&pending, 1, 3000) == 1)
        let peer = accept(listener, nil, nil)
        try #require(peer >= 0)
        defer { close(peer) }
        var noSignal: Int32 = 1
        try #require(setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0)

        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 128)
        while received.count < request.count + 1 {
            var readable = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            try #require(poll(&readable, 1, 3000) == 1)
            let count = recv(peer, &buffer, buffer.count, MSG_DONTWAIT)
            try #require(count > 0)
            received.append(contentsOf: buffer.prefix(count))
        }
        #expect(received == request + Data([10]))

        exchange.cancel()
        let sent = response.withUnsafeBytes { send(peer, $0.baseAddress, $0.count, 0) }
        try #require(sent == response.count)
        #expect(try await exchange.value == response)
        #expect(recv(peer, &buffer, buffer.count, MSG_DONTWAIT) == 0)
        #expect(poll(&pending, 1, 0) == 0)
    }

    private final class TestBundleMarker {}

    @Test func spawnedCLIHandlesHandshakeAndEOF() throws {
        let process = Process()
        process.executableURL = Bundle(for: TestBundleMarker.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("homeclaw-cli")
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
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
        // Bound shutdown as well as first output. Never block on readToEnd
        // while the child could still be holding the write end open.
        try #require(exited.wait(timeout: .now() + 10) == .success)
        let data = try #require(try output.fileHandleForReading.readToEnd())
        #expect(process.terminationStatus == 0)
        let response = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try #require(response["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-11-25")
        #expect((result["capabilities"] as? [String: Any])?["tools"] != nil)
    }
}
