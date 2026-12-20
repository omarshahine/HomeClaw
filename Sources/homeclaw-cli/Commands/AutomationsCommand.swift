import ArgumentParser
import Foundation

struct Automations: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "automations",
        abstract: "Manage HomeKit automations (event triggers)",
        subcommands: [
            ListAutomations.self,
            GetAutomation.self,
            CreateAutomation.self,
            CreateTimeAutomation.self,
            CreatePresenceAutomation.self,
            DeleteAutomation.self,
            EnableAutomation.self,
            DisableAutomation.self,
            RewireAutomation.self,
            AddAutomationCondition.self,
            EditAutomation.self,
            AppendAutomationEvent.self,
            RetargetAutomationEvent.self,
            EditAutomationThreshold.self,
            MigrateAutomationActions.self,
        ],
        defaultSubcommand: ListAutomations.self
    )
}

// MARK: - List

struct ListAutomations: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List all HomeKit automations"
    )

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        var args: [String: String] = [:]
        if let home { args["home_id"] = home }

        let response = try SocketClient.send(command: "list_automations", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let automations = response.data?.value as? [[String: Any]], !automations.isEmpty else {
            print("No automations found.")
            return
        }

        for auto in automations {
            let name = auto["name"] as? String ?? "Unknown"
            let enabled = auto["enabled"] as? Bool ?? false
            let summary = auto["event_summary"] as? String ?? ""
            let status = enabled ? "enabled" : "disabled"
            let sceneStr = formatSceneReferences(auto)
            print("  [\(status)] \(name)")
            if !summary.isEmpty { print("    Event: \(summary)") }
            if !sceneStr.isEmpty { print("    Scene: \(sceneStr)") }
        }

        print("\n\(automations.count) automation(s)")
    }
}

/// Render an automation's scene references from the structured `action_sets`
/// array (name + hidden flag), falling back to the legacy `scenes` name array.
/// Shared by `list` and `get` so both surfaces print scenes identically.
func formatSceneReferences(_ automation: [String: Any]) -> String {
    if let actionSets = automation["action_sets"] as? [[String: Any]] {
        return actionSets.map { set in
            let hidden = set["hidden"] as? Bool ?? false
            return hidden ? "\(sceneLabel(set)) (hidden)" : sceneLabel(set)
        }.joined(separator: ", ")
    }
    let scenes = automation["scenes"] as? [String] ?? []
    return scenes.map { sceneDisplayName($0, id: nil) }.joined(separator: ", ")
}

/// Label for a scene row or reference. Hidden sets also carry their UUID, since
/// the Home app's opaque names for them can repeat across distinct sets.
func sceneLabel(_ scene: [String: Any]) -> String {
    let id = scene["id"] as? String
    let name = sceneDisplayName(scene["name"] as? String, id: id)
    guard scene["hidden"] as? Bool ?? false, !name.hasPrefix("(unnamed"), let id else { return name }
    return "\(name) (\(id))"
}

/// When HomeKit last ran a scene or an automation's action set. HomeKit leaves
/// `lastExecutionDate` unset for most runs (#152), so a missing date means "none
/// recorded", not "never ran".
func lastRunText(_ scene: [String: Any]) -> String {
    (scene["last_execution_date"] as? String) ?? "none recorded"
}

/// Human-readable scene label. The Home app gives the hidden, trigger-owned
/// action sets behind its button automations an empty name, so fall back to the
/// UUID rather than printing a blank.
func sceneDisplayName(_ name: String?, id: String?) -> String {
    if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
    return id.map { "(unnamed \($0))" } ?? "(unnamed)"
}

// MARK: - Get

struct GetAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show details of a HomeKit automation"
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        var args: [String: String] = ["id": id]
        if let home { args["home_id"] = home }

        let response = try SocketClient.send(command: "get_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("No automation data returned.")
            return
        }

        let name = result["name"] as? String ?? "Unknown"
        let enabled = result["enabled"] as? Bool ?? false
        let homeName = result["home"] as? String ?? "?"

        print("\(name) [\(enabled ? "enabled" : "disabled")]")
        print("Home: \(homeName)")

        if let events = result["events"] as? [[String: Any]] {
            print("\nEvents:")
            if events.isEmpty, let summary = result["event_summary"] as? String {
                // Orphaned triggers have no events; the summary says why.
                print("  (none: \(summary))")
            }
            for event in events { print(Self.formatEventLine(event)) }
        }

        if let conditions = result["conditions"] as? [[String: Any]], !conditions.isEmpty {
            print("\nConditions:")
            for condition in conditions {
                if let summary = condition["summary"] as? String { print("  \(summary)") }
                else {
                    let property = condition["property"] as? String ?? "condition"
                    let comparison = condition["operator"] as? String ?? "=="
                    let value = condition["value"].map { "\($0)" } ?? "?"
                    let label = condition["accessory"] as? String ?? condition["characteristic_id"] as? String
                    print("  \(label.map { "\($0): " } ?? "")\(property) \(comparison) \(value)")
                }
            }
        }

        if let actionSets = result["action_sets"] as? [[String: Any]] {
            print("\nScenes:")
            if actionSets.isEmpty {
                print("  (none)")
            }
            for scene in actionSets {
                let actionCount = scene["action_count"] as? Int ?? 0
                let hidden = scene["hidden"] as? Bool ?? false
                var line = "  \(sceneLabel(scene)) (\(actionCount) action(s))"
                if hidden { line += " [hidden]" }
                line += ", last run: \(lastRunText(scene))"
                print(line)
            }
        }
    }

    /// One `Events:` line per event, shaped by the event's `type`: buttons show the
    /// press, sensors the watched value, presence and threshold events their summary.
    static func formatEventLine(_ event: [String: Any]) -> String {
        let accessory = event["accessory"] as? String
        let characteristic = event["characteristic"] as? String ?? "?"
        switch (event["type"] as? String, event["trigger_type"] as? String) {
        case (_, "button"):
            var line = "  \(accessory ?? "?"): \(event["press_type"] as? String ?? "any press")"
            if let idx = event["service_index"] as? Int { line += " (button \(idx))" }
            return line
        case ("characteristic", _):
            let value = (event["trigger_value_display"] as? String) ?? event["trigger_value"].map { "\($0)" } ?? "?"
            return "  \(accessory ?? "?"): \(characteristic) = \(value)"
        case ("threshold", _):
            return "  \(accessory ?? "?"): \(characteristic) \(event["summary"] as? String ?? "")"
        default:
            let summary = event["summary"] as? String ?? event["type"] as? String ?? "unrecognized event"
            return accessory.map { "  \($0): \(summary)" } ?? "  \(summary)"
        }
    }
}

// MARK: - Create

