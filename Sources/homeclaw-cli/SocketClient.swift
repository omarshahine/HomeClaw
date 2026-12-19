import Foundation
import Synchronization

/// A runtime failure reported by HomeClaw (not found, unreachable, HomeKit error).
/// Unlike `ValidationError`, ArgumentParser prints only the message for this, with no
/// usage block, and exits 1: the arguments were fine, the operation failed.
struct CommandFailure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Connects to the HomeClaw app via Unix domain socket.
enum SocketClient {
    // getpwuid returns shared storage. Resolve this fallback once even when
    // multiple MCP requests arrive concurrently, but check existence per call.
    private static let fallbackPath: String? = {
        guard let pw = getpwuid(getuid()) else { return nil }
        return String(cString: pw.pointee.pw_dir) + "/Library/Group Containers/group.com.shahine.homeclaw/homeclaw.sock"
    }()

    static var socketPaths: [String] {
        let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.shahine.homeclaw"
        )?.appendingPathComponent("homeclaw.sock").path
        var paths: [String] = []
        if let group { paths.append(group) }
        if let fallbackPath, fallbackPath != group { paths.append(fallbackPath) }
        paths.append("/tmp/homeclaw.sock")
        return paths
    }

    static var socketPath: String {
        socketPaths.first { FileManager.default.fileExists(atPath: $0) } ?? "/tmp/homeclaw.sock"
    }

    struct CLIRequest: Codable {
        let command: String
        var args: [String: String]?
    }

    struct CLIResponse: Codable {
        let success: Bool
        let data: AnyCodable?
        let error: String?
        let errorCode: String?

        enum CodingKeys: String, CodingKey {
            case success, data, error
            case errorCode = "error_code"
        }
    }

    enum ClientError: Error, LocalizedError {
        case appNotRunning
        case connectionFailed(String)
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .appNotRunning:
                "HomeClaw is not running. Launch the app first."
            case .connectionFailed(let reason):
                "Connection failed: \(reason)"
            case .invalidResponse:
                "Invalid response from app"
            }
        }
    }

    /// Sends a command with string args to the running app and returns the response.
    static func send(command: String, args: [String: String]? = nil) throws -> CLIResponse {
        var anyArgs: [String: Any]?
        if let args { anyArgs = args }
        return try sendAny(command: command, args: anyArgs)
    }

    /// Sends a command with mixed-type args (supports arrays) to the running app.
    static func sendAny(command: String, args: [String: Any]? = nil) throws -> CLIResponse {
        var request: [String: Any] = ["command": command]
        if let args { request["args"] = args }
        let data = try exchange(JSONSerialization.data(withJSONObject: request), paths: [socketPath])
        return try JSONDecoder().decode(CLIResponse.self, from: data)
    }

    private static func connectionError(_ code: Int32) -> ClientError {
        switch code {
        case ENOENT, ECONNREFUSED: return .appNotRunning
        default: return .connectionFailed(String(cString: strerror(code)))
        }
    }

    static func validateSocket(_ path: String, owner: uid_t = getuid()) throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { throw connectionError(errno) }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == owner else {
            throw ClientError.connectionFailed("Refusing untrusted HomeClaw socket")
        }
    }

    final class ExchangeCancellation: Sendable {
        private let cancelled = Mutex(false)

        func cancel() {
            cancelled.withLock { $0 = true }
        }

        fileprivate func check() throws {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
        }

        // Serialize cancellation with the first nonblocking send.
        fileprivate func beforeDispatch(_ send: () -> Int) throws -> Int {
            try cancelled.withLock {
                if $0 { throw CancellationError() }
                return send()
            }
        }
    }

    /// One request per connection. Never retry a dispatched write.
    static func exchange(
        _ request: Data, paths: [String], timeout: Duration? = nil, cancellation: ExchangeCancellation? = nil
    ) throws -> Data {
        let deadline = (timeout ?? (cancellation == nil ? nil : .seconds(30))).map { ContinuousClock.now + $0 }
        for path in paths {
            try cancellation?.check()
            do {
                return try exchange(request, path: path, deadline: deadline, expectedPeerUID: getuid(),
                                    cancellation: cancellation)
            } catch ClientError.appNotRunning {
                // Only ENOENT/ECONNREFUSED before dispatch may select another listener.
                continue
            }
        }
        throw ClientError.appNotRunning
    }

    static func exchange(
        _ request: Data, path: String, deadline: ContinuousClock.Instant?, expectedPeerUID: uid_t,
        cancellation: ExchangeCancellation? = nil
    ) throws -> Data {
        try validateSocket(path)
        // Create Unix socket
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ClientError.connectionFailed("Cannot create socket")
        }
        defer { close(fd) }

        if deadline != nil, fcntl(fd, F_SETFL, O_NONBLOCK) < 0 {
            throw ClientError.connectionFailed("Cannot configure socket")
        }

        // One deadline across connect, partial sends and all response chunks.
        func wait(_ events: Int32, cancellation: ExchangeCancellation? = nil) throws {
            guard let deadline else { return }
            var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
            while true {
                try cancellation?.check()
                let remaining = (deadline - ContinuousClock.now).components
                let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
                guard ms > 0 else { throw CommandFailure("HomeClaw request timed out") }
                // Bound the poll interval while a request can still be cancelled.
                let timeout = cancellation == nil ? ms : min(ms, 25)
                let result = poll(&descriptor, 1, Int32(clamping: timeout))
                if result > 0 { return }
                if result < 0 && errno != EINTR { throw ClientError.connectionFailed("Socket poll failed") }
            }
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            throw ClientError.connectionFailed("Socket path too long")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            path.withCString { cstr in
                _ = memcpy(ptr, cstr, path.utf8.count)
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        if connectResult != 0 {
            guard errno == EINPROGRESS else { throw connectionError(errno) }
            try wait(POLLOUT, cancellation: cancellation)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else {
                throw ClientError.connectionFailed("Cannot check socket connection")
            }
            guard error == 0 else { throw connectionError(error) }
        }

        // The path can be rebound after lstat. Authenticate the connected
        // listener before sending any arguments, including webhook credentials.
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == expectedPeerUID else {
            throw ClientError.connectionFailed("Refusing untrusted HomeClaw socket peer")
        }

        var requestData = request
        requestData.append(UInt8(ascii: "\n"))
        try requestData.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                try wait(POLLOUT, cancellation: offset == 0 ? cancellation : nil)
                let send = { Darwin.send(fd, buffer.baseAddress! + offset, buffer.count - offset, 0) }
                // Once dispatch starts, finish the frame and wait for its outcome.
                let n = if offset == 0, let cancellation {
                    try cancellation.beforeDispatch(send)
                } else {
                    send()
                }
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw ClientError.connectionFailed("Socket write failed") }
                offset += n
            }
        }

        // Read response — loop until we see a trailing newline delimiter.
        // Responses can be large (100s of KB for full accessory lists).
        var responseData = Data()
        let bufferSize = 65536
        var buffer = [UInt8](repeating: 0, count: bufferSize)

        while true {
            try wait(POLLIN)
            let bytesRead = recv(fd, &buffer, bufferSize, 0)
            if bytesRead < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard bytesRead > 0 else { throw ClientError.invalidResponse }
            responseData.append(contentsOf: buffer[..<bytesRead])
            // The response is newline-terminated; check if we've received the end
            if responseData.last == UInt8(ascii: "\n") { break }
        }

        return responseData
    }
}

// MARK: - AnyCodable (shared with app)

struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) { self.value = value }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let str = try? container.decode(String.self) { value = str }
        else if let int = try? container.decode(Int.self) { value = int }
        else if let double = try? container.decode(Double.self) { value = double }
        else if let bool = try? container.decode(Bool.self) { value = bool }
        else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues(\.value)
        } else if let arr = try? container.decode([AnyCodable].self) {
            value = arr.map(\.value)
        } else {
            value = NSNull()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case let str as String: try container.encode(str)
        case let int as Int: try container.encode(int)
        case let double as Double: try container.encode(double)
        case let bool as Bool: try container.encode(bool)
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        case let arr as [Any]:
            try container.encode(arr.map { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }
}
