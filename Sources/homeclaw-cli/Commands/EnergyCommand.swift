import ArgumentParser
import Foundation

struct Energy: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Read live power and available electrical measurements from a Matter accessory"
    )

    @Argument(help: "Accessory name or UUID") var accessory: String
    @Option(name: .long, help: "Home name or UUID") var home: String?
    @Option(name: .long, help: "Repeat after each reading at this interval in seconds (minimum 1)") var watch: Int?
    @Flag(name: .long, help: "Output JSON (one object per line when watching)") var json = false

    func validate() throws {
        if let error = validateInput(accessory, label: "accessory") { throw ValidationError(error) }
        if accessory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("Accessory must not be blank")
        }
        if let watch, watch < 1 { throw ValidationError("--watch must be at least 1 second") }
    }

    func run() throws {
        try run(send: { try SocketClient.send(command: "get_energy", args: $0) },
                emit: { try FileHandle.standardOutput.write(contentsOf: Data(($0 + "\n").utf8)) },
                sleep: { Thread.sleep(forTimeInterval: $0) })
    }

    func run(send: ([String: String]) throws -> SocketClient.CLIResponse, emit: (String) throws -> Void,
             sleep: (TimeInterval) -> Void) throws {
        var args = ["id": accessory]
        args["home_id"] = home
        let outputJSON = shouldOutputJSON(json)
        var meter: [String: String]?
        while true {
            let response = try send(args)
            guard response.success else { throw CommandFailure(response.error ?? "Energy read failed") }
            guard let snapshot = response.data?.value as? [String: Any] else {
                throw CommandFailure("Invalid energy response")
            }
            let line = try Self.format(snapshot, json: outputJSON)
            guard let watch else { return try emit(line) }
            // A rename, a removal or a change of default home must not switch meters mid-stream.
            guard let id = snapshot["id"] as? String, let homeID = snapshot["home_id"] as? String else {
                throw CommandFailure("Missing meter identity")
            }
            args = ["id": id, "home_id": homeID]
            guard meter == nil || meter == args else { throw CommandFailure("A different meter answered") }
            meter = args
            try emit(line)
            sleep(TimeInterval(watch))
        }
    }

    static func format(_ snapshot: [String: Any], json: Bool = false) throws -> String {
        guard let name = snapshot["name"] as? String, let time = snapshot["observed_at"] as? String,
              let endpoints = snapshot["endpoints"] as? [[String: Any]],
              endpoints.contains(where: { $0["active_power_w"] is Int || $0["active_power_w"] is Double })
        else { throw CommandFailure("Missing live power reading") }
        if json {
            let data = try JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys])
            return String(decoding: data, as: UTF8.self)
        }
        var lines = ["\(time)  \(name)"]
        for row in endpoints {
            guard let endpoint = row["endpoint"] as? Int else { throw CommandFailure("Missing endpoint ID") }
            var fields: [String] = []
            if let on = row["on"] as? Bool { fields.append(on ? "On" : "Off") }
            for (key, unit) in [("active_power_w", "W"), ("voltage_v", "V"), ("active_current_a", "A"),
                                ("cumulative_energy_kwh", "kWh imported")] {
                if let number = row[key] as? NSNumber { fields.append("\(number.stringValue) \(unit)") }
            }
            lines.append("  Endpoint \(endpoint): \(fields.joined(separator: "  "))")
        }
        for warning in snapshot["warnings"] as? [String] ?? [] { lines.append("  Warning: \(warning)") }
        return lines.joined(separator: "\n")
    }
}