struct CreateAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create an automation triggered by a characteristic change (button press, motion, contact, occupancy, etc.)"
    )

    @Option(name: .long, help: "Name for the automation")
    var name: String

    @Option(name: .long, help: "Trigger accessory name or UUID")
    var accessory: String

    @Option(name: .long, help: "Scene name or UUID to trigger (alternative to --action)")
    var scene: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Inline action as 'accessory:property:value' (repeatable, alternative to --scene). Accessory names with colons are not supported; use --action-json instead.")
    var action: [String] = []

    @Option(name: .customLong("action-json"), parsing: .singleValue, help: "Inline action as a JSON object (repeatable), for rows the positional form can't express, e.g. one gang of a multi-gang accessory: '{\"accessory\":\"Covelight\",\"property\":\"power\",\"value\":\"false\",\"service_index\":2}'. Keys: accessory, property (or characteristic), value, room, service_name, service_id, service_index.")
    var actionJSON: [String] = []

    @Option(name: .long, help: "Press type: single, double, or long (default: single). For button triggers only; mutually exclusive with --characteristic.")
    var press: String = "single"

    @Option(name: .long, help: "Characteristic to trigger on (e.g., motion_detected, contact_state, occupancy_detected). Mutually exclusive with --press.")
    var characteristic: String?

    @Option(name: .long, help: "Value that triggers the automation (e.g., true, false, 1, 0) — an exact-match event. For a numeric sensor use --trigger-min/--trigger-max instead, or prefix this value with a comparison: '--trigger-value \">=20\"'. A threshold is inclusive: '<=20' and '>=20' are stored as they read, while a strict '<' or '>' is refused (use --condition for a strict gate). Required when --characteristic is set, unless bounds are given.")
    var triggerValue: String?

    // `.unconditional` so a negative bound (`--trigger-min -5`, normal for a temperature
    // characteristic) is read as the value instead of being taken for an option.
    @Option(name: .customLong("trigger-min"), parsing: .unconditional, help: "Lower bound of a numeric threshold trigger (native units). Fires when the characteristic reports at or above this value; combine with --trigger-max for a range. Requires --characteristic and excludes --trigger-value.")
    var triggerMin: String?

    @Option(name: .customLong("trigger-max"), parsing: .unconditional, help: "Upper bound of a numeric threshold trigger (native units). Fires when the characteristic reports at or below this value; combine with --trigger-min for a range. Requires --characteristic and excludes --trigger-value.")
    var triggerMax: String?

    @Option(name: .long, help: "Button index for multi-button accessories (e.g., 1 or 2). For button triggers only.")
    var serviceIndex: Int?

    @Option(name: .long, help: "Comma-separated weekdays the automation may fire on: mon,tue,wed,thu,fri,sat,sun (or numeric 1-7 where 1=Sun). When omitted, the automation fires every day.")
    var days: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Extra characteristic predicate ANDed into the trigger as 'accessory:property:value' (repeatable). Example: 'Front Door:contact_state:0'. A leading comparison in the value makes it a threshold: 'Lux Sensor:current_light_level:<30'. Note: accessory names containing colons are not supported via --condition; use --condition-json instead.")
    var condition: [String] = []

    @Option(name: .customLong("condition-json"), parsing: .singleValue, help: "Condition as a JSON object (repeatable), for rows the positional form can't express, e.g. one gang of a multi-gang accessory: '{\"accessory\":\"Covelight\",\"property\":\"power\",\"value\":\"true\",\"service_name\":\"Table Light\"}'. Keys: accessory, property (or characteristic), value, operator (==, !=, <, <=, >, >= or eq/ne/lt/lte/gt/gte), room, service_name, service_id, service_index.")
    var conditionJSON: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Time predicate (repeatable): trigger only fires after the given time. Format: 'HH:MM' (zero-padded, e.g. '07:00') or '<sunrise|sunset>[±N]' where N is minutes (e.g. 'sunset-30'). Offsets >1440 (24h) are rejected. Implies weekday auto-fill if --days is omitted.")
    var timeAfter: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Time predicate (repeatable): trigger only fires before the given time. Format: 'HH:MM' (zero-padded, e.g. '20:30') or '<sunrise|sunset>[±N]' where N is minutes (e.g. 'sunrise+15'). Offsets >1440 (24h) are rejected. Implies weekday auto-fill if --days is omitted.")
    var timeBefore: [String] = []

    @Option(name: .long, help: "Auto-revert the trigger's actions after this many seconds via HMDurationEvent (1-86400). Useful for motion-triggered lights that should turn off again after a delay.")
    var duration: Int?

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview changes without creating")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func validate() throws {
        // Checked here so `automations create --trigger-max 20` fails before any socket
        // round trip, the same way the other flag interactions are validated.
        if characteristic == nil, triggerMin != nil || triggerMax != nil {
            throw ValidationError("--trigger-min and --trigger-max require --characteristic")
        }
    }

    func run() throws {
        try CreateAutomation.validateActionSource(scene: scene, action: action, actionJSON: actionJSON)

        var args: [String: Any] = [
            "name": name,
            "accessory_id": accessory,
            "dry_run": dryRun,
        ]

        if let characteristic {
            // Generic characteristic trigger mode
            guard press == "single" else {
                throw ValidationError("--press and --characteristic are mutually exclusive")
            }
            args["characteristic"] = characteristic
            Self.applyTriggerShape(
                try Self.triggerShape(value: triggerValue, min: triggerMin, max: triggerMax),
                to: &args
            )
        } else {
            // Button press trigger mode
            let pressType: Int
            switch press.lowercased() {
            case "single", "0": pressType = 0
            case "double", "1": pressType = 1
            case "long", "2": pressType = 2
            default: throw ValidationError("Invalid press type '\(press)'. Use: single, double, or long")
            }
            args["press_type"] = pressType
        }

        if let scene {
            args["scene_id"] = scene
        } else {
            // Parse inline actions from "accessory:property:value" format.
            // Shared with create-time via `parseActionRow` so whitespace handling
            // matches `--condition` (trim per part, reject empty).
            args["actions"] = try Self.rows(positional: action, json: actionJSON, flag: "--action-json", parse: Self.parseActionRow)
        }

        if let serviceIndex { args["service_index"] = serviceIndex }

        if let days {
            args["weekdays"] = try Self.parseWeekdays(days)
        }

        if !condition.isEmpty || !conditionJSON.isEmpty {
            args["conditions"] = try Self.rows(positional: condition, json: conditionJSON, flag: "--condition-json", parse: Self.parseConditionRow)
        }

        if !timeAfter.isEmpty {
            args["time_after"] = try timeAfter.map { try Self.validateTimeSpec($0, flag: "--time-after") }
        }
        if !timeBefore.isEmpty {
            args["time_before"] = try timeBefore.map { try Self.validateTimeSpec($0, flag: "--time-before") }
        }

        if let duration {
            guard (1...86400).contains(duration) else {
                throw ValidationError(
                    "--duration must be a positive integer between 1 and 86400 (24 hours)"
                )
            }
            args["duration_seconds"] = duration
        }

        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "create_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        let isDryRun = result["dry_run"] as? Bool ?? false
        let autoName = result["name"] as? String ?? name
        let accessoryName = result["accessory"] as? String ?? "?"
        let triggerType = result["trigger_type"] as? String ?? "button"
        let actionCount = result["action_count"] as? Int
        let isInline = result["inline_actions"] as? Bool ?? false

        let triggerDescription: String
        if triggerType == "button" {
            let pressName = result["press_type"] as? String ?? "?"
            triggerDescription = "\(accessoryName) \(pressName)"
        } else if triggerType == "threshold" {
            let charName = result["characteristic"] as? String ?? "?"
            triggerDescription = "\(accessoryName) " + Self.thresholdDescription(
                min: result["threshold_min"] as? String,
                max: result["threshold_max"] as? String,
                characteristic: charName
            )
        } else {
            let charName = result["characteristic"] as? String ?? "?"
            let charValue = result["trigger_value"] as? String ?? "?"
            triggerDescription = "\(accessoryName) \(charName) = \(charValue)"
        }

        if isDryRun {
            print("DRY RUN — would create automation '\(autoName)'")
            print("  Trigger: \(triggerDescription)")
            if isInline, let actions = result["actions"] as? [[String: String]] {
                print("  Actions:")
                for a in actions {
                    let acc = RowJSON.targetLabel(a)
                    let char = a["characteristic"] ?? "?"
                    let val = a["value"] ?? "?"
                    print("    \(acc): \(char) = \(val)")
                }
            } else if let sceneName = result["scene"] as? String {
                print("  Scene: \(sceneName)")
            }
            Self.printPredicateFields(from: result)
            if let durationSeconds = result["duration_seconds"] as? Int {
                print("  Auto-off: \(Self.formatDuration(durationSeconds))")
            }
        } else {
            if isInline {
                print("Created automation '\(autoName)' with \(actionCount ?? 0) inline action(s)")
                print("  \(triggerDescription) → \(actionCount ?? 0) action(s)")
            } else {
                let sceneName = result["scene"] as? String ?? "?"
                print("Created automation '\(autoName)'")
                print("  \(triggerDescription) → \(sceneName)")
            }
            Self.printPredicateFields(from: result)
            if let durationSeconds = result["duration_seconds"] as? Int {
                print("  Auto-off: \(Self.formatDuration(durationSeconds))")
            }
        }
        RowJSON.printWarnings(result)
    }

    /// How a create-time trigger is expressed on the wire.
    enum TriggerShape: Equatable {
        case equality(String)
        case threshold(min: String?, max: String?)
    }

    /// Collapse `--trigger-value`, `--trigger-min` and `--trigger-max` into one wire form.
    ///
    /// A leading comparison on `--trigger-value` is sugar for the matching bound: an exact
    /// value is useless on a continuous sensor such as `current_light_level`, because the
    /// sensor never reports that precise number. The socket contract stays unambiguous —
    /// the app receives either one bare value or explicit bounds, never an operator it has
    /// to interpret — so this parsing rule lives only here.
    ///
    /// HomeKit threshold ranges are inclusive (`≤`/`≥`), which is why `<=` and `>=` map
    /// straight through while a strict `<`/`>` is refused instead of being silently
    /// widened to the inclusive bound it would actually be stored as. A strict numeric
    /// gate is still expressible as `--condition 'Lux:current_light_level:<20'`.
    static func triggerShape(value rawValue: String?, min rawMin: String?, max rawMax: String?) throws -> TriggerShape {
        var min = try Self.thresholdBound(rawMin, flag: "--trigger-min")
        var max = try Self.thresholdBound(rawMax, flag: "--trigger-max")
        guard let rawValue else {
            guard min != nil || max != nil else {
                throw ValidationError(
                    "--trigger-value or --trigger-min/--trigger-max is required when --characteristic is set"
                )
            }
            return try Self.checkedThreshold(min: min, max: max)
        }
        let value = rawValue.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { throw ValidationError("--trigger-value must be non-empty") }
        // A value that is nothing but an operator has no operand to compare with; writing it
        // through would create an exact match on the literal text "!=".
        if ["<", ">", "<=", ">=", "==", "!="].contains(value) {
            throw ValidationError("--trigger-value '\(value)' has no value")
        }
        guard let split = Self.splitComparison(value) else {
            // `splitComparisonPrefix` only peels a prefix in front of a number or an on/off
            // token, because a string characteristic may legitimately hold "<none>". So an
            // unsplit value is an exact-match value and is written through verbatim: a
            // create that worked before this flag existed must keep working, and guessing
            // that "<none>" meant a threshold would break it.
            guard min == nil, max == nil else {
                throw ValidationError(
                    "--trigger-value cannot be combined with --trigger-min/--trigger-max. "
                        + "Pass one exact value, or bounds — not both."
                )
            }
            return .equality(value)
        }
        guard min == nil, max == nil else {
            throw ValidationError(
                "--trigger-value '\(value)' already carries a bound; do not combine it with --trigger-min/--trigger-max."
            )
        }
        switch split.op {
        case "==":
            guard !split.value.isEmpty else {
                throw ValidationError("--trigger-value '==' has no value")
            }
            return .equality(split.value)
        case "!=":
            // Only a numeric operand means a threshold; "!=allow" is an exact-match value that
            // predates this flag and must keep working.
            guard Self.isFiniteNumber(split.value) else { return .equality(value) }
            throw ValidationError(
                "A threshold trigger cannot express '!=': HomeKit range events compare inside a range. "
                    + "Use --condition 'Accessory:property:!=value' for an exclusion gate."
            )
        case "<", ">":
            // `splitComparisonPrefix` also peels boolean tokens, so "<on" arrives here with a
            // non-numeric operand. That is an exact-match value, not a malformed threshold:
            // refusing it would break a create that worked before bounds existed, and telling
            // the caller to write "<=on" would send them to a value the bound parser rejects.
            try Self.requireNumericOperand(split.value, op: split.op, in: value)
            guard Self.isFiniteNumber(split.value) else { return .equality(value) }
            throw ValidationError(
                "--trigger-value '\(value)' asks for a strict bound, but HomeKit stores threshold ranges "
                    + "inclusively. Write '\(split.op)=\(split.value)' for '\(split.op == "<" ? "≤" : "≥") \(split.value)', "
                    + "or use --condition for a strict gate."
            )
        case "<=", ">=":
            // Same rule: "<=on" is an exact-match value, because no numeric bound can be made
            // from "on".
            try Self.requireNumericOperand(split.value, op: split.op, in: value)
            guard Self.isFiniteNumber(split.value) else { return .equality(value) }
            let bound = try Self.thresholdBound(split.value, flag: "--trigger-value '\(split.op)'")
            if split.op == "<=" { max = bound } else { min = bound }
            return try Self.checkedThreshold(min: min, max: max)
        default:
            throw ValidationError("Unknown comparison '\(split.op)' in --trigger-value '\(value)'")
        }
    }

    /// Numeric text for one bound. The characteristic's metadata decides the accepted
    /// domain in the app; the CLI only needs a number so an obvious mistake fails here
    /// instead of after a socket round trip.
    static func thresholdBound(_ raw: String?, flag: String) throws -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw ValidationError("\(flag) needs a number in the characteristic's native units.")
        }
        // The sibling `edit-threshold` command validates with `Double`, so accepting only plain
        // decimals here would refuse a bound the app and the edit path both take ("1e1") — but
        // `Double` also takes `0x10`, which HomeKit never stores, so the shared predicate gates
        // the spelling.
        guard Self.isFiniteNumber(trimmed) else {
            throw ValidationError(
                "\(flag) '\(raw)' is not a number. Threshold bounds use the characteristic's native units, e.g. 20 or 20.5."
            )
        }
        return trimmed
    }

    private static func checkedThreshold(min: String?, max: String?) throws -> TriggerShape {
        if let min, let max, let lower = Double(min), let upper = Double(max), lower > upper {
            throw ValidationError("--trigger-min \(min) is above --trigger-max \(max).")
        }
        return .threshold(min: min, max: max)
    }

    /// Split a leading comparison operator from its operand.
    ///
    /// `RowJSON.splitComparisonPrefix` only peels a prefix in front of a plain decimal, because
    /// condition rows rely on that. A bound may be any finite number the app can parse —
    /// `--trigger-max 1e1` is accepted — so the same forms have to split here too. Otherwise
    /// `--trigger-value "<=1e1"` would be written as an exact-match value while
    /// `--trigger-max 1e1` created a threshold.
    static func splitComparison(_ value: String) -> (op: String, value: String)? {
        if let split = RowJSON.splitComparisonPrefix(value) { return (split.op, split.value) }
        for op in ["<=", ">=", "==", "!=", "<", ">"] where value.hasPrefix(op) {
            let operand = String(value.dropFirst(op.count)).trimmingCharacters(in: .whitespaces)
            if Self.isFiniteNumber(operand) { return (op, operand) }
        }
        return nil
    }

    /// Whether the text is a decimal number the app will accept as a bound.
    ///
    /// The CLI target does not link the app module, so this mirrors
    /// `AutomationThreshold.isDecimalNumber` rather than sharing it; both are pinned by a spelling
    /// test on either side (`CreateThresholdTriggerTests`, `AutomationThresholdTests`) so they
    /// cannot drift silently.
    static func isFiniteNumber(_ text: String) -> Bool {
        text.wholeMatch(of: /[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?/) != nil
            && Double(text)?.isFinite == true
    }

    /// Refuse a comparison whose operand is numeric only after a `%` suffix.
    ///
    /// `splitComparisonPrefix` accepts "40%" as a numeric operand, so the comparison is
    /// recognised; but a bound is in the characteristic's native units and the app would reject
    /// "40%". Writing it as an exact-match value instead would restore the never-firing event
    /// this flag exists to prevent, so say what is wrong.
    private static func requireNumericOperand(_ operand: String, op: String, in value: String) throws {
        // A bare operator has no operand at all; without this it would be written through as an
        // empty exact-match value.
        guard !operand.isEmpty else {
            throw ValidationError("--trigger-value '\(op)' has no value")
        }
        guard !Self.isFiniteNumber(operand) else { return }
        let stripped = operand.hasSuffix("%") ? String(operand.dropLast()) : operand
        guard Self.isFiniteNumber(stripped) else { return }
        // A strict `<`/`>` bound is refused downstream, so the suggestion has to be inclusive
        // for those operators or the caller follows the advice into a second error. Built from
        // the operator and operand, never by rewriting the whole value: replacing "<" with "<="
        // inside "<=" itself produced "<==40".
        let suggestedOp = op == "<" ? "<=" : (op == ">" ? ">=" : op)
        let suggestion = suggestedOp + stripped
        throw ValidationError(
            "--trigger-value '\(value)' uses a percent suffix. Threshold bounds are in the "
                + "characteristic's native units (percent is usually 0–100 there), so pass "
                + "'\(suggestion)' — or use --condition for a percentage comparison."
        )
    }

    /// Map a resolved trigger onto the socket arguments.
    ///
    /// Split out of `run()` so a test can assert the wire form: a threshold create sends
    /// bounds and never a `trigger_value`, which is what stops the app from also writing an
    /// equality event next to the range.
    static func applyTriggerShape(_ shape: TriggerShape, to args: inout [String: Any]) {
        switch shape {
        case let .equality(value):
            args["trigger_value"] = value
        case let .threshold(min, max):
            if let min { args["threshold_min"] = min }
            if let max { args["threshold_max"] = max }
        }
    }

    /// CLI-side rendering of a threshold trigger. Mirrors `AutomationThreshold.describe` in
    /// the app, which the CLI cannot import: `homeclaw-cli` is a separate target whose
    /// sources are only `Sources/homeclaw-cli`. Two copies of the wording exist, and each is
    /// pinned by its own test (`rendering` here, `testDescribeUsesInclusiveSymbols` there), so
    /// a change to one side is caught only in its own suite — this is a known duplicate, not
    /// a guard against drift.
    static func thresholdDescription(min: String?, max: String?, characteristic: String) -> String {
        switch (min, max) {
        case let (min?, max?): return "\(characteristic) between \(min) and \(max)"
        case let (min?, nil): return "\(characteristic) ≥ \(min)"
        case let (nil, max?): return "\(characteristic) ≤ \(max)"
        case (nil, nil): return "\(characteristic) in range"
        }
    }

    /// Format an array of HomeKit weekday numbers (1=Sun ... 7=Sat) as a comma-separated label.
    static func formatWeekdays(_ weekdays: [Int]) -> String {
        let names = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return weekdays.compactMap { (1...7).contains($0) ? names[$0] : nil }.joined(separator: ",")
    }

    /// Validate a time spec: `HH:MM` (zero-padded, 24-hour) or `<sunrise|sunset>[±N]`.
    /// Mirrors `TimeSpec.parse` in HomeKitManager (the manager-side source of truth,
    /// which `TimeCondition.parse` also routes through) but throws CLI-shaped errors
    /// pointing at the offending flag. Defence-in-depth: SocketServer re-validates.
    ///
    /// Shared by `--time` (the trigger event, via `validateTimeOfDaySpec`) and
    /// `--time-after` / `--time-before` (gating predicates), which accept the same
    /// vocabulary — clock times became valid conditions in #81.
    static func validateTimeSpec(_ raw: String, flag: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()
        guard !lower.isEmpty else {
            throw ValidationError("\(flag) value is empty. Use 'HH:MM' (e.g. '06:30'), 'sunrise', 'sunset', or '<sun-event>±<minutes>' (e.g. 'sunset-30').")
        }

        // HH:MM clock time
        if lower.contains(":") {
            let parts = lower.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw ValidationError("Invalid \(flag) '\(raw)'. Use 'HH:MM' (e.g. '06:30').")
            }
            let hourStr = String(parts[0])
            let minStr = String(parts[1])
            // Reject ambiguous widths so '12:5' doesn't silently become '12:50'.
            guard hourStr.count == 2 else {
                throw ValidationError("Invalid \(flag) '\(raw)'. Hour must be exactly two digits (e.g. '06:30', not '6:30').")
            }
            guard minStr.count == 2 else {
                throw ValidationError("Invalid \(flag) '\(raw)'. Minute must be exactly two digits (e.g. '06:05', not '06:5').")
            }
            guard let hour = Int(hourStr), (0...23).contains(hour) else {
                throw ValidationError("Invalid \(flag) '\(raw)'. Hour must be 0-23.")
            }
            guard let minute = Int(minStr), (0...59).contains(minute) else {
                throw ValidationError("Invalid \(flag) '\(raw)'. Minute must be 0-59.")
            }
            return String(format: "%02d:%02d", hour, minute)
        }

        let event: String
        var rest: String
        if lower.hasPrefix("sunrise") {
            event = "sunrise"
            rest = String(lower.dropFirst("sunrise".count))
        } else if lower.hasPrefix("sunset") {
            event = "sunset"
            rest = String(lower.dropFirst("sunset".count))
        } else {
            throw ValidationError("Invalid \(flag) '\(raw)'. Use 'HH:MM' (e.g. '06:30'), 'sunrise', 'sunset', or '<sun-event>±<minutes>' (noon/midnight not supported).")
        }

        // Tolerate whitespace anywhere in the offset (`sunset -30`, `sunset - 30`) and
        // normalize it away, so the value we put on the wire is canonical. Mirrors the
        // same tolerance in `TimeSpec.parse`; see the note there for why it exists.
        rest = rest.filter { !$0.isWhitespace }
        if rest.isEmpty { return event }

        guard let sign = rest.first, sign == "+" || sign == "-" else {
            throw ValidationError("Invalid \(flag) '\(raw)'. Offset must start with + or - (e.g. 'sunset-30').")
        }
        let numStr = String(rest.dropFirst())
        guard !numStr.isEmpty else {
            throw ValidationError("Invalid \(flag) '\(raw)'. Missing offset minutes after '\(sign)'.")
        }
        guard let magnitude = Int(numStr), magnitude >= 0 else {
            throw ValidationError("Invalid \(flag) '\(raw)'. Offset must be a non-negative integer number of minutes.")
        }
        if magnitude > 1440 {
            throw ValidationError("Invalid \(flag) '\(raw)'. Offsets larger than 1440 minutes (24h) are rejected — that's almost certainly a typo; use --days for weekday gating.")
        }
        return event + rest
    }

    /// Parse `--days mon,tue,...` (or numeric `1-7` where 1=Sun) into the HomeKit
    /// weekday-number array. Throws a CLI-shaped error pointing at the offending token.
    /// Shared by `create` and `create-time` so both surfaces have identical day semantics.
    static func parseWeekdays(_ days: String) throws -> [Int] {
        let dayMap: [String: Int] = [
            "sun": 1, "sunday": 1,
            "mon": 2, "monday": 2,
            "tue": 3, "tuesday": 3,
            "wed": 4, "wednesday": 4,
            "thu": 5, "thursday": 5,
            "fri": 6, "friday": 6,
            "sat": 7, "saturday": 7,
        ]
        var weekdays: [Int] = []
        for raw in days.split(separator: ",") {
            let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if let n = dayMap[key] { weekdays.append(n) }
            else if let n = Int(key), (1...7).contains(n) { weekdays.append(n) }
            else { throw ValidationError("Invalid day '\(raw)'. Use mon/tue/wed/thu/fri/sat/sun or 1-7 (1=Sun)") }
        }
        return Array(Swift.Set(weekdays)).sorted()
    }

    /// Exactly one action source: `--scene`, or inline rows from `--action` /
    /// `--action-json` (which may be combined). Passing both used to drop the
    /// inline rows silently, though the help calls them alternatives.
    static func validateActionSource(scene: String?, action: [String], actionJSON: [String]) throws {
        let hasInline = !action.isEmpty || !actionJSON.isEmpty
        if scene != nil && hasInline {
            throw ValidationError("--scene can't be combined with --action or --action-json; pass one or the other")
        }
        guard scene != nil || hasInline else {
            throw ValidationError("Either --scene, --action, or --action-json is required")
        }
    }

    /// Positional rows first, then JSON rows, in the order given. Shared by `create`
    /// and `create-time` for both actions and conditions.
    static func rows(
        positional: [String], json: [String], flag: String,
        parse: (String) throws -> [String: String]
    ) throws -> [[String: String]] {
        try positional.map(parse) + json.map { try RowJSON.parseFlagRow($0, flag: flag) }
    }

    /// Parse a `--condition` row string in `accessory:property:value` shape into the
    /// dict format the socket layer expects. Throws CLI-shaped ValidationErrors so
    /// malformed input fails before hitting HomeKit. Shared by `create` and `create-time`.
    static func parseConditionRow(_ raw: String) throws -> [String: String] {
        let parts = raw.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else {
            throw ValidationError("Invalid --condition '\(raw)'. Use 'accessory:property:value' (note: accessory names containing colons are not supported via --condition; use the MCP conditions array instead).")
        }
        let accessoryPart = parts[0].trimmingCharacters(in: .whitespaces)
        let propertyPart = parts[1].trimmingCharacters(in: .whitespaces)
        let rawValuePart = parts[2].trimmingCharacters(in: .whitespaces)
        guard !accessoryPart.isEmpty, !propertyPart.isEmpty, !rawValuePart.isEmpty else {
            throw ValidationError("Invalid --condition '\(raw)'. Each of accessory/property/value must be non-empty.")
        }
        // A leading comparison makes the row an ordered condition:
        // 'Lux:current_light_level:<30'. Split it here so the value the socket
        // receives is always a bare value plus an explicit `operator` key, and a
        // prefix with nothing after it fails at the CLI instead of deep in HomeKit.
        var row = [
            "accessory": accessoryPart,
            "property": propertyPart,
        ]
        if let split = RowJSON.splitComparisonPrefix(rawValuePart) {
            guard !split.value.isEmpty else {
                throw ValidationError(
                    "Invalid --condition '\(raw)'. Comparison '\(split.op)' has no value; write e.g. 'Lux:current_light_level:<30'."
                )
            }
            row["value"] = split.value
            row["operator"] = split.op
        } else {
            row["value"] = rawValuePart
        }
        return row
    }

    /// Parse a `--action` row string in `accessory:property:value` shape into the
    /// dict format the socket layer expects. Mirrors `parseConditionRow`'s strictness
    /// (trim per part, reject empty) so `--action` and `--condition` have identical
    /// whitespace handling within the same command surface. Shared by `create` and `create-time`.
    static func parseActionRow(_ raw: String) throws -> [String: String] {
        let parts = raw.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else {
            throw ValidationError("Invalid action format '\(raw)'. Use 'accessory:property:value' (note: accessory names containing colons are not supported via --action; use the MCP actions array instead).")
        }
        let accessoryPart = parts[0].trimmingCharacters(in: .whitespaces)
        let propertyPart = parts[1].trimmingCharacters(in: .whitespaces)
        let valuePart = parts[2].trimmingCharacters(in: .whitespaces)
        guard !accessoryPart.isEmpty, !propertyPart.isEmpty, !valuePart.isEmpty else {
            throw ValidationError("Invalid action format '\(raw)'. Each of accessory/property/value must be non-empty.")
        }
        return [
            "accessory": accessoryPart,
            "property": propertyPart,
            "value": valuePart,
        ]
    }

    /// The `--time` trigger-event spec for `create-time`. Same grammar as the
    /// `--time-after` / `--time-before` conditions, so this is `validateTimeSpec`
    /// with the flag name bound — kept as a named entry point because the call
    /// sites read better and the two flags are conceptually distinct (`--time` is
    /// the trigger event; `--time-after`/`--time-before` gate it).
    ///
    /// Accepts: `HH:MM`, `sunrise`, `sunset`, `sunrise±N`, `sunset±N` (where N is
    /// minutes, ≤ 1440). Returns the canonical lowercase string we pass to the
    /// socket layer. Strict HH:MM (two digits each) so the user can't ambiguously
    /// type `12:5` and silently mean `12:50`.
    static func validateTimeOfDaySpec(_ raw: String) throws -> String {
        try Self.validateTimeSpec(raw, flag: "--time")
    }

    /// Print the conditions / time conditions / weekdays portion of a create response.
    /// Centralised so dry-run and success paths render identically.
    static func printPredicateFields(from result: [String: Any]) {
        if let conditions = result["conditions"] as? [[String: String]], !conditions.isEmpty {
            print("  Conditions:")
            for c in conditions {
                let acc = RowJSON.targetLabel(c)
                let prop = c["property"] ?? "?"
                let val = c["value"] ?? "?"
                // Same rendering as `edit`'s planned summary: equality keeps the
                // pre-existing `= value` form, only a real comparison shows its operator.
                let op = c["operator"] ?? "=="
                print("    \(acc): \(prop) \(op == "==" ? "=" : op) \(val)")
            }
        }
        if let verified = result["time_window_verified"] as? Bool, !verified {
            print("  Overnight window readback could not be verified.")
        } else if let window = result["time_window"] as? [String: Any], let summary = window["summary"] as? String {
            print("  Time window: \(summary)")
        } else {
            if let timeAfter = result["time_after"] as? [String], !timeAfter.isEmpty {
                print("  Only after: \(timeAfter.joined(separator: ", "))")
            }
            if let timeBefore = result["time_before"] as? [String], !timeBefore.isEmpty {
                print("  Only before: \(timeBefore.joined(separator: ", "))")
            }
        }
        let autoFilled = result["weekdays_auto_filled"] as? Bool ?? false
        if let weekdays = result["weekdays"] as? [Int], !weekdays.isEmpty {
            if autoFilled {
                print("  Days: every day (auto-filled — iOS 15+ requires weekday gating on time-conditional automations)")
            } else {
                print("  Days: \(Self.formatWeekdays(weekdays))")
            }
        }
    }

    /// Format a duration in seconds as a short human label (e.g. `45s`, `5m`, `1h30m`).
    /// Matches the surfacing PR #50 added to `automations list/get` output.
    static func formatDuration(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        let remSeconds = seconds % 60
        if minutes < 60 {
            return remSeconds == 0 ? "\(minutes)m" : "\(minutes)m\(remSeconds)s"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes == 0 ? "\(hours)h" : "\(hours)h\(remMinutes)m"
    }
}

