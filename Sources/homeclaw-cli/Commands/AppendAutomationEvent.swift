import ArgumentParser
import Foundation

/// Append-only event edit. Its default is a preview, even though the older
/// automation edit/create commands have different default mutation semantics.
struct AppendAutomationEvent: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "append-event", abstract: "Preview or append one characteristic event to an existing automation",
        discussion: """
        Events are OR alternatives evaluated against the automation's unchanged predicate.
        HomeKit can regenerate event IDs and reorder the alternatives.
        Preview first, then pass --apply --fingerprint with the preview fingerprint.
        Only finite boolean/numeric values are supported. Use retarget-event to replace an existing event.
        HomeKit has no compare-and-swap: another client can race the write. A failed or
        unverified result must be inspected before retrying; no automatic rollback occurs.
        """)
    @OptionGroup var options: CharacteristicEventEditOptions

    func validate() throws { try options.validate() }
    func socketArgs() -> [String: Any] { options.socketArgs() }
    func run() throws { try options.run(command: "append_automation_event", args: socketArgs()) }
}

struct RetargetAutomationEvent: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "retarget-event", abstract: "Preview or replace one explicit characteristic trigger in place",
        discussion: """
        Get the current event UUID from automations get. The replacement is an OR
        alternative under the rule's unchanged predicate and scene links. HomeKit
        can regenerate event IDs, so identify the event again after each edit.
        Preview first; apply requires the fingerprint from this exact proposal.
        No automatic retry or rollback occurs.
        """)
    @OptionGroup var options: CharacteristicEventEditOptions
    @Option(name: .customLong("event-id"), help: "Current event UUID from automations get") var eventID: String

    func validate() throws {
        try options.validate()
        guard UUID(uuidString: eventID.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else {
            throw ValidationError("--event-id must be a current event UUID from automations get")
        }
    }

    func socketArgs() -> [String: Any] {
        var args = options.socketArgs()
        args["event_id"] = eventID.trimmingCharacters(in: .whitespacesAndNewlines)
        return args
    }
    func run() throws { try options.run(command: "retarget_automation_event", args: socketArgs()) }
}

struct EditAutomationThreshold: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "edit-threshold", abstract: "Preview or edit one existing numeric threshold trigger",
        discussion: """
        Select a current threshold event UUID from automations get. Omitted
        bounds stay unchanged; a one-sided range stays one-sided. Preview first;
        apply requires the fingerprint from the exact same proposal.
        The automation UUID is preserved, but the event UUID may change.
        """)
    @Argument(help: "Automation name or UUID") var id: String
    @Option(name: .customLong("event-id"), help: "Current threshold event UUID from automations get") var eventID: String
    @Option(name: .customLong("min"), help: "New value for the existing lower bound") var minimum: String?
    @Option(name: .customLong("max"), help: "New value for the existing upper bound") var maximum: String?
    @Option(name: .long) var home: String?
    @Flag(name: .long, help: "Apply the previewed threshold edit") var apply = false
    @Option(name: .long, help: "Fingerprint from a fresh preview in this app session") var fingerprint: String?
    @Flag(name: .long) var json = false

    func validate() throws {
        guard UUID(uuidString: eventID.trimmingCharacters(in: .whitespacesAndNewlines)) != nil else {
            throw ValidationError("--event-id must be a current threshold event UUID from automations get")
        }
        guard minimum != nil || maximum != nil else { throw ValidationError("Provide --min and/or --max") }
        for text in [id, minimum, maximum, home, fingerprint].compactMap({ $0 }) {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError("Selectors, bounds and fingerprint must be non-empty")
            }
        }
        for bound in [minimum, maximum].compactMap({ $0 }) {
            guard let number = Double(bound.trimmingCharacters(in: .whitespacesAndNewlines)), number.isFinite else {
                throw ValidationError("Threshold bounds must be finite numbers in the characteristic’s native units")
            }
        }
        if apply && fingerprint == nil { throw ValidationError("--apply requires --fingerprint from a fresh preview") }
    }

    func socketArgs() -> [String: Any] {
        var args: [String: Any] = ["id": id, "event_id": eventID.trimmingCharacters(in: .whitespacesAndNewlines), "apply": apply]
        args["threshold_min"] = minimum
        args["threshold_max"] = maximum
        args["home_id"] = home
        args["fingerprint"] = fingerprint
        return args
    }

    func run() throws {
        let response = try SocketClient.sendAny(command: "edit_automation_threshold", args: socketArgs())
        guard response.success else { throw CommandFailure(response.error ?? "Unknown error") }
        printJSON(response.data?.value)
        if let result = response.data?.value as? [String: Any], let status = result["status"] as? String,
           ["failed", "unverified"].contains(status) { throw ExitCode.failure }
    }
}

struct CharacteristicEventEditOptions: ParsableArguments {
    @Argument(help: "Automation name or UUID") var id: String
    @Option(name: .long, help: "Accessory name or UUID") var accessory: String
    @Option(name: .long, help: "Characteristic name, for example motion_detected") var characteristic: String
    @Option(name: .customLong("trigger-value"), help: "Explicit boolean/numeric value; never defaults to any change") var triggerValue: String
    @Option(name: .customLong("service-name")) var serviceName: String?
    @Option(name: .customLong("service-id")) var serviceID: String?
    @Option(name: .customLong("service-index")) var serviceIndex: Int?
    @Option(name: .long) var home: String?
    @Flag(name: .long, help: "Apply the previewed event edit") var apply = false
    @Option(name: .long, help: "Fingerprint from a fresh preview in this app session") var fingerprint: String?
    @Flag(name: .long) var json = false

    func validate() throws {
        for (name, text) in [("id", id), ("accessory", accessory), ("characteristic", characteristic), ("trigger-value", triggerValue)] {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ValidationError("\(name) must be non-empty") }
        }
        for text in [serviceName, serviceID, home, fingerprint].compactMap({ $0 }) {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ValidationError("Optional selectors/fingerprint must be non-empty") }
        }
        if let serviceIndex, serviceIndex < 1 { throw ValidationError("service-index must be positive") }
        if apply && fingerprint == nil { throw ValidationError("--apply requires --fingerprint from a fresh preview") }
    }

    func socketArgs() -> [String: Any] {
        var args: [String: Any] = ["id": id, "accessory_id": accessory, "characteristic": characteristic, "trigger_value": triggerValue, "apply": apply]
        args["home_id"] = home; args["service_name"] = serviceName; args["service_id"] = serviceID
        args["service_index"] = serviceIndex; args["fingerprint"] = fingerprint
        return args
    }

    func run(command: String, args: [String: Any]) throws {
        let response = try SocketClient.sendAny(command: command, args: args)
        guard response.success else { throw CommandFailure(response.error ?? "Unknown error") }
        // Always show status/fingerprint/warnings, including unverified outcomes.
        printJSON(response.data?.value)
        if let result = response.data?.value as? [String: Any], let status = result["status"] as? String,
           ["failed", "unverified"].contains(status) { throw ExitCode.failure }
    }
}
