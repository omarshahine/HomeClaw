import CoreFoundation
import Foundation

/// Inject only the HomeKit operation so control requests can be exercised without live devices.
@MainActor
protocol MCPAccessoryControl: Sendable {
    func controlAccessory(
        id: String, characteristic: String, value: String, homeID: String?,
        serviceType: String?, serviceName: String?, serviceID: String?, serviceIndex: Int?,
        dryRun: Bool, verify: Bool
    ) async throws -> [String: Any]
}

extension HomeKitManager: MCPAccessoryControl {}

/// Inject only home selection and the meter read so requests can be exercised without live devices.
@MainActor
protocol MCPEnergyReading: Sendable {
    func resolveSocketHome(_ selector: String) async throws -> String
    func getEnergy(id: String, homeID: String?) async throws -> [String: Any]
}

extension HomeKitManager: MCPEnergyReading {}

/// Shared by the local socket relay and the read-only HTTP transport.
enum ToolHandlers {
    static let allToolsJSON = MCPToolDescriptors.allToolsJSON

    static var allToolNames: [String] {
        ((try? JSONSerialization.jsonObject(with: allToolsJSON) as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
    }

    @MainActor static func call(
        name: String, arguments: Data, control: any MCPAccessoryControl = HomeKitManager.shared,
        energy: any MCPEnergyReading = HomeKitManager.shared, isHTTP: Bool = false
    ) async -> Data {
        guard allToolNames.contains(name) else { return error("Unknown tool: \(name)") }
        guard let args = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] else {
            return error("Invalid arguments")
        }
        if let homeID = string(args, "home_id"), homeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return error("home_id must not be blank")
        }
        guard validateArguments(args, tool: name, isHTTP: isHTTP) else { return error("Invalid arguments") }
        if dryRunValue(args, tool: name) == true,
           !MCPToolDescriptors.allowsDryRun(tool: name, action: string(args, "action")) {
            return error(MCPToolDescriptors.unsupportedDryRun)
        }

        do {
            let result: Any = try await { () async throws -> Any in
                let hk = HomeKitManager.shared
                switch name {
                case "homekit_status":
                    // Keep local configuration and webhook URLs off HTTP.
                    if !isHTTP { return SocketServer.status() }
                    return ["ready": hk.isReady, "homes": hk.homeCount, "accessories": hk.totalAccessoryCount]
                case "homekit_accessories":
                    switch string(args, "action") ?? "list" {
                    case "list": return try await hk.listAccessories(homeID: string(args, "home_id"), room: string(args, "room"))
                    case "get":
                        guard let id = string(args, "accessory_id") else { throw HomeKitManager.ControlError.invalidArgument("accessory_id is required") }
                        let noRefresh = bool(args, "no_refresh")
                        guard let value = try await hk.getAccessory(id: id, homeID: string(args, "home_id"), refresh: !noRefresh) else { throw HomeKitManager.ControlError.accessoryNotFound(id) }
                        return try freshAccessory(value, noRefresh: noRefresh)
                    case "get_energy":
                        guard let id = string(args, "accessory_id"),
                              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw HomeKitManager.ControlError.invalidArgument("accessory_id is required")
                        }
                        // Never discard an explicit selector. The default home can have a meter of the same name.
                        guard args["home"] == nil else {
                            throw HomeKitManager.ControlError.invalidArgument("Use home_id instead of home")
                        }
                        guard !bool(args, "no_refresh") else {
                            throw HomeKitManager.ControlError.invalidArgument("get_energy requires a live read")
                        }
                        // The socket resolves the home before dispatch. HTTP reaches this handler directly.
                        var homeID = string(args, "home_id")
                        if let selector = homeID { homeID = try await energy.resolveSocketHome(selector) }
                        return try await energy.getEnergy(id: id, homeID: homeID)
                    case "get_lock_state":
                        guard let id = string(args, "accessory_id"), let home = string(args, "home_id"), let service = string(args, "service_id") else {
                            throw HomeKitManager.ControlError.invalidArgument("accessory_id, home_id and service_id are required")
                        }
                        guard let value = try await hk.getLockState(id: id, homeID: home, serviceID: service) else { throw HomeKitManager.ControlError.accessoryNotFound(id) }
                        return value
                    case "search":
                        guard let query = string(args, "query") else { throw HomeKitManager.ControlError.invalidArgument("query is required") }
                        return await hk.searchAccessories(query: query, category: string(args, "category"), homeID: string(args, "home_id"))
                    case "control":
                        guard let id = string(args, "accessory_id"), let characteristic = string(args, "characteristic"), let value = nonEmptyString(args, "value") else { throw HomeKitManager.ControlError.invalidArgument("accessory_id, characteristic, and value are required") }
                        return try await control.controlAccessory(id: id, characteristic: characteristic, value: value, homeID: string(args, "home_id"), serviceType: string(args, "service_type"), serviceName: string(args, "service_name"), serviceID: string(args, "service_id"), serviceIndex: int(args, "service_index"), dryRun: bool(args, "dry_run"), verify: args["verify"] as? Bool ?? true)
                    default: throw HomeKitManager.ControlError.invalidArgument("unknown accessories action")
                    }
                case "homekit_rooms": return await hk.listRooms(homeID: string(args, "home_id"))
                case "homekit_scenes":
                    switch string(args, "action") ?? "list" {
                    case "list": return await hk.listScenes(homeID: string(args, "home_id"))
                    case "get": guard let id = string(args, "scene_id") else { throw HomeKitManager.ControlError.invalidArgument("scene_id is required") }; return try await hk.getScene(id: id, homeID: string(args, "home_id"))
                    case "trigger": guard let id = string(args, "scene_id") else { throw HomeKitManager.ControlError.invalidArgument("scene_id is required") }; return try await hk.triggerScene(id: id, homeID: string(args, "home_id"))
                    case "update":
                        guard let id = string(args, "scene_id") else {
                            throw HomeKitManager.ControlError.invalidArgument("scene_id is required")
                        }
                        guard let actions = try SocketServer.parseSceneActionRowsArg(args["actions"]) else {
                            throw HomeKitManager.ControlError.invalidArgument("actions array is required")
                        }
                        return try await hk.updateScene(
                            nameOrID: id, homeName: string(args, "home_id"), actions: actions,
                            dryRun: bool(args, "dry_run"), replace: false
                        )
                    default: throw HomeKitManager.ControlError.invalidArgument("unknown scenes action")
                    }
                case "homekit_device_map": return await hk.deviceMap(homeID: string(args, "home_id"))
                case "homekit_manage": return try await manage(args, hk: hk)
                case "homekit_config":
                    switch string(args, "action") ?? "get" {
                    case "get": return SocketServer.configSummary()
                    case "set":
                        hk.refreshSavedReferences()
                        return try await setConfig(args, config: .shared)
                    default: throw HomeKitManager.ControlError.invalidArgument("unknown config action")
                    }
                case "homekit_events":
                    let since = (string(args, "since")).flatMap { ISO8601DateFormatter().date(from: $0) }
                    let type = string(args, "type").flatMap(HomeEventLogger.EventType.init(rawValue:))
                    return ["events": HomeEventLogger.shared.readEvents(since: since, limit: eventLimit(args), type: type)]
                case "homekit_webhook": return try await webhook(args)
                case "homekit_automations": return try await automations(args, hk: hk)
                default: throw HomeKitManager.ControlError.invalidArgument("unsupported tool")
                }
            }()
            // Count the underlying action here. The socket only sees "mcp_call".
            if !HomeKitManager.isDemoMode, let use = GitHubStarUse.nativeMCP(tool: name, action: string(args, "action"), result: result) {
                GitHubStarPrompt.shared.record(use)
            }
            return json(result)
        } catch let error as AccessoryWriteFailure {
            return json(["error": error.localizedDescription, "error_code": error.code])
        } catch {
            return Self.error(error.localizedDescription)
        }
    }

    /// Shape check for a tool call's arguments. Internal so the bound rules can be tested
    /// directly: `boundText` returning nil is the same answer for "absent" and "invalid", and
    /// only this function distinguishes them.
    static func validateArguments(_ args: [String: Any], tool: String, isHTTP: Bool = false) -> Bool {
        let integerKeys = ["press_type", "service_index", "limit", "duration_seconds"]
        for key in integerKeys where args[key] != nil {
            // The legacy local event tool forwarded positive integer strings.
            if key == "limit", tool == "homekit_events", !isHTTP, args[key] is String { continue }
            guard let number = args[key] as? NSNumber, String(cString: number.objCType) != "c", String(cString: number.objCType) != "C", number.doubleValue.rounded() == number.doubleValue else { return false }
        }
        if let press = args["press_type"] as? NSNumber, !(0...2).contains(press.intValue) { return false }
        if let index = args["service_index"] as? NSNumber, index.intValue < 1 { return false }
        if args["limit"] != nil {
            guard let limit = requestedEventLimit(args), limit >= 1 else { return false }
            if limit > 1000 && (tool != "homekit_events" || isHTTP) { return false }
        }
        if let duration = args["duration_seconds"] as? NSNumber, !(1...86400).contains(duration.intValue) { return false }
        if args["dry_run"] != nil && dryRunValue(args, tool: tool) == nil { return false }
        if args["clear_duration"] != nil && clearDurationValue(args, tool: tool) == nil { return false }
        for key in ["verify", "no_refresh", "enabled", "allow_mixed"] where args[key] != nil {
            guard jsonBoolean(args[key]) != nil else { return false }
        }
        for key in ["home_id", "accessory_id", "room", "query", "category", "characteristic", "value", "service_type", "service_name", "service_id", "scene_id", "id", "name", "new_name", "display_as", "group", "time", "since", "type", "action"] where args[key] != nil { guard args[key] is String else { return false } }
        // Threshold bounds accept a numeric string or a JSON number, which is what the socket
        // and the stdio handler accept. Validation and forwarding read them through the same
        // helper, so a value that passes here cannot be dropped on the way to createAutomation.
        // A JSON null is how a client spells "this bound is absent", matching the socket. The
        // create action then reports no bound, while `edit_threshold` refuses an explicit null
        // for that field (there it could mean "clear this side", which is not supported);
        // `ThresholdRequest` enforces that distinction.
        for key in ["threshold_min", "threshold_max"] where args[key] != nil && !(args[key] is NSNull) {
            guard boundText(args, key) != nil else { return false }
        }
        for key in ["actions", "conditions", "assignments"] where args[key] != nil { guard args[key] is [[String: Any]] || args[key] is [[String: String]] else { return false } }
        for key in ["weekdays", "time_after", "time_before", "members"] where args[key] != nil { guard let values = args[key] as? [Any] else { return false }; if key == "weekdays" { guard values.allSatisfy({ ($0 as? NSNumber).map { String(cString: $0.objCType) != "c" && $0.doubleValue.rounded() == $0.doubleValue && (1...7).contains($0.intValue) } == true }) else { return false } } else { guard values.allSatisfy({ $0 is String }) else { return false } } }
        return true
    }

    private static func jsonBoolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    static func dryRunValue(_ args: [String: Any], tool: String) -> Bool? {
        let value = args["dry_run"]
        if let boolean = jsonBoolean(value) { return boolean }
        // These legacy Node actions recognize the exact string "true" as preview
        // and "false" as apply. Consent-sensitive actions still require booleans.
        guard MCPToolDescriptors.acceptsLegacyDryRun(tool: tool, action: string(args, "action")) else { return nil }
        return legacyBooleanString(value)
    }

    static func clearDurationValue(_ args: [String: Any], tool: String) -> Bool? {
        let value = args["clear_duration"]
        if let boolean = jsonBoolean(value) { return boolean }
        guard tool == "homekit_automations", string(args, "action") == "edit" else { return nil }
        return legacyBooleanString(value)
    }

    private static func legacyBooleanString(_ value: Any?) -> Bool? {
        guard let text = value as? String, text == "true" || text == "false" else { return nil }
        return text == "true"
    }

    struct FreshnessViolation: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// Enforces the get_accessory freshness contract, for stdio and HTTP: a failed live refresh must surface as a tool error, never as a
    /// successful result carrying possibly last-known values, unless the caller
    /// asked for last-known values with `no_refresh: true`.
    static func freshAccessory(_ detail: [String: Any], noRefresh: Bool) throws -> [String: Any] {
        if let message = AccessoryFreshnessContract.violation(in: detail, allowStale: noRefresh) {
            throw FreshnessViolation(message: message)
        }
        return detail
    }

    private static func string(_ args: [String: Any], _ key: String) -> String? { args[key] as? String }

    private static func nonEmptyString(_ args: [String: Any], _ key: String) -> String? {
        guard let value = string(args, key), !value.isEmpty else { return nil }
        return value
    }

    /// Text form of a threshold bound argument.
    ///
    /// The published schema, the socket and the stdio handler all accept a JSON number here.
    /// `string(_:_:)` returns nil for a number, which would drop a `{threshold_max: 20}` bound
    /// and fail later with "trigger_value is required", so read it through this helper instead.
    /// (This transport does not currently allow mutating `homekit_automations` actions — see
    /// `HTTPToolPolicy.readOnly` — so the helper keeps the handler correct for whenever that
    /// policy is widened, rather than fixing a path reachable today.) A JSON boolean also
    /// bridges as `NSNumber`, so the `objCType` check keeps `true` from becoming a bound of 1.
    static func boundText(_ args: [String: Any], _ key: String) -> String? {
        let text: String
        if let value = args[key] as? String {
            text = value
        } else if let number = args[key] as? NSNumber,
                  String(cString: number.objCType) != "c",
                  String(cString: number.objCType) != "C",
                  number.doubleValue.isFinite {
            text = number.stringValue
        } else {
            return nil
        }
        // Trim here as the socket and stdio handlers do, so a blank bound is refused as
        // malformed rather than reaching the manager and being reported as "not a number".
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func int(_ args: [String: Any], _ key: String) -> Int? {
        if let value = args[key] as? Int { return value }
        guard let number = args[key] as? NSNumber, String(cString: number.objCType) != "c", String(cString: number.objCType) != "C", number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue, number.doubleValue >= Double(Int.min), number.doubleValue <= Double(Int.max) else { return nil }
        return Int(exactly: number.int64Value)
    }
    private static func bool(_ args: [String: Any], _ key: String) -> Bool { args[key] as? Bool ?? false }
    private static func json(_ value: Any) -> Data { SafeJSON.data(withJSONObject: value) ?? Data("{}".utf8) }
    private static func error(_ message: String) -> Data { json(["error": message]) }

    @MainActor private static func manage(_ args: [String: Any], hk: HomeKitManager) async throws -> Any {
        guard let action = string(args, "action") else { throw HomeKitManager.ControlError.invalidArgument("action is required") }
        let home = string(args, "home_id"), id = string(args, "id"), dry = bool(args, "dry_run")
        switch action {
        case "rename": guard let id, let name = nonEmptyString(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("id and new_name are required") }; return try await hk.renameAccessory(id: id, newName: name, homeID: home, serviceType: string(args, "service_type"), serviceName: string(args, "service_name"), serviceID: string(args, "service_id"), serviceIndex: int(args, "service_index"), dryRun: dry)
        case "list_groups": return try await hk.listServiceGroups(homeID: home)
        case "create_group": guard let name = nonEmptyString(args, "name"), let members = args["members"] as? [String], !members.isEmpty else { throw HomeKitManager.ControlError.invalidArgument("name and a non-empty members array are required") }; return try await hk.createServiceGroup(name: name, members: members, allowMixed: bool(args, "allow_mixed"), homeID: home, dryRun: dry)
        case "add_to_group": guard let group = string(args, "group"), let members = args["members"] as? [String], !members.isEmpty else { throw HomeKitManager.ControlError.invalidArgument("group and a non-empty members array are required") }; return try await hk.addToServiceGroup(groupID: group, members: members, allowMixed: bool(args, "allow_mixed"), homeID: home, dryRun: dry)
        case "remove_from_group": guard let group = string(args, "group"), let members = args["members"] as? [String], !members.isEmpty else { throw HomeKitManager.ControlError.invalidArgument("group and a non-empty members array are required") }; return try await hk.removeFromServiceGroup(groupID: group, members: members, homeID: home, dryRun: dry)
        case "rename_group": guard let group = string(args, "group"), let name = nonEmptyString(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("group and new_name are required") }; return try await hk.renameServiceGroup(groupID: group, newName: name, homeID: home, dryRun: dry)
        case "delete_group": guard let group = string(args, "group") else { throw HomeKitManager.ControlError.invalidArgument("group is required") }; return try await hk.removeServiceGroup(groupID: group, homeID: home, dryRun: dry)
        case "set_display_as": guard let id, let displayAs = string(args, "display_as") else { throw HomeKitManager.ControlError.invalidArgument("id and display_as are required") }; return try await hk.setDisplayAs(id: id, displayAs: displayAs, homeID: home, serviceType: string(args, "service_type"), serviceName: string(args, "service_name"), serviceID: string(args, "service_id"), serviceIndex: int(args, "service_index"), dryRun: dry)
        case "remove_accessory": guard let id else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.removeAccessory(id: id, homeID: home, dryRun: dry)
        case "assign_rooms": guard let assignments = args["assignments"] as? [[String: String]] else { throw HomeKitManager.ControlError.invalidArgument("assignments is required") }; return try await hk.assignRooms(homeName: home, assignments: assignments, dryRun: dry)
        case "create_room": guard let name = nonEmptyString(args, "name") else { throw HomeKitManager.ControlError.invalidArgument("name is required") }; return try await hk.createRoom(name: name, homeID: home, dryRun: dry)
        case "rename_room": guard let id, let name = nonEmptyString(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("id and new_name are required") }; return try await hk.renameRoom(roomID: id, newName: name, homeID: home, dryRun: dry)
        case "rename_scene": guard let id, let name = nonEmptyString(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("id and new_name are required") }; return try await hk.renameScene(id: id, newName: name, homeID: home, dryRun: dry)
        case "remove_room": guard let id else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.removeRoom(roomID: id, homeID: home, dryRun: dry)
        case "create_zone": guard let name = nonEmptyString(args, "name") else { throw HomeKitManager.ControlError.invalidArgument("name is required") }; return try await hk.createZone(name: name, homeID: home, dryRun: dry)
        case "remove_zone": guard let id else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.removeZone(zoneID: id, homeID: home, dryRun: dry)
        case "add_room_to_zone": guard let room = string(args, "room"), let zone = string(args, "zone") else { throw HomeKitManager.ControlError.invalidArgument("room and zone are required") }; return try await hk.addRoomToZone(roomID: room, zoneID: zone, homeID: home, dryRun: dry)
        case "remove_room_from_zone": guard let room = string(args, "room"), let zone = string(args, "zone") else { throw HomeKitManager.ControlError.invalidArgument("room and zone are required") }; return try await hk.removeRoomFromZone(roomID: room, zoneID: zone, homeID: home, dryRun: dry)
        default: throw HomeKitManager.ControlError.invalidArgument("unknown manage action")
        }
    }

    /// The `operator` of an `add_condition` condition: nil when absent or JSON null
    /// (as in the Node handler), otherwise a known operator or an error.
    static func addConditionComparison(_ condition: [String: Any]) throws -> ConditionComparison? {
        switch ConditionComparison.parseOperatorArg(condition["operator"]) {
        case .absent:
            return nil
        case .comparison(let comparison):
            return comparison
        case .notString, .empty:
            throw HomeKitManager.ControlError.invalidArgument("condition.operator must be a non-empty string when provided")
        case .unknown(let operatorString):
            throw HomeKitManager.ControlError.invalidArgument(
                "Unknown condition.operator '\(operatorString)'. Allowed: "
                    + ConditionComparison.allowedOperatorsDescription + "."
            )
        }
    }

    @MainActor private static func automations(_ args: [String: Any], hk: HomeKitManager) async throws -> Any {
        let action = string(args, "action") ?? "list"
        let home = string(args, "home_id")
        let dry = dryRunValue(args, tool: "homekit_automations") ?? false
        switch action {
        case "list": return await hk.listAutomations(homeID: home)
        case "get": guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.getAutomation(id: id, homeID: home)
        case "delete": guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.deleteAutomation(id: id, homeID: home, dryRun: dry)
        case "enable", "disable": guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.enableAutomation(id: id, enabled: action == "enable", homeID: home)
        case "add_condition":
            guard let id = string(args, "id"), let condition = args["condition"] as? [String: Any], let accessory = condition["accessory"] as? String, let value = condition["value"] as? String, let property = (condition["property"] as? String) ?? (condition["characteristic"] as? String) else { throw HomeKitManager.ControlError.invalidArgument("id and condition accessory/property/value are required") }
            var serviceSelector: [String: String] = [:]
            for key in HomeKitManager.RowServiceSelector.keys {
                if let selectorValue = try SocketServer.normalizeServiceSelector(condition[key], key: key, label: "condition.\(key)") { serviceSelector[key] = selectorValue }
            }
            // Same comparison vocabulary as the socket and the CLI. This key used to be
            // dropped here while `create`/`edit` honored it, which silently wrote an
            // equality rule for a threshold request — the failure this feature exists
            // to prevent.
            let comparison = try addConditionComparison(condition)
            return try await hk.addAutomationCondition(id: id, accessoryID: accessory, conditionRoom: condition["room"] as? String, property: property, value: value, comparison: comparison, serviceSelector: serviceSelector, homeID: home, dryRun: dry)
        case "migrate_actions":
            // The stdio opt-in is case sensitive. Never promote "TRUE" or 1 to a write.
            var migration = args
            if let text = args["apply"] as? String { migration["apply"] = text == "true" }
            return try await SocketServer.shared.migrateActions(migration, automationID: string(args, "id"))
        case "edit_threshold":
            return try await hk.editAutomationThreshold(CharacteristicEventAppend.ThresholdRequest(args))
        case "append_event", "retarget_event":
            let request = try CharacteristicEventAppend.Request(args, retarget: action == "retarget_event")
            return try await hk.editCharacteristicAutomationEvent(
                id: request.id, accessoryID: request.accessoryID, characteristic: request.characteristic, value: request.value,
                serviceName: request.serviceName, serviceID: request.serviceID, serviceIndex: request.serviceIndex,
                homeID: request.homeID, apply: request.apply, fingerprint: request.fingerprint, replacing: request.replacedEventID)
        case "edit":
            guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }
            // Presence decides what changes: an empty weekdays/conditions array clears,
            // and either time_after or time_before replaces the whole time window.
            let conditions = args["conditions"] == nil ? nil : (try SocketServer.parseAccessoryRowsArg(args["conditions"], fieldName: "conditions") ?? [])
            let windowGiven = args["time_after"] != nil || args["time_before"] != nil
            return try await hk.editAutomation(id: id, newName: string(args, "new_name"), time: string(args, "time"), weekdays: args["weekdays"] == nil ? nil : ((args["weekdays"] as? [Int]) ?? []), conditions: conditions, timeConditions: windowGiven ? try parseTimeConditions(args) : nil, durationSeconds: int(args, "duration_seconds"), clearDuration: clearDurationValue(args, tool: "homekit_automations") ?? false, homeID: home, dryRun: dry)
        case "create", "create_time", "create_presence":
            guard let name = string(args, "name") else { throw HomeKitManager.ControlError.invalidArgument("name is required") }
            // Same strict row parser as the socket, so service selectors (#87) and a
            // JSON-integer service_index survive instead of failing a [String: String] cast.
            let actions = try SocketServer.parseAccessoryRowsArg(args["actions"], fieldName: "actions")
            let conditions = try SocketServer.parseAccessoryRowsArg(args["conditions"], fieldName: "conditions") ?? []
            let weekdays = (args["weekdays"] as? [Int]) ?? [], timeConditions = try parseTimeConditions(args)
            if action == "create_presence" {
                guard let event = string(args, "presence_event") else { throw HomeKitManager.ControlError.invalidArgument("presence_event is required") }
                if let users = args["presence_users"], !(users is String) {
                    throw SocketError.commandFailed("'presence_users' must be a string: 'home' or 'current'")
                }
                let presence: PresenceSpec
                do { presence = try PresenceSpec.parse(event: event, users: string(args, "presence_users")) } catch let err as PresenceSpec.ParseError { throw HomeKitManager.ControlError.invalidArgument(err.message) }
                // Same strict parser as the socket command, so a malformed predicate
                // (e.g. time_after as a bare string) is refused instead of dropped.
                let parsed: SocketServer.StandaloneCreateArgs
                do { parsed = try SocketServer.parseStandaloneCreateArgs(args) } catch let err as SocketServer.StandaloneCreateArgError { throw HomeKitManager.ControlError.invalidArgument(err.message) }
                return try await hk.createPresenceAutomation(name: name, presence: presence, weekdays: parsed.weekdays, conditions: parsed.conditions, timeConditions: parsed.timeConditions, durationSeconds: parsed.durationSeconds, sceneID: parsed.sceneID, actions: parsed.actions, homeID: home, dryRun: dry)
            }
            if action == "create_time" {
                guard let time = string(args, "time") else { throw HomeKitManager.ControlError.invalidArgument("time is required") }
                return try await hk.createTimeAutomation(name: name, time: time, weekdays: weekdays, conditions: conditions, timeConditions: timeConditions, durationSeconds: int(args, "duration_seconds"), sceneID: string(args, "scene_id"), actions: actions, homeID: home, dryRun: dry)
            }
            guard let accessory = string(args, "accessory_id") else { throw HomeKitManager.ControlError.invalidArgument("accessory_id is required") }
            // Threshold bounds turn the trigger into an ordered range event; the manager
            // rejects a bound plus a trigger_value, and a bound without a characteristic.
            return try await hk.createAutomation(name: name, accessoryID: accessory, pressType: int(args, "press_type") ?? 0, characteristic: string(args, "characteristic"), triggerValue: string(args, "trigger_value"), thresholdMin: boundText(args, "threshold_min"), thresholdMax: boundText(args, "threshold_max"), sceneID: string(args, "scene_id"), actions: actions, serviceIndex: int(args, "service_index"), weekdays: weekdays, conditions: conditions, timeConditions: timeConditions, durationSeconds: int(args, "duration_seconds"), homeID: home, dryRun: dry)
        default: throw HomeKitManager.ControlError.invalidArgument("unknown automations action")
        }
    }

    private static func parseTimeConditions(_ args: [String: Any]) throws -> [TimeCondition] {
        var result: [TimeCondition] = []
        for (key, relation) in [("time_after", TimeCondition.Relation.after), ("time_before", TimeCondition.Relation.before)] {
            for raw in (args[key] as? [String]) ?? [] {
                guard let condition = TimeCondition.parse(raw, relation: relation) else { throw HomeKitManager.ControlError.invalidArgument("invalid time condition: \(raw)") }
                result.append(condition)
            }
        }
        return result
    }

    @MainActor private static func webhook(_ args: [String: Any]) async throws -> Any {
        switch string(args, "action") ?? "status" {
        case "status": return SocketServer.webhookStatus()
        case "reset": return SocketServer.resetWebhook()
        case "setup":
            let config = HomeClawConfig.shared
            config.webhookConfig = try webhookSetup(args, existing: config.webhookConfig)
            if config.webhookConfig?.enabled == true && WebhookCircuitBreaker.shared.state == .hardOpen {
                WebhookCircuitBreaker.shared.fullReset()
            }
            return await setupResult(config.toDict()) { try await SocketServer.testWebhook() }
        case "test": return try await SocketServer.testWebhook()
        default: throw HomeKitManager.ControlError.invalidArgument("unknown webhook action")
        }
    }

    @MainActor
    static func setConfig(_ args: [String: Any], config: HomeClawConfig) async throws -> [String: Any] {
        let mode = string(args, "accessory_filter_mode")
        if args["accessory_filter_mode"] != nil && mode != "" && mode != "all" && mode != "allowlist" {
            throw HomeKitManager.ControlError.invalidArgument("accessory_filter_mode must be all or allowlist")
        }
        if let home = string(args, "default_home_id") {
            config.defaultHomeID = await HomeKitManager.resolvedDefaultHomeID(home)
        }
        if let mode, !mode.isEmpty { config.filterMode = mode }
        // The legacy stdio handler omits an empty array, so it leaves the stored list as it is.
        if let ids = args["allowed_accessory_ids"] as? [String], !ids.isEmpty {
            config.setAllowedAccessories(ids)
        }
        return config.toDict()
    }

    static func eventLimit(_ args: [String: Any]) -> Int {
        requestedEventLimit(args) ?? 100
    }

    private static func requestedEventLimit(_ args: [String: Any]) -> Int? {
        int(args, "limit") ?? (args["limit"] as? String).flatMap(Int.init)
    }

    @MainActor
    static func setupResult(
        _ setup: [String: Any], probe: @MainActor () async throws -> [String: Any]
    ) async -> [String: Any] {
        let test = (try? await probe()) ?? ["error": "Test failed — HomeClaw may not be running"]
        return ["setup": setup, "test": test]
    }

    static func webhookSetup(
        _ args: [String: Any], existing: HomeClawConfig.WebhookConfig?
    ) throws -> HomeClawConfig.WebhookConfig {
        // An empty token, like an omitted token, leaves the saved credential in place.
        for key in ["url", "token"] where args[key] != nil && !(args[key] is String) {
            throw HomeKitManager.ControlError.invalidArgument("\(key) must be a string")
        }
        let suppliedToken = nonEmptyString(args, "token")
        guard var url = string(args, "url") ?? existing?.url, !url.isEmpty,
              let token = suppliedToken ?? existing?.token else {
            throw HomeKitManager.ControlError.invalidArgument("url and token are required")
        }
        if args["url"] != nil {
            for suffix in ["/hooks/wake", "/hooks/agent", "/hooks"] where url.hasSuffix(suffix) {
                url.removeLast(suffix.count)
                break
            }
        }
        guard !url.isEmpty, url == existing?.url || suppliedToken != nil else {
            throw HomeKitManager.ControlError.invalidArgument("Provide a token when changing the webhook URL")
        }
        return .init(enabled: args["enabled"] as? Bool ?? true, url: url, token: token,
                     events: existing?.events, webhookEndpoint: existing?.webhookEndpoint)
    }
}