// MARK: - Create (time-of-day)

struct CreateTimeAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create-time",
        abstract: "Create an automation triggered by a time of day (clock or sunrise/sunset)",
        discussion: """
            Creates a HomeKit automation whose trigger event is a wall-clock time
            (HMCalendarEvent) or a sun-relative event (HMSignificantTimeEvent).

            --time values:
              HH:MM        Wall-clock time, 00:00-23:59 (e.g. 06:30, 17:45)
              sunrise      Fire at sunrise
              sunset       Fire at sunset
              sunrise+N    N minutes after sunrise (e.g. sunrise+15)
              sunrise-N    N minutes before sunrise
              sunset+N     N minutes after sunset
              sunset-N     N minutes before sunset (e.g. sunset-30)

            All predicate flags (--days, --condition, --time-after, --time-before,
            --duration) compose with --time the same way they do on `create`. Without
            --days, all 7 days are auto-filled — iOS 15+ marks time-conditional
            automations without weekday gating as "unreliable".

            EXAMPLES
              # Weekday morning coffee
              homeclaw-cli automations create-time \\
                --name "Coffee Maker" --time "06:30" \\
                --days mon,tue,wed,thu,fri \\
                --action "Coffee Maker:power:1"

              # Sunset porch light with 1-hour auto-off
              homeclaw-cli automations create-time \\
                --name "Porch Lights" --time "sunset-30" \\
                --duration 3600 \\
                --scene "Porch On"

              # Sunset + occupancy condition
              homeclaw-cli automations create-time \\
                --name "Welcome Home Glow" --time "sunset" \\
                --condition "Front Door:occupancy_detected:true" \\
                --days mon,tue,wed,thu,fri \\
                --scene "Welcome"
            """
    )

    @Option(name: .long, help: "Name for the automation")
    var name: String

    @Option(name: .long, help: "Time of day the automation fires: 'HH:MM' (e.g. '06:30'), 'sunrise', 'sunset', or '<sun-event>±<minutes>' (e.g. 'sunset-30', 'sunrise+15').")
    var time: String

    @Option(name: .long, help: "Scene name or UUID to trigger (alternative to --action)")
    var scene: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Inline action as 'accessory:property:value' (repeatable, alternative to --scene). Accessory names with colons are not supported; use --action-json instead.")
    var action: [String] = []

    @Option(name: .customLong("action-json"), parsing: .singleValue, help: "Inline action as a JSON object (repeatable), for rows the positional form can't express, e.g. one gang of a multi-gang accessory: '{\"accessory\":\"Covelight\",\"property\":\"power\",\"value\":\"false\",\"service_index\":2}'. Keys: accessory, property (or characteristic), value, room, service_name, service_id, service_index.")
    var actionJSON: [String] = []

    @Option(name: .long, help: "Comma-separated weekdays the automation may fire on: mon,tue,wed,thu,fri,sat,sun (or numeric 1-7 where 1=Sun). When omitted, all 7 days are auto-filled — iOS 15+ requires weekday gating on time-conditional automations.")
    var days: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Extra characteristic predicate ANDed into the trigger as 'accessory:property:value' (repeatable). Example: 'Front Door:occupancy_detected:true'. A leading comparison in the value makes it a threshold: 'Lux Sensor:current_light_level:<30'. Note: accessory names containing colons are not supported via --condition; use --condition-json instead.")
    var condition: [String] = []

    @Option(name: .customLong("condition-json"), parsing: .singleValue, help: "Condition as a JSON object (repeatable), for rows the positional form can't express, e.g. one gang of a multi-gang accessory: '{\"accessory\":\"Covelight\",\"property\":\"power\",\"value\":\"true\",\"service_name\":\"Table Light\"}'. Keys: accessory, property (or characteristic), value, operator (==, !=, <, <=, >, >= or eq/ne/lt/lte/gt/gte), room, service_name, service_id, service_index.")
    var conditionJSON: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Time predicate (repeatable): trigger only fires after the given time. Format: 'HH:MM' or '<sunrise|sunset>[±N]' where N is minutes. Composes with --time (e.g. --time 06:30 --time-after sunrise means '06:30, but only after sunrise').")
    var timeAfter: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Time predicate (repeatable): trigger only fires before the given time. Same format as --time-after.")
    var timeBefore: [String] = []

    @Option(name: .long, help: "Auto-revert the trigger's actions after this many seconds via HMDurationEvent (1-86400). Useful for sunset porch lights that should turn off after an hour.")
    var duration: Int?

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview changes without creating")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        try CreateAutomation.validateActionSource(scene: scene, action: action, actionJSON: actionJSON)

        let canonicalTime = try CreateAutomation.validateTimeOfDaySpec(time)

        var args: [String: Any] = [
            "name": name,
            "time": canonicalTime,
            "dry_run": dryRun,
        ]

        if let scene {
            args["scene_id"] = scene
        } else {
            args["actions"] = try CreateAutomation.rows(positional: action, json: actionJSON, flag: "--action-json", parse: CreateAutomation.parseActionRow)
        }

        if let days {
            args["weekdays"] = try CreateAutomation.parseWeekdays(days)
        }

        if !condition.isEmpty || !conditionJSON.isEmpty {
            args["conditions"] = try CreateAutomation.rows(positional: condition, json: conditionJSON, flag: "--condition-json", parse: CreateAutomation.parseConditionRow)
        }

        if !timeAfter.isEmpty {
            args["time_after"] = try timeAfter.map { try CreateAutomation.validateTimeSpec($0, flag: "--time-after") }
        }
        if !timeBefore.isEmpty {
            args["time_before"] = try timeBefore.map { try CreateAutomation.validateTimeSpec($0, flag: "--time-before") }
        }

        if let duration {
            guard (1...86400).contains(duration) else {
                throw ValidationError(
                    "--duration must be a positive integer between 1 and 86400 (24 hours)"
                )
            }
            args["duration_seconds"] = duration
        }

        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "create_time_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        let isDryRun = result["dry_run"] as? Bool ?? false
        let autoName = result["name"] as? String ?? name
        let resolvedTime = result["time"] as? String ?? canonicalTime
        let actionCount = result["action_count"] as? Int
        let isInline = result["inline_actions"] as? Bool ?? false

        if isDryRun {
            print("DRY RUN — would create automation '\(autoName)'")
            print("  Trigger: at \(resolvedTime)")
            if isInline, let actions = result["actions"] as? [[String: String]] {
                print("  Actions:")
                for a in actions {
                    let acc = RowJSON.targetLabel(a)
                    let char = a["characteristic"] ?? "?"
                    let val = a["value"] ?? "?"
                    print("    \(acc): \(char) = \(val)")
                }
            } else if let sceneName = result["scene"] as? String {
                print("  Scene: \(sceneName)")
            }
            CreateAutomation.printPredicateFields(from: result)
            if let durationSeconds = result["duration_seconds"] as? Int {
                print("  Auto-off: \(CreateAutomation.formatDuration(durationSeconds))")
            }
        } else {
            if isInline {
                print("Created automation '\(autoName)' with \(actionCount ?? 0) inline action(s)")
                print("  at \(resolvedTime) → \(actionCount ?? 0) action(s)")
            } else {
                let sceneName = result["scene"] as? String ?? "?"
                print("Created automation '\(autoName)'")
                print("  at \(resolvedTime) → \(sceneName)")
            }
            CreateAutomation.printPredicateFields(from: result)
            if let durationSeconds = result["duration_seconds"] as? Int {
                print("  Auto-off: \(CreateAutomation.formatDuration(durationSeconds))")
            }
        }
        RowJSON.printWarnings(result)
    }
}

