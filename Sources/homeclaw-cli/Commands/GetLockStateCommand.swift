import ArgumentParser
import Foundation

struct GetLockState: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get-lock-state",
        abstract: "Read one lock service's current bolt state (six-second read timeout, two seconds when HomeKit reports offline, read-only)"
    )

    @Argument(help: "Accessory UUID") var accessory: String
    @Option(name: .long, help: "Exact home UUID (required)") var home: String
    @Option(name: .long, help: "Exact LockMechanism service UUID (required)") var serviceID: String
    @Flag(name: .long, help: "Output JSON, including read attestation and last-known labels") var json = false

    func run() throws {
        for value in [accessory, home, serviceID] {
            guard UUID(uuidString: value) != nil else { throw ValidationError("Accessory, home and service IDs must be UUIDs") }
        }
        let response = try SocketClient.send(command: "get_lock_state", args: [
            "id": accessory, "home_id": home, "service_id": serviceID,
        ])
        guard response.success else { throw CommandFailure(response.error ?? "Lock state read failed") }
        guard let detail = response.data?.value as? [String: Any] else { throw CommandFailure("Invalid lock state response") }
        // JSON preserves failed-read reports for callers. Never hide their
        // last-known values behind a successful-looking human state string.
        if shouldOutputJSON(json) { printJSON(detail); return }
        let services = detail["services"] as? [[String: Any]] ?? []
        for service in services {
            for row in service["characteristics"] as? [[String: Any]] ?? [] {
                let name = row["name"] as? String ?? "unknown"
                let value = row["value"] as? String ?? "unknown"
                let read = row["read"] as? [String: Any]
                let source = read?["observed_at"] as? String ?? "last-known, not confirmed"
                print("\(name): \(value) (\(source))")
            }
        }
        try Self.checkHumanRead(detail)
    }

    static func checkHumanRead(_ detail: [String: Any]) throws {
        guard detail["refreshed"] as? Bool == true else {
            throw CommandFailure("Current lock state could not be confirmed")
        }
    }
}
