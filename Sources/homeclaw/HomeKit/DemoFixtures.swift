import Foundation
import HomeKit

/// Synthetic HomeKit-shaped data used when `HomeKitManager.isDemoMode` is true.
///
/// Demo mode is gated by the `--ui-test-demo` launch arg or `HOMECLAW_DEMO=1` env
/// var. It exists for two reasons:
///   1. App Store / TestFlight screenshots that show realistic HomeClaw
///      functionality without leaking the developer's real homes.
///   2. End-to-end (L3) testing — the CLI / MCP server can be driven against the
///      running demo app over the socket and assert on deterministic responses,
///      with no HomeKit entitlement or iCloud HomeKit data required.
///
/// Dictionary shapes mirror what `AccessoryModel` produces from real HMHome data
/// and what the various `HomeKitManager` methods return — see `AccessoryModel`
/// and the corresponding `HomeKitManager.<method>` for the canonical shape each
/// helper here imitates. This is an in-memory, mutable model: create/rename/
/// remove/assign and automation/zone/scene CRUD all mutate the stored state, so
/// a sequence of demo-mode commands behaves like a real (if tiny) home. Call
/// `resetState()` to return to the seed so each test starts clean.
enum DemoFixtures {
    // Stable seed UUIDs so the same demo run produces deterministic IDs across launches.
    static let homeID = "00000000-0000-4000-8000-000000000001"
    static let livingRoomID = "00000000-0000-4000-8000-000000000010"
    static let kitchenID = "00000000-0000-4000-8000-000000000011"
    static let bedroomID = "00000000-0000-4000-8000-000000000012"

    static let homeName = "Demo Home"

    // MARK: - Mutable model state
    //
    // All mutable state is @MainActor because HomeKitManager (its only caller) is
    // @MainActor. Each collection is seeded from an immutable `seed*` constant and
    // reset by `resetState()`.

    /// Per-accessory characteristic state (e.g. `["power_state": "On"]`), keyed by
    /// accessory id. Mutated by `control` so demo toggles produce before/after state.
    @MainActor static var accessoryState: [String: [String: String]] = defaultAccessoryState

    @MainActor static var rooms: [Room] = seedRooms
    @MainActor static var accessories: [DemoAccessory] = seedAccessories
    @MainActor static var scenes: [DemoScene] = seedScenes
    @MainActor static var zones: [DemoZone] = []
    @MainActor static var automations: [DemoAutomation] = []

    /// Reset every mutable collection back to its seed. Call between tests so demo
    /// CRUD from one test doesn't leak into the next.
    @MainActor
    static func resetState() {
        accessoryState = defaultAccessoryState
        rooms = seedRooms
        accessories = seedAccessories
        scenes = seedScenes
        zones = []
        automations = []
    }

    // MARK: - Home / Rooms (read)

    @MainActor
    static func homeSummary(isSelected: Bool = true) -> [String: Any] {
        var dict: [String: Any] = [
            "id": homeID,
            "name": homeName,
            "is_primary": true,
            "room_count": rooms.count,
            "accessory_count": accessories.count,
            "scene_count": scenes.count,
        ]
        dict["is_selected"] = isSelected
        return dict
    }

    @MainActor
    static func roomSummaries() -> [[String: Any]] {
        let grouped = Dictionary(grouping: accessories) { $0.roomID }
        return rooms.map { room in
            let accessoriesInRoom = grouped[room.id] ?? []
            return [
                "id": room.id,
                "name": room.name,
                "accessory_count": accessoriesInRoom.count,
                "accessories": accessoriesInRoom.map { $0.summaryDict(roomName: room.name, state: state(for: $0.id)) },
            ]
        }
    }

    @MainActor
    static func accessorySummaries() -> [[String: Any]] {
        accessories.map { $0.summaryDict(roomName: roomName(for: $0.roomID), state: state(for: $0.id)) }
    }

    @MainActor
    static func allAccessoriesWithHome() -> [[String: Any]] {
        accessories.map { acc in
            var dict = acc.summaryDict(roomName: roomName(for: acc.roomID), state: state(for: acc.id))
            dict["home_name"] = homeName
            dict["home_id"] = homeID
            return dict
        }
    }

    @MainActor
    static func accessoryDetail(id: String, refresh: Bool = true) -> [String: Any]? {
        guard let acc = accessories.first(where: { $0.id == id }) else { return nil }
        return acc.detailDict(
            roomName: roomName(for: acc.roomID),
            state: state(for: acc.id),
            refresh: refresh
        )
    }

    @MainActor
    static func getLockState(id: UUID, homeID: UUID, serviceID: UUID) throws -> [String: Any]? {
        guard homeID.uuidString == Self.homeID else {
            throw LockStateRead.SelectionError.missingOrAmbiguous("home")
        }
        guard let accessory = accessories.first(where: { $0.id == id.uuidString }) else { return nil }
        guard accessory.category == "lock", accessory.serviceID == serviceID.uuidString else {
            throw LockStateRead.SelectionError.missingOrAmbiguous("lock service")
        }
        var detail = accessory.detailDict(
            roomName: roomName(for: accessory.roomID), state: state(for: accessory.id), refresh: false
        )
        var service = try LockStateRead.unique(detail["services"] as? [[String: Any]] ?? [], kind: "lock service")
        var rows = service["characteristics"] as? [[String: Any]] ?? []
        let index = try LockStateRead.unique(rows.indices.filter {
            rows[$0]["name"] as? String == "lock_current_state"
        }, kind: "current lock state")
        var report = AccessoryReadReport()
        let characteristicID = UUID()
        report.record(characteristicID: characteristicID, attestation: .completed(succeeded: true))
        rows[index] = report.attesting(rows[index], characteristicID: characteristicID)
        service["characteristics"] = rows
        detail["services"] = [service]
        detail["home_id"] = Self.homeID
        detail["demo"] = true
        return try LockStateRead.payload(detail: detail, serviceID: accessory.serviceID, report: report)
    }

    // MARK: - Menu data

    @MainActor
    static func menuData() -> [String: Any] {
        let homesList: [[String: Any]] = [[
            "id": homeID,
            "name": homeName,
            "is_selected": true,
        ]]

        let scenesList: [[String: Any]] = scenes.map { scene in
            [
                "id": scene.id,
                "name": scene.name,
                "action_count": scene.actionCount,
                "type": "user_defined",
                "rooms": scene.rooms,
                "last_execution_date": NSNull(),
            ]
        }

        let categoryOrder: [String: Int] = [
            "lightbulb": 0, "switch": 1, "outlet": 2, "fan": 3,
            "air_purifier": 4, "valve": 5, "window_covering": 6,
            "thermostat": 10, "lock": 11, "door": 12, "garage_door": 13,
            "camera": 14, "doorbell": 15, "security_system": 16,
            "sensor": 20, "programmable_switch": 21,
        ]

        let grouped = Dictionary(grouping: accessories) { $0.roomID }
        let roomsList: [[String: Any]] = rooms.compactMap { room in
            let accs = grouped[room.id] ?? []
            guard !accs.isEmpty else { return nil }
            let summaries = accs
                .map { $0.summaryDict(roomName: room.name, state: state(for: $0.id)) }
                .sorted { a, b in
                    let catA = a["category"] as? String ?? "other"
                    let catB = b["category"] as? String ?? "other"
                    let orderA = categoryOrder[catA] ?? 50
                    let orderB = categoryOrder[catB] ?? 50
                    if orderA != orderB { return orderA < orderB }
                    return (a["name"] as? String ?? "") < (b["name"] as? String ?? "")
                }
            return ["name": room.name, "accessories": summaries]
        }
        .sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }

        return [
            "ready": true,
            "selected_home": homeName,
            "homes": homesList,
            "scenes": scenesList,
            "rooms": roomsList,
        ]
    }

    // MARK: - Control (mutates state)

    /// Updates `accessoryState[id]` and returns the new summary dict, matching
    /// `controlAccessory`'s real return shape. Invalid ids surface as `nil`.
    @MainActor
    static func control(
        id: String, characteristic: String, value: String,
        serviceType: String? = nil, serviceName: String? = nil,
        serviceID: String? = nil, serviceIndex: Int? = nil, dryRun: Bool = false
    ) throws -> [String: Any]? {
        guard let acc = accessories.first(where: { $0.id == id }) else { return nil }
        var current = state(for: id)
        // A fixture exposes one service without a HomeKit label index.
        guard HomeKitManager.serviceMatches(
            serviceType: acc.serviceType, serviceName: acc.serviceName, serviceUUID: acc.serviceID, labelIndex: nil,
            type: serviceType, name: serviceName, id: serviceID, index: serviceIndex
        ) else {
            throw HomeKitManager.ControlError.serviceNotFound("No demo service matches the selectors")
        }
        let name = CharacteristicMapper.name(for: characteristic.uppercased()).lowercased()
        let key = switch name {
        case "power": "power_state"
        case "target_heating_cooling": "target_heating_cooling_state"
        default: name
        }
        guard let previous = current[name] ?? current[key] else {
            throw HomeKitManager.ControlError.characteristicNotFound(characteristic)
        }
        guard let format = writableFormat(for: key) else {
            throw HomeKitManager.ControlError.characteristicNotWritable(characteristic)
        }
        let type = CharacteristicMapper.characteristicType(forName: key == "target_heating_cooling_state" ? "target_heating_cooling" : name)
        guard let parsed = CharacteristicMapper.parseValue(value, format: format),
              (parsed as? Int).map({ CharacteristicMapper.allowsInteger(NSNumber(value: $0), characteristicType: type) }) != false else {
            throw HomeKitManager.ControlError.invalidValue("Cannot parse '\(value)' for \(characteristic)")
        }
        if dryRun {
            return [
                "dry_run": true, "valid": true, "name": acc.name, "id": id,
                "characteristic": characteristic, "current_value": previous,
                "new_value": value, "parsed_value": "\(parsed)", "home": homeName,
                "service": acc.serviceDescriptor,
            ]
        }
        current[key] = value
        accessoryState[id] = current
        var result = acc.summaryDict(roomName: roomName(for: acc.roomID), state: current)
        // Match the real control response shape. Demo accessories are single-service,
        // so there is nothing to disambiguate and the write always "lands" — but the
        // fields have to be present or demo output would look like an older build.
        // The caller fills in verified / verification_skipped, since only it knows
        // whether verification was asked for.
        result["characteristic"] = characteristic
        result["value"] = value
        result["service"] = acc.serviceDescriptor
        return result
    }

    // MARK: - Search / device map (read derivations)

    /// Mirrors `searchAccessories`: case-insensitive substring match on name,
    /// optional category filter. Returns accessory summaries with home info.
    @MainActor
    static func searchAccessories(query: String, category: String?) -> [[String: Any]] {
        let q = query.lowercased()
        return accessories.filter { acc in
            let nameMatch = q.isEmpty || acc.name.lowercased().contains(q)
            let catMatch = category.map { acc.category == $0 } ?? true
            return nameMatch && catMatch
        }.map { acc in
            var dict = acc.summaryDict(roomName: roomName(for: acc.roomID), state: state(for: acc.id))
            dict["home_name"] = homeName
            return dict
        }
    }

    /// Mirrors `deviceMap`: home → rooms → accessories, with a flat count.
    @MainActor
    static func deviceMap() -> [String: Any] {
        let grouped = Dictionary(grouping: accessories) { $0.roomID }
        let roomMaps: [[String: Any]] = rooms.map { room in
            let accs = grouped[room.id] ?? []
            return [
                "room": room.name,
                "accessories": accs.map { acc -> [String: Any] in
                    var device: [String: Any] = [
                        "id": acc.id,
                        "name": acc.name,
                        "category": acc.category,
                        "manufacturer": acc.manufacturer,
                    ]
                    if let nodeID = AccessoryModel.matterNodeIDString(acc.matterNodeID) {
                        device["matter_node_id"] = nodeID
                    }
                    return device
                },
            ]
        }
        return [
            "home": homeName,
            "accessory_count": accessories.count,
            "rooms": roomMaps,
        ]
    }

    // MARK: - Scenes (read + CRUD)

    @MainActor
    static func getScene(id: String) -> [String: Any]? {
        guard let scene = scenes.first(where: { $0.matches(id) }) else { return nil }
        return scene.detailDict()
    }

    /// Create a scene from an import payload. `actions` is an array of
    /// {accessory, characteristic/property, value}. Mirrors `importScene`.
    @MainActor
    static func importScene(name: String, actions: [[String: String]], dryRun: Bool) -> [String: Any] {
        if dryRun {
            return ["dry_run": true, "valid": true, "name": name, "home": homeName, "action_count": actions.count]
        }
        let scene = DemoScene(
            id: UUID().uuidString,
            name: name,
            rooms: [],
            actions: actions.enumerated().map { index, row in
                (try? resolveSceneAction(row, offset: index)) ?? row
            }
        )
        scenes.append(scene)
        return ["created": true, "name": name, "id": scene.id, "home": homeName, "action_count": actions.count]
    }

    @MainActor
    static func updateScene(
        id: String, home: String?, actions: [[String: String]], dryRun: Bool, replace: Bool
    ) throws -> [String: Any]? {
        if let home, home.caseInsensitiveCompare(homeID) != .orderedSame,
           home.localizedCaseInsensitiveCompare(homeName) != .orderedSame {
            throw HomeKitManager.ControlError.homeNotFound(home)
        }
        guard let idx = scenes.firstIndex(where: { $0.matches(id) }) else { return nil }
        var scene = scenes[idx]
        let resolved = try actions.enumerated().map { try resolveSceneAction($0.element, offset: $0.offset) }
        let keys = resolved.map { "\($0["accessory_id"] ?? ""):\($0["characteristic"] ?? "")" }
        guard Set(keys).count == keys.count else {
            throw HomeKitManager.ControlError.invalidArgument("The scene update contains duplicate targets")
        }
        if dryRun {
            return [
                "dry_run": true, "id": scene.id, "name": scene.name, "home": homeName,
                "existing_action_count": scene.actionCount, "resolved_actions": resolved.count,
                "actions": resolved, "warnings": [],
            ]
        }

        var added = 0
        var updated = 0
        let removed = replace ? scene.actionCount : 0
        if replace {
            scene.actions = []
        }
        for row in resolved {
            if let index = scene.actions.firstIndex(where: {
                $0["accessory_id"] == row["accessory_id"] && $0["characteristic"] == row["characteristic"]
            }) {
                if scene.actions[index] != row {
                    scene.actions[index] = row
                    updated += 1
                }
            } else {
                scene.actions.append(row)
                added += 1
            }
        }
        scenes[idx] = scene
        return [
            "updated": true, "id": scene.id, "name": scene.name, "home": homeName,
            "added_action_count": added, "updated_action_count": updated, "removed_action_count": removed,
            "action_count": scene.actionCount, "warnings": [],
        ]
    }

    @MainActor
    private static func resolveSceneAction(_ row: [String: String], offset: Int) throws -> [String: String] {
        let label = "Action \(offset + 1)"
        let identifier = row["accessory_id"] ?? row["accessory"]
        let matches = accessories.filter { accessory in
            if accessory.id.caseInsensitiveCompare(identifier ?? "") == .orderedSame { return true }
            guard row["accessory_id"] == nil,
                  accessory.name.localizedCaseInsensitiveCompare(identifier ?? "") == .orderedSame else { return false }
            return row["room"].map {
                roomName(for: accessory.roomID).localizedCaseInsensitiveCompare($0) == .orderedSame
            } ?? true
        }
        guard matches.count == 1, let accessory = matches.first else {
            throw HomeKitManager.ControlError.invalidArgument("\(label): accessory must match exactly one target")
        }
        let selector = try HomeKitManager.rowServiceSelector(from: row, label: label)
        let serviceIDs = [accessory.serviceID, "\(accessory.id).demo-service"]
        guard selector.id.map({ id in serviceIDs.contains { $0.caseInsensitiveCompare(id) == .orderedSame } }) ?? true,
              selector.name.map({ $0.localizedCaseInsensitiveCompare("Demo Service") == .orderedSame }) ?? true,
              selector.index == nil else {
            throw HomeKitManager.ControlError.serviceNotFound("\(label): no demo service matches the selectors")
        }
        let property = (row["property"] ?? row["characteristic"] ?? "").lowercased()
        guard let characteristic = state(for: accessory.id).keys.first(where: {
            property == $0 || property == "demo.\($0)"
        }), let value = row["value"] else {
            throw HomeKitManager.ControlError.invalidArgument("\(label): characteristic or value is missing or invalid")
        }
        return [
            "accessory": accessory.name, "accessory_id": accessory.id,
            "room": roomName(for: accessory.roomID), "characteristic": characteristic, "value": value,
        ]
    }

    /// Mirrors `HomeKitManager.renameScene` through the same `SceneRename.rename`
    /// decision. Demo scenes are all visible. Throws `sceneNotFound` when no
    /// scene matches.
    @MainActor
    static func renameScene(id: String, newName: String, dryRun: Bool) async throws -> [String: Any] {
        try await SceneRename.rename(
            id, to: newName, among: scenes,
            name: { $0.name }, id: { $0.id }, hidden: { _ in false },
            homeName: homeName, dryRun: dryRun
        ) { scene in
            guard let idx = scenes.firstIndex(where: { $0.id == scene.id }) else { return }
            scenes[idx].name = newName
            for automationIndex in automations.indices {
                if let name = automations[automationIndex].sceneName,
                   name.localizedCaseInsensitiveCompare(scene.name) == .orderedSame {
                    automations[automationIndex].sceneName = newName
                }
                automations[automationIndex].extraSceneNames = automations[automationIndex].extraSceneNames.map {
                    $0.localizedCaseInsensitiveCompare(scene.name) == .orderedSame ? newName : $0
                }
            }
        }
    }

    @MainActor
    static func deleteScene(name: String, dryRun: Bool) -> [String: Any]? {
        guard let idx = scenes.firstIndex(where: { $0.matches(name) }) else { return nil }
        let scene = scenes[idx]
        if dryRun {
            return ["dry_run": true, "valid": true, "name": scene.name, "home": homeName, "action_count": scene.actionCount]
        }
        scenes.remove(at: idx)
        return ["deleted": true, "name": scene.name, "home": homeName]
    }

    // MARK: - Rooms (CRUD)

    @MainActor
    static func createRoom(name: String, dryRun: Bool) -> [String: Any] {
        if dryRun { return ["dry_run": true, "name": name, "home": homeName] }
        let room = Room(id: UUID().uuidString, name: name)
        rooms.append(room)
        return ["name": room.name, "id": room.id, "home": homeName, "dry_run": false]
    }

    @MainActor
    static func renameRoom(id: String, newName: String, dryRun: Bool) -> [String: Any]? {
        guard let idx = rooms.firstIndex(where: { $0.matches(id) }) else { return nil }
        let oldName = rooms[idx].name
        if dryRun { return ["dry_run": true, "old_name": oldName, "new_name": newName, "home": homeName] }
        rooms[idx].name = newName
        return ["old_name": oldName, "new_name": newName, "id": rooms[idx].id, "home": homeName, "dry_run": false]
    }

    @MainActor
    static func removeRoom(id: String, dryRun: Bool) -> [String: Any]? {
        guard let idx = rooms.firstIndex(where: { $0.matches(id) }) else { return nil }
        let room = rooms[idx]
        let accessoryCount = accessories.filter { $0.roomID == room.id }.count
        if dryRun { return ["dry_run": true, "name": room.name, "accessory_count": accessoryCount, "home": homeName] }
        rooms.remove(at: idx)
        return ["name": room.name, "accessory_count": accessoryCount, "home": homeName, "dry_run": false]
    }

    @MainActor
    static func assignRooms(assignments: [[String: String]], dryRun: Bool) -> [String: Any] {
        var assigned = 0
        var skipped = 0
        var notFound: [String] = []
        var details: [[String: String]] = []

        for entry in assignments {
            guard let targetRoomName = entry["room"] else { skipped += 1; continue }
            let identifier = entry["uuid"] ?? entry["accessory"] ?? ""
            guard !identifier.isEmpty,
                  let accIdx = accessories.firstIndex(where: { $0.id == identifier || $0.name.lowercased() == identifier.lowercased() })
            else { notFound.append(identifier); continue }

            let currentRoom = roomName(for: accessories[accIdx].roomID)
            if currentRoom.lowercased() == targetRoomName.lowercased() {
                skipped += 1
                details.append(["accessory": accessories[accIdx].name, "room": currentRoom, "status": "already_assigned"])
                continue
            }
            if dryRun {
                assigned += 1
                details.append(["accessory": accessories[accIdx].name, "room": targetRoomName, "status": "would_assign"])
                continue
            }
            // Find or create the target room, then move the accessory.
            let room: Room
            if let existing = rooms.first(where: { $0.name.lowercased() == targetRoomName.lowercased() }) {
                room = existing
            } else {
                room = Room(id: UUID().uuidString, name: targetRoomName)
                rooms.append(room)
            }
            accessories[accIdx].roomID = room.id
            assigned += 1
            details.append(["accessory": accessories[accIdx].name, "room": room.name, "status": "assigned"])
        }

        var result: [String: Any] = [
            "home": homeName,
            "assigned": assigned,
            "skipped": skipped,
            "not_found": notFound,
            "details": details,
        ]
        // Mirrors HomeKitManager.assignRooms: no "dry_run" echo on real runs (issue #76).
        if dryRun { result["dry_run"] = true }
        return result
    }

    // MARK: - Accessory (rename / remove)

    @MainActor
    static func renameAccessory(id: String, newName: String, dryRun: Bool) -> [String: Any]? {
        guard let idx = accessories.firstIndex(where: { $0.id == id || $0.name.lowercased() == id.lowercased() }) else { return nil }
        let oldName = accessories[idx].name
        if dryRun { return ["old_name": oldName, "new_name": newName, "home": homeName, "dry_run": true] }
        accessories[idx].name = newName
        return ["old_name": oldName, "new_name": newName, "home": homeName, "services_renamed": 1, "dry_run": false]
    }

    @MainActor
    static func removeAccessory(id: String, dryRun: Bool) -> [String: Any]? {
        guard let idx = accessories.firstIndex(where: { $0.id == id || $0.name.lowercased() == id.lowercased() }) else { return nil }
        let acc = accessories[idx]
        let room = roomName(for: acc.roomID)
        if dryRun { return ["dry_run": true, "name": acc.name, "room": room, "home": homeName] }
        accessories.remove(at: idx)
        accessoryState[acc.id] = nil
        return ["name": acc.name, "room": room, "home": homeName, "dry_run": false]
    }

    // MARK: - Zones (CRUD)

    @MainActor
    static func createZone(name: String, dryRun: Bool) -> [String: Any] {
        if dryRun { return ["dry_run": true, "name": name, "home": homeName] }
        let zone = DemoZone(id: UUID().uuidString, name: name, roomIDs: [])
        zones.append(zone)
        return ["name": zone.name, "id": zone.id, "home": homeName, "dry_run": false]
    }

    @MainActor
    static func removeZone(id: String, dryRun: Bool) -> [String: Any]? {
        guard let idx = zones.firstIndex(where: { $0.matches(id) }) else { return nil }
        let zone = zones[idx]
        if dryRun { return ["dry_run": true, "name": zone.name, "room_count": zone.roomIDs.count, "home": homeName] }
        zones.remove(at: idx)
        return ["name": zone.name, "room_count": zone.roomIDs.count, "home": homeName, "dry_run": false]
    }

    @MainActor
    static func addRoomToZone(roomID: String, zoneID: String, dryRun: Bool) -> ZoneEditResult {
        guard let rIdx = rooms.firstIndex(where: { $0.matches(roomID) }) else { return .roomNotFound }
        guard let zIdx = zones.firstIndex(where: { $0.matches(zoneID) }) else { return .zoneNotFound }
        let roomDisplayName = rooms[rIdx].name
        let zoneDisplayName = zones[zIdx].name
        if dryRun { return .ok(["dry_run": true, "room": roomDisplayName, "zone": zoneDisplayName, "home": homeName]) }
        if !zones[zIdx].roomIDs.contains(rooms[rIdx].id) { zones[zIdx].roomIDs.append(rooms[rIdx].id) }
        return .ok(["room": roomDisplayName, "zone": zoneDisplayName, "home": homeName, "dry_run": false])
    }

    @MainActor
    static func removeRoomFromZone(roomID: String, zoneID: String, dryRun: Bool) -> ZoneEditResult {
        guard let rIdx = rooms.firstIndex(where: { $0.matches(roomID) }) else { return .roomNotFound }
        guard let zIdx = zones.firstIndex(where: { $0.matches(zoneID) }) else { return .zoneNotFound }
        let roomDisplayName = rooms[rIdx].name
        let zoneDisplayName = zones[zIdx].name
        if dryRun { return .ok(["dry_run": true, "room": roomDisplayName, "zone": zoneDisplayName, "home": homeName]) }
        zones[zIdx].roomIDs.removeAll { $0 == rooms[rIdx].id }
        return .ok(["room": roomDisplayName, "zone": zoneDisplayName, "home": homeName, "dry_run": false])
    }

    /// Two-failure-mode result so the manager can throw the right `ControlError`.
    enum ZoneEditResult {
        case ok([String: Any])
        case roomNotFound
        case zoneNotFound
    }

    // MARK: - Automations (list / get / CRUD)

    @MainActor
    static func listAutomations() -> [[String: Any]] {
        automations.map { $0.summaryDict() }
    }

    /// Resolve an automation index with the same contract as the HomeKit path
    /// (`HomeKitManager.matchIdentifier`): case-insensitive UUID first, then a
    /// unique case-insensitive name. Returns nil when nothing matches and throws
    /// `.ambiguousTrigger` when the name matches more than one automation.
    @MainActor
    static func automationIndex(for id: String) throws -> Int? {
        switch HomeKitManager.matchIdentifier(
            id, in: Array(automations.indices), id: { automations[$0].id }, name: { automations[$0].name })
        {
        case .found(let idx):
            return idx
        case .ambiguous(let matches):
            throw HomeKitManager.ControlError.ambiguousTrigger(
                id, HomeKitManager.formatCandidates(matches.map { (automations[$0].name, automations[$0].id) }))
        case .notFound:
            return nil
        }
    }

    @MainActor
    static func getAutomation(id: String) throws -> [String: Any]? {
        guard let idx = try automationIndex(for: id) else { return nil }
        return automations[idx].detailDict()
    }

    /// Create a button-, characteristic- or threshold-triggered automation. Resolves the
    /// trigger accessory by id/name; returns nil if it doesn't exist (so the
    /// manager throws `accessoryNotFound`). `pressType` is the human label
    /// ("single"/"double"/"long"); `triggerType` is "button", "characteristic" or
    /// "threshold".
    @MainActor
    static func createAutomation(
        name: String,
        accessoryID: String,
        triggerType: String,
        pressType: String?,
        serviceIndex: Int?,
        characteristic: String?,
        triggerValue: String?,
        thresholdMin: String? = nil,
        thresholdMax: String? = nil,
        sceneName: String?,
        actions: [[String: String]]?,
        conditions: [[String: String]],
        timeAfter: [String],
        timeBefore: [String],
        weekdays: [Int],
        weekdaysAutoFilled: Bool,
        durationSeconds: Int?,
        dryRun: Bool
    ) -> [String: Any]? {
        guard let acc = accessories.first(where: { $0.id == accessoryID || $0.name.lowercased() == accessoryID.lowercased() }) else {
            return nil
        }
        let inline = sceneName == nil
        let auto = DemoAutomation(
            id: UUID().uuidString,
            name: name,
            enabled: true,
            triggerType: triggerType,
            accessoryName: acc.name,
            pressType: pressType,
            serviceIndex: serviceIndex,
            characteristic: characteristic,
            triggerValue: triggerValue,
            thresholdMin: thresholdMin,
            thresholdMax: thresholdMax,
            time: nil,
            inlineActions: inline,
            actions: actions ?? [],
            sceneName: sceneName,
            conditions: conditions,
            timeAfter: timeAfter,
            timeBefore: timeBefore,
            weekdays: weekdays,
            weekdaysAutoFilled: weekdaysAutoFilled,
            durationSeconds: durationSeconds
        )
        if !dryRun { automations.append(auto) }
        return auto.createResult(dryRun: dryRun)
    }

    /// Create a time-of-day automation (clock or sunrise/sunset trigger).
    @MainActor
    static func createTimeAutomation(
        name: String,
        time: String,
        sceneName: String?,
        actions: [[String: String]]?,
        conditions: [[String: String]],
        timeAfter: [String],
        timeBefore: [String],
        weekdays: [Int],
        weekdaysAutoFilled: Bool,
        durationSeconds: Int?,
        dryRun: Bool
    ) -> [String: Any] {
        let inline = sceneName == nil
        let auto = DemoAutomation(
            id: UUID().uuidString,
            name: name,
            enabled: true,
            triggerType: "time",
            accessoryName: nil,
            pressType: nil,
            serviceIndex: nil,
            characteristic: nil,
            triggerValue: nil,
            time: time,
            inlineActions: inline,
            actions: actions ?? [],
            sceneName: sceneName,
            conditions: conditions,
            timeAfter: timeAfter,
            timeBefore: timeBefore,
            weekdays: weekdays,
            weekdaysAutoFilled: weekdaysAutoFilled,
            durationSeconds: durationSeconds
        )
        if !dryRun { automations.append(auto) }
        return auto.createResult(dryRun: dryRun)
    }

    /// Create a presence automation ("when anyone arrives", ...).
    @MainActor
    static func createPresenceAutomation(
        name: String,
        presence: PresenceSpec,
        sceneName: String?,
        actions: [[String: String]]?,
        conditions: [[String: String]],
        timeAfter: [String],
        timeBefore: [String],
        weekdays: [Int],
        weekdaysAutoFilled: Bool,
        durationSeconds: Int?,
        dryRun: Bool
    ) -> [String: Any] {
        let auto = DemoAutomation(
            id: UUID().uuidString,
            name: name,
            enabled: true,
            triggerType: "presence",
            accessoryName: nil,
            pressType: nil,
            serviceIndex: nil,
            characteristic: nil,
            triggerValue: nil,
            time: nil,
            inlineActions: sceneName == nil,
            actions: actions ?? [],
            sceneName: sceneName,
            conditions: conditions,
            timeAfter: timeAfter,
            timeBefore: timeBefore,
            weekdays: weekdays,
            weekdaysAutoFilled: weekdaysAutoFilled,
            durationSeconds: durationSeconds,
            presenceEvent: presence.event.rawValue,
            presenceUsers: presence.users.rawValue,
            presenceSummary: presence.summary
        )
        if !dryRun { automations.append(auto) }
        return auto.createResult(dryRun: dryRun)
    }

    @MainActor
    static func deleteAutomation(id: String, dryRun: Bool) throws -> [String: Any]? {
        guard let idx = try automationIndex(for: id) else { return nil }
        let auto = automations[idx]
        let sceneCount = auto.attachedSceneNames.count
        if dryRun { return ["dry_run": true, "name": auto.name, "scene_count": sceneCount] }
        automations.remove(at: idx)
        return ["deleted": true, "name": auto.name]
    }

    @MainActor
    static func enableAutomation(id: String, enabled: Bool) throws -> [String: Any]? {
        guard let idx = try automationIndex(for: id) else { return nil }
        automations[idx].enabled = enabled
        return ["name": automations[idx].name, "enabled": enabled]
    }

    /// Add/remove attached scenes in place (rewire). Mirrors `updateAutomationActionSets`.
    /// Resolves the automation and every scene to (name, UUID) so the result carries
    /// the same `id` / `*_ids` keys as the real method.
    @MainActor
    static func updateAutomation(id: String, addScenes: [String], removeScenes: [String], dryRun: Bool) throws -> [String: Any]? {
        guard let idx = try automationIndex(for: id) else { return nil }
        let before = automations[idx].attachedSceneNames
        var warnings: [String] = []
        var toAdd: [DemoScene] = []
        for query in addScenes {
            if let scene = scenes.first(where: { $0.matches(query) }) {
                if before.contains(scene.name) {
                    warnings.append("Already attached, skipping add: \(scene.name)")
                } else {
                    toAdd.append(scene)
                }
            } else {
                throw HomeKitManager.ControlError.sceneNotFound(query)
            }
        }
        var toRemove: [String] = []
        for query in removeScenes {
            let resolvedName = scenes.first(where: { $0.matches(query) })?.name ?? query
            if let attachedName = before.first(where: { $0.localizedCaseInsensitiveCompare(resolvedName) == .orderedSame }) {
                toRemove.append(attachedName)
            } else {
                warnings.append("Scene not attached to this automation (remove): \(query)")
            }
        }
        func sceneIDs(_ names: [String]) -> [String] {
            names.compactMap { name in scenes.first(where: { $0.name == name })?.id }
        }
        var result: [String: Any] = [
            "id": automations[idx].id,
            "name": automations[idx].name,
            "home": homeName,
            "before": before,
            "before_ids": sceneIDs(before),
            "to_add": toAdd.map(\.name),
            "to_add_ids": toAdd.map(\.id),
            "to_remove": toRemove,
            "to_remove_ids": sceneIDs(toRemove),
            "warnings": warnings,
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }
        var attached = Set(before)
        toRemove.forEach { attached.remove($0) }
        toAdd.forEach { attached.insert($0.name) }
        let after = Array(attached).sorted()
        // `after` is the full attached set. `attachedSceneNames` always re-adds
        // the primary (inline or named) scene, so drop it when it was removed;
        // otherwise a removed scene would reappear on the next read.
        if automations[idx].inlineActions, !after.contains(automations[idx].name) {
            automations[idx].inlineActions = false
            automations[idx].actions = []
        }
        if let primary = automations[idx].sceneName, !after.contains(primary) {
            automations[idx].sceneName = nil
        }
        automations[idx].extraSceneNames = after
        result["dry_run"] = false
        result["after"] = after
        result["after_ids"] = sceneIDs(after)
        return result
    }

    /// Plan (and with `apply`, perform) an accessory replacement across demo
    /// automations. Mirrors `migrateAutomationActions` by feeding demo state into
    /// the same `ActionMigration` planner. Demo inline-action automations are the
    /// only demo action sets that carry per-accessory actions; they are modeled as
    /// visible scenes (that is what `create` makes on real HomeKit). Named demo
    /// scenes carry no actions, so they never appear in a plan.
    @MainActor
    static func migrateActions(
        oldAccessory oldQuery: String, newAccessories newQueries: [String], automationID: String?, apply: Bool
    ) throws -> [String: Any] {
        func find(_ query: String) throws -> DemoAccessory? {
            switch HomeKitManager.matchIdentifier(query, in: accessories, id: \.id, name: \.name) {
            case .found(let acc): return acc
            case .ambiguous(let matches):
                throw HomeKitManager.ControlError.ambiguousAccessory(
                    query, HomeKitManager.formatCandidates(matches.map { ($0.name, $0.id) }))
            case .notFound: return nil
            }
        }
        guard !newQueries.isEmpty else {
            throw HomeKitManager.ControlError.invalidArgument("Provide at least one replacement accessory")
        }
        let hit = try find(oldQuery).map {
            ActionMigration.LookupHit(id: $0.id, name: $0.name, room: roomName(for: $0.roomID), allowed: true)
        }
        let old: ActionMigration.OldAccessory
        switch ActionMigration.resolveOld(query: oldQuery, hit: hit) {
        case .resolved(let resolved): old = resolved
        case .restricted, .notFound: throw HomeKitManager.ControlError.accessoryNotFound(oldQuery)
        }
        var replacements: [DemoAccessory] = []
        for query in newQueries {
            guard let acc = try find(query) else { throw HomeKitManager.ControlError.accessoryNotFound(query) }
            guard acc.id.caseInsensitiveCompare(old.id) != .orderedSame else {
                throw HomeKitManager.ControlError.invalidArgument("'\(query)' is the accessory being replaced")
            }
            guard !replacements.contains(where: { $0.id == acc.id }) else {
                throw HomeKitManager.ControlError.invalidArgument("Replacement '\(acc.name)' is listed more than once")
            }
            replacements.append(acc)
        }
        let models = replacements.map(migrationModel)

        let indices: [Int]
        if let automationID {
            guard let idx = try automationIndex(for: automationID) else {
                throw HomeKitManager.ControlError.triggerNotFound(automationID)
            }
            indices = [idx]
        } else {
            indices = Array(automations.indices)
        }
        let plans = ActionMigration.plan(
            automations: indices.map { migrationSnapshot($0, oldName: old.name) }, old: old, replacements: models)
        let warnings = ActionMigration.warnings(old: old, plans: plans)
        guard apply else {
            return ActionMigration.report(
                home: homeName, old: old, replacements: models, automationFilter: automationID, plans: plans,
                unattachedScenes: [], applyResults: nil, warnings: warnings)
        }

        var results: [String: ActionMigration.ApplyResult] = [:]
        for plan in ActionMigration.setsToApply(plans) {
            guard let idx = automations.firstIndex(where: { $0.id == plan.actionSetID }) else { continue }
            let removedIDs = Set(plan.removals.map(\.actionID))
            var kept: [[String: String]] = []
            for (offset, action) in automations[idx].actions.enumerated()
                where !removedIDs.contains("\(automations[idx].id).action.\(offset)") {
                kept.append(action)
            }
            let added = plan.additions.map {
                ["accessory": $0.accessoryName, "characteristic": $0.characteristicName, "value": $0.value.display]
            }
            automations[idx].actions = kept + added
            let reread = migrationSnapshot(idx).actionSets.first?.rows ?? []
            let verification = ActionMigration.verify(
                expected: plan.expected,
                actual: reread.map { .init(characteristicID: $0.characteristicID, value: $0.value) })
            results[plan.actionSetID] = .init(
                status: .applied, addedActions: added.indices.map { "\(automations[idx].id).action.\(kept.count + $0)" },
                removedActionIDs: plan.removals.map(\.actionID), verification: verification,
                error: verification.verified ? nil : "The scene does not contain exactly the planned actions", note: nil)
        }
        return ActionMigration.report(
            home: homeName, old: old, replacements: models, automationFilter: automationID, plans: plans,
            unattachedScenes: [], applyResults: results, warnings: warnings)
    }

    /// Demo characteristic names. Demo state uses `power_state`; action rows use `power`.
    private static func demoCharacteristicName(_ stateKey: String) -> String {
        stateKey == "power_state" ? "power" : stateKey
    }

    private static let demoReadOnly: Set<String> = [
        "motion_detected", "current_temperature", "current_position", "lock_current_state",
        "current_heating_cooling_state",
    ]

    @MainActor
    private static func migrationModel(_ acc: DemoAccessory) -> ActionMigration.Accessory {
        let names = state(for: acc.id).keys.map(demoCharacteristicName).sorted()
        return .init(
            id: acc.id, name: acc.name, room: roomName(for: acc.roomID),
            services: [.init(
                id: acc.serviceID, name: acc.name, type: acc.category,
                characteristics: names.map {
                    .init(id: "\(acc.id).\($0)", type: $0, name: $0, writable: !demoReadOnly.contains($0))
                })])
    }

    @MainActor
    private static func migrationSnapshot(_ idx: Int, oldName: String? = nil) -> ActionMigration.AutomationSnapshot {
        let auto = automations[idx]
        var sets: [ActionMigration.ActionSetSnapshot] = []
        if auto.inlineActions {
            let rows: [ActionMigration.ActionRow] = auto.actions.enumerated().compactMap { offset, action in
                guard let query = action["accessory"],
                      let acc = accessories.first(where: {
                          $0.id.caseInsensitiveCompare(query) == .orderedSame
                              || $0.name.localizedCaseInsensitiveCompare(query) == .orderedSame }),
                      let name = action["characteristic"] ?? action["property"],
                      let value = action["value"] else { return nil }
                return .init(
                    actionID: "\(auto.id).action.\(offset)", accessoryID: acc.id, accessoryName: acc.name,
                    room: roomName(for: acc.roomID), serviceID: acc.serviceID, serviceName: acc.name,
                    serviceType: acc.category, characteristicID: "\(acc.id).\(name)", characteristicType: name,
                    characteristicName: name, value: ActionMigration.Value(parsing: value))
            }
            sets.append(.init(
                id: auto.id, name: auto.name, visible: true, rows: rows, nonWriteActionCount: 0,
                usedBy: [.init(id: auto.id, name: auto.name)]))
        }
        let summary = auto.summaryDict()
        return .init(
            id: auto.id, name: auto.name, enabled: auto.enabled, triggerType: auto.triggerType,
            triggerSummary: summary["event_summary"] as? String ?? auto.triggerType,
            // Demo automations record their trigger accessory by name.
            triggerUsesOldAccessory: oldName.map { auto.accessoryName?.localizedCaseInsensitiveCompare($0) == .orderedSame } ?? false,
            actionSets: sets)
    }

    /// Append a characteristic condition to an automation's predicate. Mirrors
    /// `addAutomationCondition`. Resolves the condition accessory by id/name.
    @MainActor
    static func addAutomationCondition(
        id: String,
        accessoryID: String,
        room: String?,
        property: String,
        value: String,
        comparison: ConditionComparison = .equal,
        serviceSelector: [String: String] = [:],
        dryRun: Bool
    ) throws -> AutomationConditionResult {
        guard let aIdx = try automationIndex(for: id) else { return .automationNotFound }
        // Demo "time" automations model the time-based HMEventTrigger that
        // `createTimeAutomation` builds, which does carry a predicate, so they
        // accept conditions like any other event automation.
        guard let acc = accessories.first(where: { $0.id == accessoryID || $0.name.lowercased() == accessoryID.lowercased() }) else {
            return .accessoryNotFound
        }
        let countAfter = automations[aIdx].conditions.count + 1
        var result: [String: Any] = [
            "dry_run": dryRun,
            "name": automations[aIdx].name,
            "accessory": acc.name,
            "property": property,
            "value": value,
            "operator": comparison.apiValue,
            "condition_count_after": countAfter,
        ]
        // Echo the room only when a name-based room hint was supplied (mirrors the
        // real method, which omits it on UUID lookups).
        if let room { result["room"] = room }
        // Demo accessories have one service each, so a selector is echoed and
        // stored as given rather than resolved (#87).
        for (key, selectorValue) in serviceSelector { result[key] = selectorValue }
        if !dryRun {
            automations[aIdx].conditions.append(
                ["accessory": acc.name, "property": property, "value": value,
                 "operator": comparison.apiValue].merging(serviceSelector) { current, _ in current })
        }
        return .ok(result)
    }

    /// Edit an automation in place. Mirrors `HomeKitManager.editAutomation`: only the
    /// fields passed change, `weekdays: []` means every day, empty `conditions` /
    /// time echoes remove them, and timing edits on a time-based result without a
    /// weekday gate auto-fill all 7 days. Returns nil when the automation is unknown.
    @MainActor
    static func editAutomation(
        id: String,
        newName: String?,
        time: String?,
        weekdays: [Int]?,
        conditions: [[String: String]]?,
        timeEchoes: (after: [String], before: [String])?,
        durationSeconds: Int?,
        clearDuration: Bool,
        dryRun: Bool
    ) throws -> [String: Any]? {
        guard let idx = try automationIndex(for: id) else { return nil }
        let before = automations[idx]
        var edited = before
        if let newName { edited.name = newName }
        if let time {
            edited.triggerType = "time"
            edited.time = time
            edited.accessoryName = nil
            edited.pressType = nil
            edited.serviceIndex = nil
            edited.characteristic = nil
            edited.triggerValue = nil
            // A threshold trigger's bounds describe a characteristic event; leaving them set
            // would keep reporting a range on an automation that now fires on a clock.
            edited.thresholdMin = nil
            edited.thresholdMax = nil
        }
        if let conditions { edited.conditions = conditions }
        if let timeEchoes {
            edited.timeAfter = timeEchoes.after
            edited.timeBefore = timeEchoes.before
        }
        if let weekdays {
            edited.weekdays = Array(Set(weekdays)).sorted()
            edited.weekdaysAutoFilled = false
        }
        let touchesTiming = time != nil || weekdays != nil || timeEchoes != nil
        let isTimeBased = edited.triggerType == "time" || !edited.timeAfter.isEmpty || !edited.timeBefore.isEmpty
        let preservingOvernightSchedule = timeEchoes != nil && weekdays == nil && time == nil
            && before.overnightSummary != nil && edited.overnightSummary != nil
        if touchesTiming, isTimeBased, edited.weekdays.isEmpty, !preservingOvernightSchedule {
            edited.weekdays = [1, 2, 3, 4, 5, 6, 7]
            edited.weekdaysAutoFilled = true
        }
        if let durationSeconds { edited.durationSeconds = durationSeconds }
        if clearDuration { edited.durationSeconds = nil }

        var changes: [String] = []
        if edited.conditions != before.conditions || edited.timeAfter != before.timeAfter
            || edited.timeBefore != before.timeBefore { changes.append("predicate") }
        if edited.weekdays != before.weekdays { changes.append("weekdays") }
        if time != nil { changes.append("events") }
        if durationSeconds != nil || clearDuration { changes.append("duration") }
        if edited.name != before.name { changes.append("name") }

        var planned: [String: Any] = ["name": edited.name]
        if let time { planned["time"] = time; planned["trigger_type"] = "time" }
        if weekdays != nil || edited.weekdaysAutoFilled { planned["weekdays"] = edited.weekdays }
        if edited.weekdaysAutoFilled { planned["weekdays_auto_filled"] = true }
        if changes.contains("predicate") {
            planned["conditions"] = edited.conditionRows
            planned["time_after"] = edited.timeAfter
            planned["time_before"] = edited.timeBefore
        }
        if let durationSeconds { planned["duration_seconds"] = durationSeconds }
        if clearDuration { planned["duration_seconds"] = NSNull() }

        var result: [String: Any] = [
            "id": before.id,
            "name": edited.name,
            "home": homeName,
            "changes": changes,
            "before": before.detailDict(),
            "planned": planned,
            "dry_run": dryRun,
        ]
        if changes.isEmpty { result["unchanged"] = true }
        if !dryRun, !changes.isEmpty {
            automations[idx] = edited
            result["automation"] = edited.detailDict()
            result["verified"] = true
        }
        return result
    }

    enum AutomationConditionResult {
        case ok([String: Any])
        case automationNotFound
        case accessoryNotFound
    }

    // MARK: - Internal helpers

    private static func writableFormat(for key: String) -> String? {
        switch key {
        case "power_state": HMCharacteristicMetadataFormatBool
        case "hue", "target_temperature", "rotation_speed": HMCharacteristicMetadataFormatFloat
        case "brightness", "target_heating_cooling_state", "target_position", "lock_target_state":
            HMCharacteristicMetadataFormatInt
        default: nil
        }
    }

    @MainActor
    private static func state(for id: String) -> [String: String] {
        accessoryState[id] ?? [:]
    }

    @MainActor
    private static func roomName(for roomID: String) -> String {
        rooms.first { $0.id == roomID }?.name ?? "Default Room"
    }

    // MARK: - Model types

    struct Room {
        let id: String
        var name: String
        func matches(_ idOrName: String) -> Bool {
            id == idOrName || name.localizedCaseInsensitiveCompare(idOrName) == .orderedSame
        }
    }

    struct DemoZone {
        let id: String
        var name: String
        var roomIDs: [String]
        func matches(_ idOrName: String) -> Bool {
            id == idOrName || name.localizedCaseInsensitiveCompare(idOrName) == .orderedSame
        }
    }

    /// One accessory per (category, room) interesting combination. Names use
    /// generic descriptors — no brand names, no personal identifiers. `name` and
    /// `roomID` are mutable so rename / assign-room can update them in place.
    struct DemoAccessory {
        let id: String
        var name: String
        let category: String  // matches CharacteristicMapper.inferredCategoryName
        var roomID: String
        let manufacturer: String
        /// Matter node id for demo accessories that model a Matter device.
        var matterNodeID: UInt64? = nil

        func summaryDict(roomName: String, state: [String: String]) -> [String: Any] {
            var dict: [String: Any] = [
                "id": id,
                "name": name,
                "category": category,
                "reachable": true,
                "room": roomName,
                "manufacturer": manufacturer,
            ]
            if let nodeID = AccessoryModel.matterNodeIDString(matterNodeID) {
                dict["matter_node_id"] = nodeID
            }
            if !state.isEmpty { dict["state"] = state }
            return dict
        }

        var serviceID: String {
            // The demo lock's service must be discoverable as an exact UUID.
            category == "lock" ? "00000000-0000-4000-8000-000000000222" : "\(id).demo-service"
        }

        var serviceName: String { "Demo Service" }
        var serviceType: String { category == "lock" ? "lock" : "demo" }
        var serviceDescriptor: [String: String] {
            ["id": serviceID, "name": serviceName, "type": serviceType]
        }

        func detailDict(
            roomName: String,
            state: [String: String],
            refresh: Bool
        ) -> [String: Any] {
            var dict = summaryDict(roomName: roomName, state: state)
            dict["bridged"] = false
            dict["model"] = "Demo \(category.capitalized)"
            dict["firmware"] = "1.0"
            let observedAt = Date()
            var readReport = AccessoryReadReport()
            let characteristics: [[String: Any]] = state.sorted { $0.key < $1.key }.map {
                name, value in
                let characteristicID = UUID()
                let characteristic: [String: Any] = [
                    "name": name,
                    "type": "demo.\(name)",
                    "value": value,
                    "writable": writableFormat(for: name) != nil,
                ]
                if refresh {
                    readReport.record(
                        characteristicID: characteristicID,
                        attestation: .completed(succeeded: true, at: observedAt)
                    )
                }
                return readReport.attesting(
                    characteristic,
                    characteristicID: characteristicID
                )
            }
            var service: [String: Any] = serviceDescriptor
            service["characteristics"] = characteristics
            dict["services"] = [service]
            return refresh
                ? readReport.applyingFreshness(to: dict)
                : AccessoryReadReport.applyingNoRefresh(to: dict)
        }
    }

    struct DemoScene {
        let id: String
        var name: String
        var rooms: [String]
        var actions: [[String: String]]
        var actionCount: Int { actions.count }

        func matches(_ idOrName: String) -> Bool {
            id == idOrName || name.localizedCaseInsensitiveCompare(idOrName) == .orderedSame
        }

        func detailDict() -> [String: Any] {
            [
                "id": id,
                "name": name,
                "home_name": homeName,
                "action_count": actionCount,
                "actions": actions,
                "type": "user_defined",
                "rooms": rooms,
                "last_execution_date": NSNull(),
            ]
        }
    }

    /// In-memory automation record. Stores enough to render the list summary, the
    /// get detail, and the create-return shape that the CLI/MCP formatters read,
    /// without reproducing HMEventTrigger semantics.
    struct DemoAutomation {
        let id: String
        var name: String
        var enabled: Bool
        // "button" | "characteristic" | "threshold" | "time" | "presence"
        var triggerType: String
        var accessoryName: String?
        var pressType: String?
        var serviceIndex: Int?
        var characteristic: String?
        var triggerValue: String?
        /// Threshold trigger bounds (`triggerType == "threshold"` only). An absent side is
        /// an unbounded side, matching the one-sided `HMNumberRange` HomeKit stores.
        var thresholdMin: String? = nil
        var thresholdMax: String? = nil
        var time: String?
        var inlineActions: Bool
        var actions: [[String: String]]
        var sceneName: String?
        var conditions: [[String: String]]
        var timeAfter: [String]
        var timeBefore: [String]
        var weekdays: [Int]
        var weekdaysAutoFilled: Bool
        var durationSeconds: Int?
        /// Presence trigger fields (`triggerType == "presence"` only).
        var presenceEvent: String? = nil
        var presenceUsers: String? = nil
        var presenceSummary: String? = nil
        /// Scenes attached via `rewire` on top of the original target.
        var extraSceneNames: [String] = []

        func matches(_ idOrName: String) -> Bool {
            id.caseInsensitiveCompare(idOrName) == .orderedSame
                || name.localizedCaseInsensitiveCompare(idOrName) == .orderedSame
        }

        var attachedSceneNames: [String] {
            var names: [String] = []
            if inlineActions { names.append(name) }
            else if let sceneName { names.append(sceneName) }
            names.append(contentsOf: extraSceneNames)
            return Array(Set(names)).sorted()
        }

        private var eventSummary: String {
            switch triggerType {
            case "time": return "at \(time ?? "?")"
            case "presence": return presenceSummary ?? "on presence change"
            case "characteristic": return "\(accessoryName ?? "?") \(characteristic ?? "?") = \(triggerValue ?? "?")"
            case "threshold":
                let range = AutomationThreshold.describe(
                    min: thresholdMin, max: thresholdMax, characteristic: characteristic ?? "?"
                )
                return "\(accessoryName ?? "?") \(range)"
            default: return "\(accessoryName ?? "?") \(pressType ?? "single") press"
            }
        }

        /// Scene references in the uniform list/get shape (issue #76) —
        /// mirrors AccessoryModel.triggerActionSetSummaries, including the "id"
        /// key (resolved from the demo scene list when the name matches).
        @MainActor
        private func actionSetSummaries() -> [[String: Any]] {
            attachedSceneNames.map { sceneName in
                var dict: [String: Any] = [
                    "name": sceneName, "action_count": inlineActions ? actions.count : 1, "last_execution_date": NSNull(),
                ]
                if let scene = DemoFixtures.scenes.first(where: { $0.name == sceneName }) {
                    dict["id"] = scene.id
                }
                return dict
            }
        }

        /// list shape — mirrors AccessoryModel.automationSummary.
        @MainActor
        func summaryDict() -> [String: Any] {
            [
                "id": id,
                "name": name,
                "enabled": enabled,
                "home": homeName,
                "trigger_type": triggerType,
                "event_summary": eventSummary,
                "scenes": attachedSceneNames,
                "action_sets": actionSetSummaries(),
            ]
        }

        var overnightSummary: [String: Any]? {
            let bounds = timeAfter.compactMap { TimeCondition.parse($0, relation: .after) }
                + timeBefore.compactMap { TimeCondition.parse($0, relation: .before) }
            return TimeCondition.overnightSummary(bounds)
        }

        var conditionRows: [[String: Any]] {
            var rows: [[String: Any]] = conditions.map { $0 as [String: Any] }
            if let overnightSummary { rows.append(overnightSummary) }
            else {
                for (relation, times) in [("after", timeAfter), ("before", timeBefore)] {
                    rows += times.map { ["type": "time", "relation": relation, "time": $0, "summary": "\(relation) \($0)"] }
                }
            }
            return rows
        }

        /// get shape — events[] + action_sets[].
        @MainActor
        func detailDict() -> [String: Any] {
            let temperatureType = characteristic
                .flatMap { CharacteristicMapper.characteristicType(forName: $0) }
                .flatMap { CharacteristicMapper.isCelsiusTemperature($0) ? $0 : nil }
            func temperatureNumber(_ text: String) -> NSNumber? {
                guard temperatureType != nil else { return nil }
                return AutomationThreshold.finiteNumber(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .map { NSNumber(value: $0) }
            }
            var events: [[String: Any]] = []
            switch triggerType {
            case "time":
                events.append(["accessory": "Time", "press_type": time ?? "?"])
            case "presence":
                events.append(["type": "presence", "trigger_type": "presence", "summary": presenceSummary ?? "on presence change"])
            case "characteristic":
                var event: [String: Any] = [
                    "accessory": accessoryName ?? "?",
                    "press_type": "\(characteristic ?? "?") = \(triggerValue ?? "?")",
                ]
                if let temperatureType, let triggerValue, let number = temperatureNumber(triggerValue) {
                    event["type"] = "characteristic"
                    event["trigger_type"] = "characteristic"
                    event["characteristic"] = characteristic
                    event["trigger_value"] = AccessoryModel.automationEventValue(number, charType: temperatureType)
                    event["trigger_value_display"] = CharacteristicMapper.formatValue(number, for: temperatureType)
                }
                events.append(event)
            case "threshold":
                // Demo events have no HomeKit event UUID. Keep Celsius bounds numeric
                // like live readback and preserve the existing text for other sensors.
                var thresholdEvent: [String: Any] = [
                    "type": "threshold",
                    "trigger_type": "threshold",
                    "accessory": accessoryName ?? "?",
                    "characteristic": characteristic ?? "?",
                    "summary": AutomationThreshold.describeRange(min: thresholdMin, max: thresholdMax),
                ]
                if let thresholdMin { thresholdEvent["min"] = temperatureNumber(thresholdMin) as Any? ?? thresholdMin }
                if let thresholdMax { thresholdEvent["max"] = temperatureNumber(thresholdMax) as Any? ?? thresholdMax }
                events.append(thresholdEvent)
            default:
                var e: [String: Any] = ["accessory": accessoryName ?? "?", "press_type": pressType ?? "single"]
                if let serviceIndex { e["service_index"] = serviceIndex }
                events.append(e)
            }
            var detail: [String: Any] = [
                "id": id,
                "name": name,
                "enabled": enabled,
                "home": homeName,
                "trigger_type": triggerType,
                "events": events,
                "action_sets": actionSetSummaries(),
            ]
            if !conditionRows.isEmpty { detail["conditions"] = conditionRows }
            return detail
        }

        /// create-return shape — mirrors HomeKitManager.createAutomation / createTimeAutomation.
        func createResult(dryRun: Bool) -> [String: Any] {
            var result: [String: Any] = [
                "id": id,
                "name": name,
                "home": homeName,
                "trigger_type": triggerType,
                "enabled": enabled,
                "dry_run": dryRun,
                "action_count": actions.count,
            ]
            if let accessoryName { result["accessory"] = accessoryName }
            if let time { result["time"] = time }
            result["time_window"] = overnightSummary
            switch triggerType {
            case "button":
                result["press_type"] = pressType ?? "single"
                if let serviceIndex { result["service_index"] = serviceIndex }
            case "characteristic":
                result["characteristic"] = characteristic
                result["trigger_value"] = triggerValue
            case "threshold":
                // Same fields the live create echoes, and no extra ones: a caller must not
                // get a field in demo output that production never returns.
                result["characteristic"] = characteristic
                if let thresholdMin { result["threshold_min"] = thresholdMin }
                if let thresholdMax { result["threshold_max"] = thresholdMax }
            case "presence":
                result["presence_event"] = presenceEvent
                result["presence_users"] = presenceUsers
                result["event_summary"] = presenceSummary
            default:
                break
            }
            if inlineActions {
                result["inline_actions"] = true
                result["actions"] = actions
            } else if let sceneName {
                result["scene"] = sceneName
            }
            if !conditions.isEmpty { result["conditions"] = conditions }
            if !timeAfter.isEmpty { result["time_after"] = timeAfter }
            if !timeBefore.isEmpty { result["time_before"] = timeBefore }
            if !weekdays.isEmpty {
                result["weekdays"] = weekdays
                result["weekdays_auto_filled"] = weekdaysAutoFilled
            }
            if let durationSeconds { result["duration_seconds"] = durationSeconds }
            return result
        }
    }

    // MARK: - Seed data

    private static let seedRooms: [Room] = [
        Room(id: livingRoomID, name: "Living Room"),
        Room(id: kitchenID, name: "Kitchen"),
        Room(id: bedroomID, name: "Bedroom"),
    ]

    private static let seedAccessories: [DemoAccessory] = [
        // Living Room
        DemoAccessory(id: "00000000-0000-4000-8000-000000000100", name: "Floor Lamp", category: "lightbulb", roomID: livingRoomID, manufacturer: "Eve", matterNodeID: 0x2A),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000101", name: "TV Light Strip", category: "lightbulb", roomID: livingRoomID, manufacturer: "Hue"),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000102", name: "Thermostat", category: "thermostat", roomID: livingRoomID, manufacturer: "Ecobee"),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000103", name: "Window Blinds", category: "window_covering", roomID: livingRoomID, manufacturer: "Lutron"),
        // Kitchen
        DemoAccessory(id: "00000000-0000-4000-8000-000000000110", name: "Counter Light", category: "lightbulb", roomID: kitchenID, manufacturer: "Hue"),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000111", name: "Coffee Maker", category: "outlet", roomID: kitchenID, manufacturer: "Eve"),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000112", name: "Motion Sensor", category: "sensor", roomID: kitchenID, manufacturer: "Aqara"),
        // Bedroom
        DemoAccessory(id: "00000000-0000-4000-8000-000000000120", name: "Bedside Lamp", category: "lightbulb", roomID: bedroomID, manufacturer: "Hue"),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000121", name: "Ceiling Fan", category: "fan", roomID: bedroomID, manufacturer: "Lutron"),
        DemoAccessory(id: "00000000-0000-4000-8000-000000000122", name: "Door Lock", category: "lock", roomID: bedroomID, manufacturer: "Schlage"),
    ]

    /// Values match what `CharacteristicMapper.formatValue` produces against real
    /// HMHome data — pre-formatted units on temperatures, lower-case lock states.
    private static let defaultAccessoryState: [String: [String: String]] = [
        "00000000-0000-4000-8000-000000000100": ["power_state": "On", "brightness": "60"],
        "00000000-0000-4000-8000-000000000101": ["power_state": "On", "brightness": "40", "hue": "212"],
        "00000000-0000-4000-8000-000000000102": [
            "current_temperature": "70.5°F", "target_temperature": "72°F",
            "current_heating_cooling_state": "heat", "target_heating_cooling_state": "heat",
        ],
        "00000000-0000-4000-8000-000000000103": ["current_position": "100", "target_position": "100"],
        "00000000-0000-4000-8000-000000000110": ["power_state": "Off"],
        "00000000-0000-4000-8000-000000000111": ["power_state": "Off"],
        "00000000-0000-4000-8000-000000000112": ["motion_detected": "No"],
        "00000000-0000-4000-8000-000000000120": ["power_state": "Off"],
        "00000000-0000-4000-8000-000000000121": ["power_state": "On", "rotation_speed": "50"],
        "00000000-0000-4000-8000-000000000122": ["lock_current_state": "locked", "lock_target_state": "locked"],
    ]

    private static let seedScenes: [DemoScene] = {
        func scene(
            _ id: String, _ name: String, rooms: [String], targets: [(String, String, String)]
        ) -> DemoScene {
            let actions = targets.compactMap { accessoryName, characteristic, value -> [String: String]? in
                guard let accessory = seedAccessories.first(where: { $0.name == accessoryName }),
                      let room = seedRooms.first(where: { $0.id == accessory.roomID }) else { return nil }
                return [
                    "accessory": accessory.name, "accessory_id": accessory.id, "room": room.name,
                    "characteristic": characteristic, "value": value,
                ]
            }
            return DemoScene(id: id, name: name, rooms: rooms, actions: actions)
        }

        return [
            scene("00000000-0000-4000-8000-000000000200", "Good Morning", rooms: ["Bedroom", "Kitchen"], targets: [
                ("Bedside Lamp", "power_state", "On"), ("Ceiling Fan", "power_state", "Off"),
                ("Counter Light", "power_state", "On"), ("Coffee Maker", "power_state", "On"),
            ]),
            scene("00000000-0000-4000-8000-000000000201", "Good Night", rooms: ["Bedroom", "Kitchen", "Living Room"], targets: [
                ("Bedside Lamp", "power_state", "Off"), ("Ceiling Fan", "power_state", "On"),
                ("Counter Light", "power_state", "Off"), ("Floor Lamp", "power_state", "Off"),
                ("Window Blinds", "target_position", "0"),
            ]),
            scene("00000000-0000-4000-8000-000000000202", "Movie Time", rooms: ["Living Room"], targets: [
                ("Floor Lamp", "brightness", "20"), ("TV Light Strip", "brightness", "30"),
                ("Window Blinds", "target_position", "0"),
            ]),
        ]
    }()

    // MARK: - Counts / scene summaries (read)

    @MainActor
    static var sceneSummaries: [[String: Any]] {
        scenes.map { scene in
            [
                "id": scene.id,
                "name": scene.name,
                "action_count": scene.actionCount,
                "type": "user_defined",
                "rooms": scene.rooms,
                "last_execution_date": NSNull(),
            ]
        }
    }

    @MainActor
    static var demoAccessoryCount: Int { accessories.count }
    static var demoHomeCount: Int {
        UIRegressionEnvironment.integer("HOMECLAW_UI_HOME_COUNT", default: 1, range: 1...50)
    }

    @MainActor static func homeSummaries() -> [[String: Any]] {
        (1...demoHomeCount).map { index in
            var home = homeSummary()
            if index > 1 {
                home["id"] = String(format: "00000000-0000-4000-8000-%012d", index)
                home["name"] = "Demo Home \(index)"
                home["is_primary"] = false
            }
            return home
        }
    }
}