// MARK: - Create (presence)

struct CreatePresenceAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create-presence",
        abstract: "Create an automation triggered when people arrive or leave home",
        discussion: """
            Creates a HomeKit automation whose trigger event is a presence change
            (HMPresenceEvent), like the Home app's "People Arrive" and "People Leave"
            automations.

            --event values:
              arrives         Every time someone arrives (alias: anyone-arrives)
              leaves          Every time someone leaves (alias: anyone-leaves)
              first-arrives   The first person arrives while nobody is home
              last-leaves     The last person leaves and the home is empty

            --users values:
              home            Anyone who shares the home (default)
              current         Only you (the HomeKit user HomeClaw runs as).
                              Works with arrives and leaves only.

            The predicate flags (--days, --condition, --time-after, --time-before,
            --duration) compose with --event the same way they do on `create`.

            Presence triggers need location turned on for the home in the Home app,
            and a home hub. HomeKit errors about location or permissions are shown
            with the setting to change.

            EXAMPLES
              # Anyone arrives: turn vacation modes off, only if vacation mode is on
              homeclaw-cli automations create-presence \\
                --name "Welcome Home" --event anyone-arrives \\
                --action "Vacation Water Mode:power:false" \\
                --action "Lutron Smart Away:power:false" \\
                --condition "Vacation Water Mode:power:true" \\
                --dry-run

              # Last person leaves after dark
              homeclaw-cli automations create-presence \\
                --name "Away Lights" --event last-leaves \\
                --time-after sunset --scene "Away"
            """
    )

    @Option(name: .long, help: "Name for the automation")
    var name: String

    @Option(name: .long, help: "Presence event: arrives, leaves, first-arrives, last-leaves (aliases: anyone-arrives, anyone-leaves, every-entry, every-exit, first-entry, last-exit).")
    var event: String

    @Option(name: .long, help: "Whose presence counts: home (anyone in the home, default) or current (only you; arrives/leaves only).")
    var users: String?

    @Option(name: .long, help: "Scene name or UUID to trigger (alternative to --action)")
    var scene: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Inline action as 'accessory:property:value' (repeatable, alternative to --scene). Accessory names with colons are not supported; use --action-json instead.")
    var action: [String] = []

    @Option(name: .customLong("action-json"), parsing: .singleValue, help: "Inline action as a JSON object (repeatable), for rows the positional form can't express, e.g. one gang of a multi-gang accessory: '{\"accessory\":\"Covelight\",\"property\":\"power\",\"value\":\"false\",\"service_index\":2}'. Keys: accessory, property (or characteristic), value, room, service_name, service_id, service_index.")
    var actionJSON: [String] = []

    @Option(name: .long, help: "Comma-separated weekdays the automation may fire on: mon,tue,wed,thu,fri,sat,sun (or numeric 1-7 where 1=Sun). When omitted, the automation fires every day.")
    var days: String?

    @Option(name: .long, parsing: .upToNextOption, help: "Extra characteristic predicate ANDed into the trigger as 'accessory:property:value' (repeatable). Example: 'Vacation Water Mode:power:true'. A leading comparison in the value makes it a threshold: 'Lux Sensor:current_light_level:<30'. Note: accessory names containing colons are not supported via --condition; use --condition-json instead.")
    var condition: [String] = []

    @Option(name: .customLong("condition-json"), parsing: .singleValue, help: "Condition as a JSON object (repeatable), for rows the positional form can't express. Keys: accessory, property (or characteristic), value, operator (==, !=, <, <=, >, >= or eq/ne/lt/lte/gt/gte), room, service_name, service_id, service_index.")
    var conditionJSON: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Time predicate (repeatable): trigger only fires after the given time. Format: 'HH:MM' or '<sunrise|sunset>[±N]' where N is minutes. Implies weekday auto-fill if --days is omitted.")
    var timeAfter: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Time predicate (repeatable): trigger only fires before the given time. Same format as --time-after.")
    var timeBefore: [String] = []

    @Option(name: .long, help: "Auto-revert the trigger's actions after this many seconds via HMDurationEvent (1-86400).")
    var duration: Int?

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview changes without creating")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    /// Canonical wire values for `--event` / `--users`. Mirrors `PresenceSpec.parse`
    /// in the app (the source of truth the socket re-validates against) but throws
    /// CLI-shaped errors naming the offending flag.
    static func canonicalPresence(event rawEvent: String, users rawUsers: String?) throws -> (event: String, users: String) {
        func normalize(_ raw: String) -> String {
            raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
                .replacingOccurrences(of: " ", with: "_")
        }
        let events: [String: String] = [
            "arrives": "arrives", "anyone_arrives": "arrives", "every_entry": "arrives",
            "leaves": "leaves", "anyone_leaves": "leaves", "every_exit": "leaves",
            "first_arrives": "first_arrives", "first_entry": "first_arrives",
            "last_leaves": "last_leaves", "last_exit": "last_leaves",
        ]
        let userTypes: [String: String] = [
            "home": "home", "home_users": "home", "anyone": "home", "everyone": "home",
            "current": "current", "current_user": "current", "me": "current",
        ]
        let eventKey = normalize(rawEvent)
        guard let event = events[eventKey] else {
            throw ValidationError("Invalid --event '\(rawEvent)'. Use arrives, leaves, first-arrives, or last-leaves (aliases: anyone-arrives, anyone-leaves).")
        }
        let usersKey = rawUsers.map(normalize) ?? ""
        let users: String
        if usersKey.isEmpty {
            users = "home"
        } else if let parsed = userTypes[usersKey] {
            users = parsed
        } else {
            throw ValidationError("Invalid --users '\(rawUsers ?? "")'. Use home (anyone in the home) or current (only you).")
        }
        if users == "current" {
            if event == "first_arrives" || event == "last_leaves" {
                throw ValidationError("--event \(rawEvent) needs --users home: first/last only make sense across several people. For just you, use --event arrives or leaves.")
            }
            if eventKey.hasPrefix("anyone_") {
                throw ValidationError("--event \(rawEvent) means anyone in the home, which contradicts --users current. Use --event arrives or leaves.")
            }
        }
        return (event, users)
    }

    /// Socket arguments for this invocation. Split out of `run()` so tests can
    /// check the mapping without a running app.
    func socketArgs() throws -> [String: Any] {
        try CreateAutomation.validateActionSource(scene: scene, action: action, actionJSON: actionJSON)
        let presence = try Self.canonicalPresence(event: event, users: users)

        var args: [String: Any] = [
            "name": name,
            "presence_event": presence.event,
            "presence_users": presence.users,
            "dry_run": dryRun,
        ]

        if let scene {
            args["scene_id"] = scene
        } else {
            args["actions"] = try CreateAutomation.rows(positional: action, json: actionJSON, flag: "--action-json", parse: CreateAutomation.parseActionRow)
        }
        if let days {
            args["weekdays"] = try CreateAutomation.parseWeekdays(days)
        }
        if !condition.isEmpty || !conditionJSON.isEmpty {
            args["conditions"] = try CreateAutomation.rows(positional: condition, json: conditionJSON, flag: "--condition-json", parse: CreateAutomation.parseConditionRow)
        }
        if !timeAfter.isEmpty {
            args["time_after"] = try timeAfter.map { try CreateAutomation.validateTimeSpec($0, flag: "--time-after") }
        }
        if !timeBefore.isEmpty {
            args["time_before"] = try timeBefore.map { try CreateAutomation.validateTimeSpec($0, flag: "--time-before") }
        }
        if let duration {
            guard (1...86400).contains(duration) else {
                throw ValidationError("--duration must be a positive integer between 1 and 86400 (24 hours)")
            }
            args["duration_seconds"] = duration
        }
        if let home { args["home_id"] = home }
        return args
    }

    func run() throws {
        let args = try socketArgs()
        let response = try SocketClient.sendAny(command: "create_presence_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        let autoName = result["name"] as? String ?? name
        let trigger = result["event_summary"] as? String ?? (args["presence_event"] as? String ?? event)
        let actionCount = result["action_count"] as? Int
        let isInline = result["inline_actions"] as? Bool ?? false

        if result["dry_run"] as? Bool ?? false {
            print("DRY RUN — would create automation '\(autoName)'")
            print("  Trigger: \(trigger)")
            if isInline, let actions = result["actions"] as? [[String: String]] {
                print("  Actions:")
                for a in actions {
                    print("    \(RowJSON.targetLabel(a)): \(a["characteristic"] ?? "?") = \(a["value"] ?? "?")")
                }
            } else if let sceneName = result["scene"] as? String {
                print("  Scene: \(sceneName)")
            }
        } else if isInline {
            print("Created automation '\(autoName)' with \(actionCount ?? 0) inline action(s)")
            print("  \(trigger) → \(actionCount ?? 0) action(s)")
        } else {
            print("Created automation '\(autoName)'")
            print("  \(trigger) → \(result["scene"] as? String ?? "?")")
        }
        CreateAutomation.printPredicateFields(from: result)
        if let durationSeconds = result["duration_seconds"] as? Int {
            print("  Auto-off: \(CreateAutomation.formatDuration(durationSeconds))")
        }
        RowJSON.printWarnings(result)
    }
}

// MARK: - Delete

struct DeleteAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete a HomeKit automation"
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview without deleting")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        var args: [String: Any] = ["id": id, "dry_run": dryRun]
        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "delete_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        let isDryRun = result["dry_run"] as? Bool ?? false
        let autoName = result["name"] as? String ?? "?"

        if isDryRun {
            let sceneCount = result["scene_count"] as? Int ?? 0
            print("DRY RUN — would delete automation '\(autoName)' (\(sceneCount) linked scene(s))")
        } else {
            print("Deleted automation '\(autoName)'")
        }
    }
}

// MARK: - Enable / Disable

struct EnableAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Enable a HomeKit automation"
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    func run() throws {
        var args: [String: Any] = ["id": id, "enabled": true]
        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "enable_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if let result = response.data?.value as? [String: Any],
           let name = result["name"] as? String
        {
            print("Enabled automation '\(name)'")
        } else {
            print("Automation enabled.")
        }
    }
}

struct DisableAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disable",
        abstract: "Disable a HomeKit automation"
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    func run() throws {
        var args: [String: Any] = ["id": id, "enabled": false]
        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "enable_automation", args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if let result = response.data?.value as? [String: Any],
           let name = result["name"] as? String
        {
            print("Disabled automation '\(name)'")
        } else {
            print("Automation disabled.")
        }
    }
}

// MARK: - Rewire (mutate attached scenes in place)

struct RewireAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rewire",
        abstract:
            "Add or remove scenes attached to an existing automation in place (preserves trigger UUID)"
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, parsing: .singleValue, help: "Scene name or UUID to attach (repeatable)")
    var addScene: [String] = []

    @Option(
        name: .long, parsing: .singleValue, help: "Scene name or UUID to detach (repeatable)")
    var removeScene: [String] = []

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview without modifying the automation")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        guard !addScene.isEmpty || !removeScene.isEmpty else {
            throw ValidationError("Provide at least one --add-scene or --remove-scene")
        }

        var args: [String: Any] = [
            "id": id,
            "add_scenes": addScene,
            "remove_scenes": removeScene,
            "dry_run": dryRun,
        ]
        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "update_automation", args: args)
        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        for line in Self.formatResult(result, fallbackName: id) { print(line) }
    }

    /// Render a rewire result as text lines. Echoes the resolved automation UUID
    /// and the resolved scene UUIDs (issue #119) so a dry run proves exactly which
    /// trigger and scenes a real run would touch.
    static func formatResult(_ result: [String: Any], fallbackName: String) -> [String] {
        let isDryRun = result["dry_run"] as? Bool ?? false
        let autoName = result["name"] as? String ?? fallbackName
        let autoID = result["id"] as? String
        let before = (result["before"] as? [String]) ?? []
        let warnings = (result["warnings"] as? [String]) ?? []

        var lines: [String] = []
        let header = autoID.map { "\(autoName) (\($0))" } ?? autoName
        if isDryRun {
            lines.append("DRY RUN — \(header)")
            lines.append("  Currently attached: \(before.joined(separator: ", "))")
            lines.append("  Would add:    \(scenesWithIDs(result, names: "to_add", ids: "to_add_ids"))")
            lines.append("  Would remove: \(scenesWithIDs(result, names: "to_remove", ids: "to_remove_ids"))")
        } else {
            let after = (result["after"] as? [String]) ?? []
            lines.append("Rewired '\(autoName)'" + (autoID.map { " (\($0))" } ?? ""))
            lines.append("  Before: \(before.joined(separator: ", "))")
            lines.append("  After:  \(after.joined(separator: ", "))")
        }

        if !warnings.isEmpty {
            lines.append("")
            lines.append("Warnings:")
            for w in warnings { lines.append("  ⚠ \(w)") }
        }
        return lines
    }

    /// "Name (UUID), Name (UUID)" when the parallel `*_ids` array lines up with the
    /// names; plain names otherwise (older app builds don't send ids).
    static func scenesWithIDs(_ result: [String: Any], names namesKey: String, ids idsKey: String) -> String {
        let names = (result[namesKey] as? [String]) ?? []
        let ids = (result[idsKey] as? [String]) ?? []
        guard ids.count == names.count else { return names.joined(separator: ", ") }
        return zip(names, ids).map { "\($0) (\($1))" }.joined(separator: ", ")
    }
}

// MARK: - Add Condition (modify-in-place)

/// Append a characteristic condition (ANDed) to an existing automation's trigger predicate.
/// Preserves the trigger UUID so physical button bindings, Siri references, and any other
/// UUID-keyed integrations survive the modification (the reason this exists rather than
/// "delete + recreate with extra flags"). See `HomeKitManager.addAutomationCondition`
/// for the predicate-combine strategy (flatten-at-write) and the failure semantics.
struct AddAutomationCondition: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-condition",
        abstract:
            "Add a characteristic condition (ANDed) to an existing automation in place (preserves trigger UUID)"
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, help: "Accessory name or UUID for the new condition")
    var accessory: String

    @Option(name: .long, help: "Characteristic name (e.g., contact_state, occupancy_detected, power)")
    var property: String

    @Option(name: .long, help: "Required value as string (e.g., 'true', '0', '50'); compared with --operator (default ==)")
    var value: String

    @Option(name: .customLong("operator"), help: "Comparison for the condition: ==, !=, <, <=, >, >= (or eq, ne, lt, lte, gt, gte). Defaults to ==. A '<30'-style prefix on --value is accepted too.")
    var comparisonOperator: String?

    @Option(name: .long, help: "Room name for accessory disambiguation when multiple accessories share a name (optional)")
    var room: String?

    @Option(name: .long, help: "Name or unique UUID of the service carrying the property, to pick one gang of a multi-gang accessory (optional)")
    var serviceName: String?

    @Option(name: .customLong("service-id"), help: "Unique UUID of the service carrying the property (optional; use when two services share a name)")
    var serviceID: String?

    @Option(name: .long, help: "Channel number (ServiceLabelIndex) of the service carrying the property, e.g. 2 for the second gang (optional)")
    var serviceIndex: Int?

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview without modifying the automation")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func validate() throws {
        // ArgumentParser already enforces presence of @Option/@Argument, but it doesn't
        // catch empty strings (e.g. --accessory '' or a positional argument that's just
        // whitespace). Reject those here so the user gets a CLI ValidationError before
        // we open the socket and round-trip to HomeKitManager.
        if id.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("Automation id/name must be non-empty")
        }
        if accessory.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--accessory must be non-empty")
        }
        if property.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--property must be non-empty")
        }
        if value.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--value must be non-empty")
        }
        if let comparisonOperator {
            let trimmed = comparisonOperator.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                throw ValidationError("--operator must be non-empty when provided")
            }
            guard let normalized = RowJSON.normalizedComparisonOperator(trimmed) else {
                throw ValidationError(
                    "Unknown --operator '\(trimmed)'. Allowed: "
                        + RowJSON.comparisonOperators.joined(separator: ", ")
                        + " (or eq, ne, lt, lte, gt, gte)."
                )
            }
            // Same contradiction `--condition-json` refuses before the round trip. Catching it
            // here too means the mistake reads the same whether the app is running or not,
            // instead of surfacing as a connection error when it is not.
            if let split = RowJSON.splitComparisonPrefix(value) {
                throw ValidationError(
                    "Invalid --operator: operator '\(normalized)' was given but --value '\(value)' "
                        + "also starts with '\(split.op)'. Pass the bare value (for example '\(split.value)').")
            }
        }
        if let room, room.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--room must be non-empty when provided")
        }
        if let serviceName, serviceName.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--service-name must be non-empty when provided")
        }
        if let serviceID, serviceID.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--service-id must be non-empty when provided")
        }
        if let serviceIndex, serviceIndex < 1 {
            throw ValidationError("--service-index is 1-based; got \(serviceIndex)")
        }
    }

    func run() throws {
        var args: [String: Any] = [
            "id": id,
            "accessory": accessory,
            "property": property,
            "value": value,
            "dry_run": dryRun,
        ]
        if let comparisonOperator {
            // Normalized to the canonical spelling so the socket validator and the
            // response echo report one form regardless of how the user wrote it.
            args["operator"] = RowJSON.normalizedComparisonOperator(comparisonOperator)
                ?? comparisonOperator
        }
        if let room { args["room"] = room }
        if let serviceName { args["service_name"] = serviceName }
        if let serviceID { args["service_id"] = serviceID }
        if let serviceIndex { args["service_index"] = serviceIndex }
        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "add_automation_condition", args: args)
        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        let isDryRun = result["dry_run"] as? Bool ?? false
        let autoName = result["name"] as? String ?? id
        let accessoryName = result["accessory"] as? String ?? accessory
        let propertyName = result["property"] as? String ?? property
        let valueStr = result["value"] as? String ?? value
        let count = result["condition_count_after"] as? Int
        // Report only what the app confirmed. An app that predates ordered comparisons
        // ignores the key and writes equality, so echoing the *requested* operator would
        // describe a rule that was never written.
        let confirmedOperator = result["operator"] as? String
        let conditionOperator = confirmedOperator ?? "=="
        // Only echo the room when HomeKitManager included it in the result —
        // it does so only when the room hint actually scoped the lookup (the
        // name-based path was taken). UUID lookups omit it because the room
        // would be misleading.
        let roomSuffix: String
        if let room = result["room"] as? String {
            roomSuffix = " (in room \(room))"
        } else {
            roomSuffix = ""
        }

        let serviceSuffix = (result["service_name"] as? String).map { " [\($0)]" } ?? ""
        if isDryRun {
            print("DRY RUN — would add condition to '\(autoName)': \(accessoryName)\(serviceSuffix)\(roomSuffix).\(propertyName) \(conditionOperator) \(valueStr)")
        } else {
            print("Added condition to '\(autoName)': \(accessoryName)\(serviceSuffix)\(roomSuffix).\(propertyName) \(conditionOperator) \(valueStr)")
        }
        if let count {
            print("  Trigger now has \(count) condition(s)")
        }
        // An app that predates ordered comparisons ignores the operator key *and* the
        // symbolic prefix, so either spelling can produce an equality rule. Warn whenever a
        // comparison was sent and the app did not confirm one.
        let requestedComparison = comparisonOperator.flatMap { RowJSON.normalizedComparisonOperator($0) }
            ?? RowJSON.splitComparisonPrefix(value)?.op
        if confirmedOperator == nil, let requestedComparison, requestedComparison != "==" {
            print("  Warning: the running HomeClaw app did not confirm the operator "
                + "('\(requestedComparison)') and wrote an equality condition instead. "
                + "Update the app to use ordered comparisons.")
        }
        RowJSON.printWarnings(result)
    }
}

// MARK: - Edit (in place)

/// Modify-in-place verb: changes only the fields given and keeps the trigger UUID,
/// so button bindings, Siri references and other UUID-keyed integrations survive
/// (unlike delete + recreate). See `HomeKitManager.editAutomation`.
struct EditAutomation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "edit",
        abstract: "Edit an existing automation in place (preserves trigger UUID)",
        discussion: """
            Only the options you pass change; everything else stays as it is.

            Replacing vs. clearing:
              --days mon,fri          replace the weekday gate     --every-day        remove it
              --condition ...         replace all conditions       --clear-conditions remove them
              --time-after/--time-before  replace the time window  --clear-time-window remove it
                A single later clock after plus earlier clock before spans midnight.
              --duration N            set the auto-revert          --clear-duration   remove it

            --time replaces all trigger events with one time-of-day event (same
            values as `create-time`). Time-based results without a weekday gate get
            all 7 days auto-filled, as on `create-time`. Conditions of a kind you
            don't replace (including ones HomeClaw can't decode) are kept.
            Timer automations from the Home app accept only --name.

            EXAMPLES
              # Move a weekday alarm to 06:45 and include Saturday
              homeclaw-cli automations edit "Coffee Maker" --time 06:45 --days mon,tue,wed,thu,fri,sat

              # Only at night, and turn off again after 5 minutes
              homeclaw-cli automations edit "Hall Motion" \\
                --time-after sunset --time-before sunrise --duration 300

              # Replace the conditions, preview first
              homeclaw-cli automations edit "Porch Lights" \\
                --condition "Front Door:contact_state:0" --dry-run
            """
    )

    @Argument(help: "Automation name or UUID")
    var id: String

    @Option(name: .long, help: "New name for the automation")
    var name: String?

    @Option(name: .long, help: "Replace all trigger events with a time of day: 'HH:MM', 'sunrise', 'sunset', or '<sun-event>±<minutes>'")
    var time: String?

    @Option(name: .long, help: "Replace the weekday gate: comma-separated mon,tue,... (or 1-7 where 1=Sun)")
    var days: String?

    @Flag(name: .customLong("every-day"), help: "Remove the weekday gate (time-based automations get all 7 days auto-filled)")
    var everyDay = false

    @Option(name: .long, parsing: .upToNextOption, help: "Replacement characteristic condition as 'accessory:property:value' (repeatable). Replaces all existing characteristic conditions. A leading comparison makes it a threshold: 'Lux Sensor:current_light_level:<30'.")
    var condition: [String] = []

    @Option(name: .customLong("condition-json"), parsing: .singleValue, help: "Replacement condition as a JSON object (repeatable). Keys: accessory, property (or characteristic), value, operator (==, !=, <, <=, >, >= or eq/ne/lt/lte/gt/gte), room, service_name, service_id, service_index.")
    var conditionJSON: [String] = []

    @Flag(name: .customLong("clear-conditions"), help: "Remove all characteristic conditions")
    var clearConditions = false

    @Option(name: .long, parsing: .upToNextOption, help: "Replacement time window: only fire after this time (repeatable). 'HH:MM' or '<sunrise|sunset>[±N]'. Replaces the whole window together with --time-before.")
    var timeAfter: [String] = []

    @Option(name: .long, parsing: .upToNextOption, help: "Replacement time window: only fire before this time (repeatable). Same format as --time-after.")
    var timeBefore: [String] = []

    @Flag(name: .customLong("clear-time-window"), help: "Remove the time window (all time-after/time-before conditions)")
    var clearTimeWindow = false

    @Option(name: .long, help: "Set the auto-revert to this many seconds (1-86400)")
    var duration: Int?

    @Flag(name: .customLong("clear-duration"), help: "Remove the auto-revert")
    var clearDuration = false

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview without modifying the automation")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func validate() throws {
        if id.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("Automation id/name must be non-empty")
        }
        if let name, name.trimmingCharacters(in: .whitespaces).isEmpty {
            throw ValidationError("--name must be non-empty when provided")
        }
        if days != nil && everyDay {
            throw ValidationError("Pass either --days or --every-day, not both")
        }
        if (!condition.isEmpty || !conditionJSON.isEmpty) && clearConditions {
            throw ValidationError("Pass either --condition/--condition-json or --clear-conditions, not both")
        }
        if (!timeAfter.isEmpty || !timeBefore.isEmpty) && clearTimeWindow {
            throw ValidationError("Pass either --time-after/--time-before or --clear-time-window, not both")
        }
        if let duration {
            if clearDuration { throw ValidationError("Pass either --duration or --clear-duration, not both") }
            guard (1...86400).contains(duration) else {
                throw ValidationError("--duration must be a positive integer between 1 and 86400 (24 hours)")
            }
        }
        let editsSomething = name != nil || time != nil || days != nil || everyDay
            || !condition.isEmpty || !conditionJSON.isEmpty || clearConditions
            || !timeAfter.isEmpty || !timeBefore.isEmpty || clearTimeWindow
            || duration != nil || clearDuration
        if !editsSomething {
            throw ValidationError("Nothing to edit. Pass at least one of --name, --time, --days/--every-day, --condition/--clear-conditions, --time-after/--time-before/--clear-time-window, --duration/--clear-duration")
        }
    }

    /// Socket arguments for this invocation. Split from `run()` so the presence
    /// rules (absent vs. empty) are unit-testable without a socket.
    func socketArgs() throws -> [String: Any] {
        var args: [String: Any] = ["id": id, "dry_run": dryRun]
        if let name { args["new_name"] = name }
        if let time { args["time"] = try CreateAutomation.validateTimeOfDaySpec(time) }
        if let days { args["weekdays"] = try CreateAutomation.parseWeekdays(days) }
        if everyDay { args["weekdays"] = [Int]() }
        if !condition.isEmpty || !conditionJSON.isEmpty {
            args["conditions"] = try CreateAutomation.rows(
                positional: condition, json: conditionJSON, flag: "--condition-json", parse: CreateAutomation.parseConditionRow)
        }
        if clearConditions { args["conditions"] = [[String: String]]() }
        if !timeAfter.isEmpty || !timeBefore.isEmpty || clearTimeWindow {
            args["time_after"] = try timeAfter.map { try CreateAutomation.validateTimeSpec($0, flag: "--time-after") }
            args["time_before"] = try timeBefore.map { try CreateAutomation.validateTimeSpec($0, flag: "--time-before") }
        }
        if let duration { args["duration_seconds"] = duration }
        if clearDuration { args["clear_duration"] = true }
        if let home { args["home_id"] = home }
        return args
    }

    func run() throws {
        let response = try SocketClient.sendAny(command: "edit_automation", args: try socketArgs())
        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }
        for line in Self.summaryLines(result, fallbackName: id) { print(line) }
        RowJSON.printWarnings(result)
    }

    /// Human-readable result. Static and pure so it can be tested on fixture dicts.
    static func summaryLines(_ result: [String: Any], fallbackName: String) -> [String] {
        let isDryRun = result["dry_run"] as? Bool ?? false
        let before = result["before"] as? [String: Any] ?? [:]
        let planned = result["planned"] as? [String: Any] ?? [:]
        let oldName = before["name"] as? String ?? fallbackName
        let newName = planned["name"] as? String ?? oldName
        let changes = result["changes"] as? [String] ?? []

        if result["unchanged"] as? Bool ?? false {
            return ["No changes: '\(oldName)' already matches."]
        }
        var lines = [isDryRun ? "DRY RUN — would edit automation '\(oldName)'" : "Edited automation '\(oldName)'"]
        if changes.contains("name") { lines.append("  Name: \(oldName) → \(newName)") }
        if let time = planned["time"] as? String {
            var line = "  Trigger: at \(time)"
            if let replaced = (result["replaced_trigger"] as? [String: Any])?["summary"] as? String {
                line += " (replaces: \(replaced))"
            }
            lines.append(line)
        }
        if let weekdays = planned["weekdays"] as? [Int] {
            if planned["weekdays_auto_filled"] as? Bool ?? false {
                lines.append("  Days: every day (auto-filled — iOS 15+ requires weekday gating on time-conditional automations)")
            } else {
                lines.append("  Days: \(weekdays.isEmpty ? "every day" : CreateAutomation.formatWeekdays(weekdays))")
            }
        }
        if changes.contains("predicate") {
            let conditions = planned["conditions"] as? [[String: Any]] ?? []
            if conditions.isEmpty {
                lines.append("  Conditions: none")
            } else {
                lines.append("  Conditions:")
                for c in conditions {
                    if let accessory = c["accessory"] as? String, let property = c["property"] as? String {
                        // Equality keeps the pre-existing `= value` rendering so existing
                        // summaries stay byte-identical; only a real comparison is shown as
                        // one, which is the case a reader must not mistake for equality.
                        let plannedOperator = (c["operator"] as? String) ?? "=="
                        let renderedValue = c["value"].map { "\($0)" } ?? "?"
                        let comparisonText = plannedOperator == "=="
                            ? "= \(renderedValue)"
                            : "\(plannedOperator) \(renderedValue)"
                        lines.append("    \(accessory): \(property) \(comparisonText)")
                    } else {
                        lines.append("    \(c["summary"] as? String ?? "unsupported condition")")
                    }
                }
            }
        }
        if changes.contains("duration") {
            if let seconds = planned["duration_seconds"] as? Int {
                lines.append("  Auto-off: \(CreateAutomation.formatDuration(seconds))")
            } else {
                lines.append("  Auto-off: removed")
            }
        }
        if !isDryRun, let verified = result["verified"] as? Bool {
            if verified {
                lines.append("  Verified: re-read matches")
            } else {
                let mismatches = (result["mismatches"] as? [String] ?? []).joined(separator: ", ")
                lines.append("  WARNING: re-read differs from the plan (\(mismatches)) — check with `automations get`")
            }
        }
        return lines
    }
}
