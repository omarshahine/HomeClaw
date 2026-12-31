import HomeKit

private extension NSExpression {
    /// `NSExpression.constantValue` is only defined on the constant-expression
    /// subclass and throws ObjC NSInvalidArgumentException on any other type
    /// (notably NSFunctionExpression). HomeKit returns function expressions in
    /// some automation predicates, which crashes the whole process. Guard with
    /// expressionType.
    var safeConstantValue: Any? {
        expressionType == .constantValue ? constantValue : nil
    }
}

/// Converts HomeKit objects into serializable dictionaries for MCP tool responses and CLI output.
enum AccessoryModel {
    /// Formats `HMAccessory.matterNodeID` the way Matter's operational mDNS
    /// instance name does (`<compressed fabric id>-<node id>`): uppercase,
    /// zero-padded to 16 hex digits. It is a string so 64-bit values survive
    /// JSON consumers that parse numbers as doubles. Returns nil for
    /// non-Matter accessories (nil) and for node id 0, so callers omit the key.
    static func matterNodeIDString(_ nodeID: UInt64?) -> String? {
        guard let nodeID, nodeID != 0 else { return nil }
        let hex = String(nodeID, radix: 16, uppercase: true)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex
    }

    /// Adds `matter_node_id` to an accessory dictionary when the accessory has one.
    static func addMatterNodeID(to dict: inout [String: Any], accessory: HMAccessory) {
        if let nodeID = matterNodeIDString(accessory.matterNodeID) {
            dict["matter_node_id"] = nodeID
        }
    }

    /// The serial number HomeKit already holds. This performs no read. It is not a unique
    /// key: accessories behind one bridge often share it.
    static func serialNumber(of accessory: HMAccessory) -> String? {
        serialNumberCharacteristics(of: accessory).lazy
            .compactMap { $0.value as? String }.first { !$0.isEmpty }
    }

    static func serialNumberCharacteristics(of accessory: HMAccessory) -> [HMCharacteristic] {
        accessory.services.filter { $0.serviceType == HMServiceTypeAccessoryInformation }
            .flatMap(\.characteristics)
            .filter { CharacteristicMapper.name(for: $0.characteristicType) == "serial_number" }
    }

    /// Summary of a home.
    static func homeSummary(_ home: HMHome) -> [String: Any] {
        [
            "id": home.uniqueIdentifier.uuidString,
            "name": home.name,
            "is_primary": home.isPrimary,
            "room_count": home.rooms.count,
            "accessory_count": home.accessories.count,
            "scene_count": home.actionSets.count,
        ]
    }

    /// Summary of a room (accessories populated separately by caller with cache-aware logic).
    static func roomSummary(_ room: HMRoom) -> [String: Any] {
        [
            "id": room.uniqueIdentifier.uuidString,
            "name": room.name,
            "accessory_count": room.accessories.count,
        ]
    }

    /// Brief summary of an accessory (for list views).
    /// - Parameters:
    ///   - cachedState: Pre-computed state from cache. If nil, reads from characteristic.value.
    ///   - zone: Zone name from DeviceMap zone resolution.
    ///   - displayName: Disambiguated display name (only included when different from name).
    ///   - semanticType: Semantic type string from DeviceMap inference.
    static func accessorySummary(
        _ accessory: HMAccessory,
        cachedState: [String: String]? = nil,
        zone: String? = nil,
        displayName: String? = nil,
        semanticType: String? = nil,
        bridge: [String: Any]? = nil,
        bridgedAccessoryIDs: [String] = [],
        reachable: Bool? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "id": accessory.uniqueIdentifier.uuidString,
            "name": accessory.name,
            "category": CharacteristicMapper.inferredCategoryName(for: accessory),
            "reachable": reachable ?? accessory.isReachable,
        ]
        if let room = accessory.room {
            dict["room"] = room.name
        }

        // Home app display name (only when different from raw name)
        let homeDisplayName = computeHomeAppDisplayName(for: accessory, roomName: accessory.room?.name)
        if homeDisplayName != accessory.name {
            dict["home_display_name"] = homeDisplayName
        }

        // Enrichment fields
        if let zone { dict["zone"] = zone }
        if let displayName, displayName != accessory.name { dict["display_name"] = displayName }
        if let semanticType { dict["semantic_type"] = semanticType }
        if let manufacturer = accessory.manufacturer { dict["manufacturer"] = manufacturer }
        addMatterNodeID(to: &dict, accessory: accessory)
        addBridgeMetadata(to: &dict, bridge: bridge, bridgedAccessoryIDs: bridgedAccessoryIDs)

        // Use cached state if provided, otherwise read from characteristic objects
        let state: [String: String]
        if let cachedState, !cachedState.isEmpty {
            state = cachedState
        } else {
            var built: [String: String] = [:]
            for service in accessory.services {
                for characteristic in service.characteristics {
                    let name = CharacteristicMapper.name(for: characteristic.characteristicType)
                    if isInterestingState(name) {
                        built[name] = CharacteristicMapper.formatValue(
                            characteristic.value, for: characteristic.characteristicType
                        )
                    }
                }
            }
            state = built
        }
        if !state.isEmpty {
            dict["state"] = state
        }

        let channels = ServiceDiscovery.summaries(discoveryServices(of: accessory))
        if !channels.isEmpty { dict["services"] = channels }
        return dict
    }

    /// Extract only existing metadata and last-known values. This performs no
    /// characteristic reads and cannot copy one gang's collapsed cached power
    /// onto another gang. Supplementary/unknown services aren't control targets.
    static func discoveryServices(of accessory: HMAccessory) -> [ServiceDiscovery.Service] {
        accessory.services.map { service in
            var state: [String: String] = [:]
            for characteristic in service.characteristics {
                let name = CharacteristicMapper.name(for: characteristic.characteristicType)
                if isInterestingState(name), let value = characteristic.value {
                    state[name] = CharacteristicMapper.formatValue(value, for: characteristic.characteristicType)
                }
            }
            return ServiceDiscovery.Service(
                id: service.uniqueIdentifier.uuidString, name: service.name,
                category: CharacteristicMapper.serviceCategory(for: service.serviceType),
                displayAs: displayAs(of: service), index: serviceLabelIndex(of: service),
                controllable: service.characteristics.contains {
                    $0.characteristicType != HMCharacteristicTypeIdentify
                        && CharacteristicMapper.isWritable($0.characteristicType)
                        && $0.properties.contains(HMCharacteristicPropertyWritable)
                },
                state: state
            )
        }
    }

    /// Full detail of an accessory (for get views).
    static func accessoryDetail(
        _ accessory: HMAccessory,
        bridge: [String: Any]? = nil,
        bridgedAccessoryIDs: [String] = [],
        readReport: AccessoryReadReport? = nil,
        reachable: Bool? = nil
    ) -> [String: Any] {
        var dict: [String: Any] = [
            "id": accessory.uniqueIdentifier.uuidString,
            "name": accessory.name,
            "category": CharacteristicMapper.inferredCategoryName(for: accessory),
            "reachable": reachable ?? accessory.isReachable,
            "bridged": accessory.isBridged,
        ]
        if let room = accessory.room {
            dict["room"] = room.name
            dict["room_id"] = room.uniqueIdentifier.uuidString
        }
        if let manufacturer = accessory.manufacturer { dict["manufacturer"] = manufacturer }
        if let model = accessory.model { dict["model"] = model }
        if let firmware = accessory.firmwareVersion { dict["firmware"] = firmware }
        addMatterNodeID(to: &dict, accessory: accessory)
        addBridgeMetadata(
            to: &dict,
            bridge: bridge,
            bridgedAccessoryIDs: bridgedAccessoryIDs,
            includeBridgedAccessoryIDs: true
        )

        // Services and their characteristics
        var services: [[String: Any]] = []
        for service in accessory.services {
            var chars: [[String: Any]] = []
            for characteristic in service.characteristics {
                let charName = CharacteristicMapper.name(for: characteristic.characteristicType)
                var charDict: [String: Any] = [
                    "name": charName,
                    "type": characteristic.characteristicType,
                    "value": CharacteristicMapper.formatValue(
                        characteristic.value, for: characteristic.characteristicType
                    ),
                    "writable": CharacteristicMapper.isWritable(characteristic.characteristicType),
                ]
                if let readReport {
                    charDict = readReport.attesting(
                        charDict,
                        characteristicID: characteristic.uniqueIdentifier
                    )
                }

                if let metadata = characteristic.metadata {
                    var meta: [String: Any] = [:]
                    if let format = metadata.format { meta["format"] = format }
                    if let minValue = metadata.minimumValue { meta["min"] = minValue }
                    if let maxValue = metadata.maximumValue { meta["max"] = maxValue }
                    if let stepValue = metadata.stepValue { meta["step"] = stepValue }
                    if let units = metadata.units { meta["units"] = units }
                    if !meta.isEmpty { charDict["metadata"] = meta }
                }

                chars.append(charDict)
            }

            // `id` and `index` are what `control` accepts as service_id / service_index to
            // target one channel of a multi-gang accessory, where `type` is identical
            // across channels and `name` may repeat.
            var serviceDict: [String: Any] = [
                "id": service.uniqueIdentifier.uuidString,
                "name": service.name,
                "type": service.serviceType,
                "characteristics": chars,
            ]
            if let index = serviceLabelIndex(of: service) { serviceDict["index"] = index }
            if let displayAs = displayAs(of: service) { serviceDict["display_as"] = displayAs }
            services.append(serviceDict)
        }
        dict["services"] = services

        return dict
    }

    private static func addBridgeMetadata(
        to dict: inout [String: Any],
        bridge: [String: Any]?,
        bridgedAccessoryIDs: [String],
        includeBridgedAccessoryIDs: Bool = false
    ) {
        if let bridge {
            dict["bridge"] = bridge
        }

        guard !bridgedAccessoryIDs.isEmpty else { return }
        dict["is_bridge"] = true
        dict["bridged_accessory_count"] = bridgedAccessoryIDs.count
        if includeBridgedAccessoryIDs {
            dict["bridged_accessory_ids"] = bridgedAccessoryIDs
        }
    }

    /// Summary of a scene (action set).
    /// Includes the distinct rooms touched by the scene's actions, so callers
    /// can decide whether the scene is room-scoped or home-scoped.
    static func sceneSummary(_ actionSet: HMActionSet) -> [String: Any] {
        var rooms = Set<String>()
        for action in actionSet.actions {
            guard let write = action as? HMCharacteristicWriteAction<NSCopying> else { continue }
            if let room = write.characteristic.service?.accessory?.room?.name {
                rooms.insert(room)
            }
        }
        return [
            "id": actionSet.uniqueIdentifier.uuidString,
            "name": actionSet.name,
            "action_count": actionSet.actions.count,
            "type": actionSetType(actionSet),
            "rooms": Array(rooms).sorted(),
            "last_execution_date": isoDateOrNull(actionSet.lastExecutionDate),
        ]
    }

    // MARK: - Service selectors on action and condition rows (#87)

    /// The `service_name` / `service_id` / `service_index` keys for a row that
    /// targets a characteristic on the given service.
    ///
    /// Emitted only when the accessory has more than one service carrying the row's
    /// characteristic type (`carrierCount > 1`, e.g. the gangs of a dual relay):
    /// exactly the rows that need a selector to round-trip through `import-scene` /
    /// `update-scene`. Rows on single-service accessories stay byte-identical to
    /// before, and don't pin a service UUID that would stop matching if the
    /// accessory is re-paired. Values are strings because action and condition
    /// rows are `[String: String]` end to end; the write side parses
    /// `service_index` back to a number.
    static func serviceSelectorFields(name: String, id: String, index: Int?, carrierCount: Int) -> [String: String] {
        guard carrierCount > 1 else { return [:] }
        var fields = ["service_name": name, "service_id": id]
        if let index { fields["service_index"] = String(index) }
        return fields
    }

    /// `serviceSelectorFields` for a live characteristic, counting the services on
    /// its accessory that carry the same characteristic type.
    static func serviceSelectorFields(for characteristic: HMCharacteristic) -> [String: String] {
        guard let service = characteristic.service else { return [:] }
        let type = characteristic.characteristicType
        let carriers = service.accessory?.services.filter { candidate in
            candidate.characteristics.contains { $0.characteristicType == type }
        }.count ?? 1
        return serviceSelectorFields(
            name: service.name,
            id: service.uniqueIdentifier.uuidString,
            index: serviceLabelIndex(of: service),
            carrierCount: carriers
        )
    }

    /// `row` with the service selector keys for `characteristic` merged in.
    static func addingServiceSelector(to row: [String: String], for characteristic: HMCharacteristic) -> [String: String] {
        row.merging(serviceSelectorFields(for: characteristic)) { current, _ in current }
    }

    /// Detailed view of a scene including all actions.
    static func sceneDetail(_ actionSet: HMActionSet) -> [String: Any] {
        var detail = sceneSummary(actionSet)
        let actions: [[String: String]] = actionSet.actions.compactMap { action in
            guard let writeAction = action as? HMCharacteristicWriteAction<NSCopying> else { return nil }
            let characteristic = writeAction.characteristic
            let accessory = characteristic.service?.accessory
            return addingServiceSelector(to: [
                "accessory": accessory?.name ?? "Unknown",
                "accessory_id": accessory?.uniqueIdentifier.uuidString ?? "",
                "room": accessory?.room?.name ?? "Default Room",
                "characteristic": CharacteristicMapper.name(for: characteristic.characteristicType),
                "value": "\(writeAction.targetValue)",
            ], for: characteristic)
        }
        detail["actions"] = actions
        detail["action_count"] = actions.count
        return detail
    }

    // MARK: - Automations (Triggers)

    /// ISO-8601 UTC for a HomeKit timestamp, or JSON null when HomeKit recorded
    /// none. Null means "none recorded", not "never ran": HomeKit leaves
    /// `lastExecutionDate` unset for most runs, including hub-run automations (#152).
    static func isoDateOrNull(_ date: Date?) -> Any {
        guard let date else { return NSNull() }
        return ISO8601DateFormatter().string(from: date)
    }

    /// Uniform scene (action set) references for a trigger, shared by list and get
    /// so both surfaces emit the same representation (issue #76): `id` + `name` +
    /// `action_count`, plus `hidden: true` for trigger-owned action sets that the
    /// Home app excludes from `home.actionSets` (their names are opaque UUID
    /// strings, which is why a "name" can look like a UUID).
    static func triggerActionSetSummaries(_ trigger: HMTrigger, home: HMHome?) -> [[String: Any]] {
        let visibleIDs = home.map { Set($0.actionSets.map(\.uniqueIdentifier)) }
        return trigger.actionSets.map { actionSet in
            var dict: [String: Any] = [
                "id": actionSet.uniqueIdentifier.uuidString,
                "name": actionSet.name,
                "action_count": actionSet.actions.count,
                "last_execution_date": isoDateOrNull(actionSet.lastExecutionDate),
            ]
            if let visibleIDs, !visibleIDs.contains(actionSet.uniqueIdentifier) {
                dict["hidden"] = true
            }
            return dict
        }
    }

    /// Dispatch summary by trigger subclass. Routes HMEventTrigger to `automationSummary`,
    /// HMTimerTrigger to `timerTriggerSummary`, and returns a minimal placeholder for any
    /// other HMTrigger subclass so unknown triggers are still visible to callers.
    /// Pass `home` to flag trigger-owned hidden action sets in the scene references.
    static func triggerSummary(_ trigger: HMTrigger, homeName: String, home: HMHome? = nil) -> [String: Any] {
        if let event = trigger as? HMEventTrigger {
            return automationSummary(event, homeName: homeName, home: home)
        }
        if let timer = trigger as? HMTimerTrigger {
            return timerTriggerSummary(timer, homeName: homeName, home: home)
        }
        return [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trigger.name,
            "enabled": trigger.isEnabled,
            "home": homeName,
            "trigger_type": "unknown",
        ]
    }

    /// Summary of a time-based timer trigger (Apple Home native time automation,
    /// created via the iOS Home app).
    static func timerTriggerSummary(_ trigger: HMTimerTrigger, homeName: String, home: HMHome? = nil) -> [String: Any] {
        var dict: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trigger.name,
            "enabled": trigger.isEnabled,
            "home": homeName,
            "trigger_type": "timer",
            "scene_count": trigger.actionSets.count,
            "scenes": trigger.actionSets.map { $0.name },
            "action_sets": triggerActionSetSummaries(trigger, home: home),
        ]
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        let timeOfDay = formatter.string(from: trigger.fireDate)
        var summary = "at \(timeOfDay)"
        if let recurrence = trigger.recurrence {
            if let day = recurrence.day, day == 1 { summary += " daily" }
            else if let weekday = recurrence.weekday {
                let names = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
                if (1...7).contains(weekday) { summary += " on \(names[weekday])s" }
            }
        }
        dict["event_summary"] = summary
        dict["fire_time"] = timeOfDay
        dict["fire_date"] = ISO8601DateFormatter().string(from: trigger.fireDate)
        return dict
    }

    /// Detailed view of a timer trigger including full scene/action breakdown,
    /// matching the richness of `automationDetail` for HMEventTriggers.
    static func timerTriggerDetail(_ trigger: HMTimerTrigger, homeName: String, home: HMHome? = nil) -> [String: Any] {
        var detail = timerTriggerSummary(trigger, homeName: homeName, home: home)

        // Enrich the shared summary shape with each scene's resolved actions.
        let actionSets: [[String: Any]] = zip(trigger.actionSets, triggerActionSetSummaries(trigger, home: home)).map { actionSet, summary in
            let actions: [[String: String]] = actionSet.actions.compactMap { action in
                guard let writeAction = action as? HMCharacteristicWriteAction<NSCopying> else { return nil }
                let characteristic = writeAction.characteristic
                let accessory = characteristic.service?.accessory
                return addingServiceSelector(to: [
                    "accessory": accessory?.name ?? "Unknown",
                    "room": accessory?.room?.name ?? "Default Room",
                    "characteristic": CharacteristicMapper.name(for: characteristic.characteristicType),
                    "value": "\(writeAction.targetValue)",
                ], for: characteristic)
            }
            var dict = summary
            dict["actions"] = actions
            return dict
        }
        detail["action_sets"] = actionSets

        // Surface unparsed recurrence DateComponents for callers that want raw access.
        // (Partial decoding lives in `timerTriggerSummary`'s event_summary.)
        if let recurrence = trigger.recurrence {
            var raw: [String: Int] = [:]
            if let v = recurrence.day { raw["day"] = v }
            if let v = recurrence.weekday { raw["weekday"] = v }
            if let v = recurrence.weekOfMonth { raw["weekOfMonth"] = v }
            if let v = recurrence.weekOfYear { raw["weekOfYear"] = v }
            if let v = recurrence.month { raw["month"] = v }
            if let v = recurrence.year { raw["year"] = v }
            if let v = recurrence.hour { raw["hour"] = v }
            if let v = recurrence.minute { raw["minute"] = v }
            if let v = recurrence.second { raw["second"] = v }
            if !raw.isEmpty {
                detail["recurrence_raw"] = raw
            }
        }

        return detail
    }

    /// Summary of an automation (event trigger) for list views.
    /// Pass `home` to flag trigger-owned hidden action sets in `action_sets`.
    static func automationSummary(_ trigger: HMEventTrigger, homeName: String, home: HMHome? = nil) -> [String: Any] {
        var dict: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trigger.name,
            "enabled": trigger.isEnabled,
            "home": homeName,
            "scene_count": trigger.actionSets.count,
            "scenes": trigger.actionSets.map { $0.name },
            "action_sets": triggerActionSetSummaries(trigger, home: home),
        ]

        // Build a human-readable event summary from the first event.
        if let event = trigger.events.first as? HMCharacteristicEvent<NSCopying>,
           let accessory = event.characteristic.service?.accessory
        {
            let charType = event.characteristic.characteristicType
            let isButton = charType == HMCharacteristicTypeInputEvent

            if isButton {
                let pressValue = (event.triggerValue as? NSNumber)?.intValue
                let pressName = pressValue.map { pressTypeName($0) } ?? "any_press"
                dict["event_summary"] = "\(accessory.name) \(pressName)"
                dict["trigger_type"] = "button"

                var buttonInfo: [String: Any] = [
                    "accessory_id": accessory.uniqueIdentifier.uuidString,
                    "accessory_name": accessory.name,
                    "press_type": pressName,
                ]
                if let idx = serviceIndexForCharacteristic(event.characteristic) {
                    buttonInfo["service_index"] = idx
                }
                dict["button_info"] = buttonInfo
            } else {
                let charName = CharacteristicMapper.name(for: charType)
                let formattedValue = CharacteristicMapper.formatValue(event.triggerValue, for: charType)
                dict["event_summary"] = "\(accessory.name) \(charName) = \(formattedValue)"
                dict["trigger_type"] = "characteristic"

                dict["trigger_info"] = [
                    "accessory_id": accessory.uniqueIdentifier.uuidString,
                    "accessory_name": accessory.name,
                    "characteristic": charName,
                    "trigger_value": automationEventValue(event.triggerValue, charType: charType),
                ] as [String: Any]
            }
        }
        // Characteristic threshold-range event ("light level ≤ 15 lux"). This is a
        // distinct HMEvent subclass — NOT an HMCharacteristicEvent — so the cast above
        // fails for it and it must be handled separately (see #65).
        else if let thresholdEvent = trigger.events.first as? HMCharacteristicThresholdRangeEvent,
                let accessory = thresholdEvent.characteristic.service?.accessory
        {
            let charType = thresholdEvent.characteristic.characteristicType
            let charName = CharacteristicMapper.name(for: charType)
            let range = thresholdEvent.thresholdRange
            dict["event_summary"] = "\(accessory.name) \(charName) \(thresholdRangeSummary(range, charType: charType))"
            dict["trigger_type"] = "threshold"

            var thresholdInfo: [String: Any] = [
                "accessory_id": accessory.uniqueIdentifier.uuidString,
                "accessory_name": accessory.name,
                "characteristic": charName,
            ]
            if let minValue = range.minValue {
                thresholdInfo["min"] = automationEventValue(minValue, charType: charType)
            }
            if let maxValue = range.maxValue {
                thresholdInfo["max"] = automationEventValue(maxValue, charType: charType)
            }
            if let idx = serviceIndexForCharacteristic(thresholdEvent.characteristic) {
                thresholdInfo["service_index"] = idx
            }
            dict["trigger_info"] = thresholdInfo
        }
        // Calendar event (HH:MM time-of-day on an HMEventTrigger).
        else if let calEvent = trigger.events.first as? HMCalendarEvent {
            let dc = calEvent.fireDateComponents
            if let hour = dc.hour, let minute = dc.minute {
                dict["event_summary"] = String(format: "at %02d:%02d", hour, minute)
                dict["fire_time"] = String(format: "%02d:%02d", hour, minute)
            }
            dict["trigger_type"] = "calendar"
        }
        // Significant-time event (sunrise/sunset).
        else if let sigEvent = trigger.events.first as? HMSignificantTimeEvent {
            let label = sigEvent.significantEvent == .sunrise ? "sunrise" : "sunset"
            var summary = "at \(label)"
            if let off = sigEvent.offset {
                let totalMinutes = (off.hour ?? 0) * 60 + (off.minute ?? 0)
                if totalMinutes != 0 {
                    summary += totalMinutes > 0 ? "+\(totalMinutes)m" : "\(totalMinutes)m"
                }
            }
            dict["event_summary"] = summary
            dict["trigger_type"] = "significant_time"
        }
        // Presence event ("when the first person arrives home").
        else if let presenceEvent = trigger.events.first as? HMPresenceEvent {
            dict["event_summary"] = presenceSummary(presenceEvent)
            dict["trigger_type"] = "presence"
        }
        // No events at all. HomeKit drops an event whose accessory was removed from
        // the home, leaving a trigger that can never fire. Common after re-pairing a
        // button: the old per-press automations survive with their scenes attached.
        else if trigger.events.isEmpty {
            dict["event_summary"] = "no trigger event (the device it watched was likely removed); this automation never fires"
            dict["trigger_type"] = "orphaned"
        }
        // Unrecognized HMEvent subclass — keep schema's "unknown" contract
        // consistent with `triggerSummary`'s fallback for non-HMEventTrigger triggers.
        else {
            dict["trigger_type"] = "unknown"
            dict["event_classes"] = trigger.events.map { String(describing: type(of: $0)) }
        }

        // Surface auto-off duration (HMDurationEvent in endEvents).
        if let durationEvent = trigger.endEvents.compactMap({ $0 as? HMDurationEvent }).first {
            let seconds = Int(durationEvent.duration.rounded())
            dict["duration_seconds"] = seconds
            if let existing = dict["event_summary"] as? String {
                dict["event_summary"] = existing + " (off after \(formatDuration(seconds)))"
            }
        }

        // Brief condition count in the event summary so list views show the predicate is non-trivial.
        // Full structured conditions are surfaced by `automationDetail` and `extractConditions`.
        // We pass `home: nil` here because this summary path doesn't have access to it; weekday
        // recurrences and time predicates are still counted, characteristic accessory names just won't resolve.
        // (`automationDetail` uses the home-scoped variant for richer output.)
        let hasWeekdayRestriction = !(trigger.recurrences ?? []).compactMap(\.weekday).isEmpty
        let conditionCount = countConditions(trigger.predicate) + (hasWeekdayRestriction ? 1 : 0)
        if conditionCount > 0, let existing = dict["event_summary"] as? String {
            dict["event_summary"] = existing + " (+\(conditionCount) condition\(conditionCount == 1 ? "" : "s"))"
        }

        return dict
    }

    /// Format a duration in seconds as a compact string (e.g. "5m", "2h", "30s").
    private static func formatDuration(_ seconds: Int) -> String {
        if seconds % 3600 == 0 { return "\(seconds / 3600)h" }
        if seconds % 60 == 0 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }

    /// Keep structured temperature fields in HomeKit's native Celsius units so
    /// automation edits can reuse them without display conversion or rounding.
    static func automationEventValue(_ value: Any?, charType: String) -> Any {
        if CharacteristicMapper.isCelsiusTemperature(charType) {
            guard let number = value as? NSNumber else { return NSNull() }
            return number
        }
        return CharacteristicMapper.formatValue(value, for: charType)
    }

    /// Human-readable summary of a threshold range (HMCharacteristicThresholdRangeEvent).
    /// HomeKit encodes one-sided thresholds ("≤ 15 lux") with a single bound and bounded
    /// ranges with both. Values are formatted through CharacteristicMapper for the type;
    /// the wording comes from `AutomationThreshold.describeRange`, which the create path
    /// also uses, so a trigger and its read-back cannot be described differently.
    private static func thresholdRangeSummary(_ range: HMNumberRange, charType: String) -> String {
        AutomationThreshold.describeRange(
            min: range.minValue.map { CharacteristicMapper.formatValue($0, for: charType) },
            max: range.maxValue.map { CharacteristicMapper.formatValue($0, for: charType) }
        )
    }

    /// "when the first person arrives", "when I leave", etc.
    static func presenceSummary(_ event: HMPresenceEvent) -> String {
        let arriving: Bool
        let boundary: String  // "" for every entry/exit, else "first"/"last"
        switch event.presenceEventType {
        case .everyEntry: (arriving, boundary) = (true, "")
        case .everyExit: (arriving, boundary) = (false, "")
        case .firstEntry: (arriving, boundary) = (true, "first")
        case .lastExit: (arriving, boundary) = (false, "last")
        @unknown default: return "on presence change"
        }
        let verb = arriving ? "arrives" : "leaves"
        switch event.presenceUserType {
        case .currentUser:
            return arriving ? "when I arrive" : "when I leave"
        case .customUsers:
            return boundary.isEmpty
                ? "when a selected person \(verb)"
                : "when the \(boundary) selected person \(verb)"
        case .homeUsers:
            return boundary.isEmpty ? "when anyone \(verb)" : "when the \(boundary) person \(verb)"
        @unknown default:
            return boundary.isEmpty ? "when someone \(verb)" : "when the \(boundary) person \(verb)"
        }
    }

    /// Detailed view of an automation including all events and linked scenes.
    /// Pass `home` to resolve characteristic-condition predicates to accessory names.
    static func automationDetail(_ trigger: HMEventTrigger, homeName: String, home: HMHome? = nil) -> [String: Any] {
        var detail = automationSummary(trigger, homeName: homeName, home: home)

        let events: [[String: Any]] = trigger.events.compactMap { event in
            // Characteristic equality / button event.
            if let charEvent = event as? HMCharacteristicEvent<NSCopying> {
                let characteristic = charEvent.characteristic
                let charType = characteristic.characteristicType
                let accessory = characteristic.service?.accessory
                let isButton = charType == HMCharacteristicTypeInputEvent

                var eventDict: [String: Any] = [
                    "id": event.uniqueIdentifier.uuidString,
                    "type": "characteristic",
                    "characteristic": CharacteristicMapper.name(for: charType),
                    "trigger_type": isButton ? "button" : "characteristic",
                ]
                if let accessory {
                    eventDict["accessory"] = accessory.name
                    eventDict["accessory_id"] = accessory.uniqueIdentifier.uuidString
                }
                if let service = characteristic.service {
                    eventDict["service_id"] = service.uniqueIdentifier.uuidString
                    eventDict["service_type"] = CharacteristicMapper.serviceCategory(for: service.serviceType) ?? service.serviceType
                }
                if isButton {
                    let pressValue = (charEvent.triggerValue as? NSNumber)?.intValue
                    if let pressValue {
                        eventDict["trigger_value"] = pressValue
                        eventDict["press_type"] = pressTypeName(pressValue)
                    }
                } else {
                    eventDict["trigger_value"] = automationEventValue(charEvent.triggerValue, charType: charType)
                    if CharacteristicMapper.isCelsiusTemperature(charType) {
                        eventDict["trigger_value_display"] = CharacteristicMapper.formatValue(charEvent.triggerValue, for: charType)
                    }
                }
                if let idx = serviceIndexForCharacteristic(characteristic) {
                    eventDict["service_index"] = idx
                }
                return eventDict
            }

            // Characteristic threshold-range event ("light level ≤ 15 lux"). Distinct
            // HMEvent subclass from HMCharacteristicEvent — handled explicitly (see #65).
            if let thresholdEvent = event as? HMCharacteristicThresholdRangeEvent {
                let characteristic = thresholdEvent.characteristic
                let charType = characteristic.characteristicType
                let accessory = characteristic.service?.accessory
                let range = thresholdEvent.thresholdRange

                var eventDict: [String: Any] = [
                    "type": "threshold",
                    "id": thresholdEvent.uniqueIdentifier.uuidString,
                    "characteristic_id": characteristic.uniqueIdentifier.uuidString,
                    "characteristic": CharacteristicMapper.name(for: charType),
                    "trigger_type": "threshold",
                    "summary": thresholdRangeSummary(range, charType: charType),
                ]
                if let accessory {
                    eventDict["accessory"] = accessory.name
                    eventDict["accessory_id"] = accessory.uniqueIdentifier.uuidString
                }
                if let service = characteristic.service {
                    eventDict["service_type"] = CharacteristicMapper.serviceCategory(for: service.serviceType) ?? service.serviceType
                }
                if let minValue = range.minValue {
                    eventDict["min"] = automationEventValue(minValue, charType: charType)
                }
                if let maxValue = range.maxValue {
                    eventDict["max"] = automationEventValue(maxValue, charType: charType)
                }
                if let idx = serviceIndexForCharacteristic(characteristic) {
                    eventDict["service_index"] = idx
                }
                return eventDict
            }

            if let presenceEvent = event as? HMPresenceEvent {
                return [
                    "type": "presence",
                    "trigger_type": "presence",
                    "summary": presenceSummary(presenceEvent),
                ]
            }

            return nil
        }
        detail["events"] = events

        // `action_sets` is already populated by `automationSummary` via
        // `triggerActionSetSummaries`, keeping list and get identical (issue #76).

        // Decode the trigger predicate into structured conditions. Skipped when there's no
        // predicate at all, or when nothing decodes (rather than emitting an empty array
        // — keeps existing JSON consumers from seeing a new-but-always-empty key).
        var conditions = extractConditions(trigger.predicate, in: home)
        let weekdays = Array(Set((trigger.recurrences ?? []).compactMap(\.weekday).filter { (1...7).contains($0) })).sorted()
        if !weekdays.isEmpty {
            let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            conditions.insert([
                "type": "weekdays",
                "weekdays": weekdays,
                "summary": weekdays.map { names[$0 - 1] }.joined(separator: ", "),
            ], at: 0)
        }
        if !conditions.isEmpty {
            detail["conditions"] = conditions
        }

        return detail
    }

    // MARK: - Predicate decoding

    /// Decode an automation trigger's NSPredicate into a structured array of conditions.
    /// Returns dicts with a `type` discriminator: `characteristic`, `weekdays`, `time`
    /// (sun-relative or clock time-of-day), or `unknown` (a real conjunct we couldn't decode,
    /// surfaced as a placeholder rather than dropped). Each kind has its own field shape (see
    /// inline comments). Pass `home` to resolve characteristic UUIDs to accessory names;
    /// without it characteristic conditions fall back to a `characteristic_id` lookup hint.
    static func extractConditions(_ predicate: NSPredicate?, in home: HMHome?) -> [[String: Any]] {
        guard let predicate else { return [] }

        // UUID → (accessory, characteristic) lookup so we can name characteristic conditions.
        var charMap: [String: (accessory: HMAccessory, characteristic: HMCharacteristic)] = [:]
        if let home {
            for accessory in home.accessories {
                for service in accessory.services {
                    for char in service.characteristics {
                        charMap[char.uniqueIdentifier.uuidString.uppercased()] = (accessory, char)
                    }
                }
            }
        }

        var subpredicates: [NSPredicate] = []
        flattenTopAnd(predicate, into: &subpredicates)

        return subpredicates.compactMap { sub -> [String: Any]? in
            if let compound = sub as? NSCompoundPredicate, compound.compoundPredicateType == .or {
                let leaves = compound.subpredicates as? [NSPredicate] ?? []
                if let window = overnightWindow(sub) {
                    return [
                        "type": "time_window", "time_after": window.after.clock, "time_before": window.before.clock,
                        "after_inclusive": window.after.inclusive, "before_inclusive": window.before.inclusive,
                        "crosses_midnight": true, "operator": "or",
                        "summary": "overnight \(window.after.clock)–\(window.before.clock)",
                    ]
                }
                // Do not interpret a mixed OR as weekdays, or split its alternatives.
                let weekdays = leaves.compactMap(weekdayComparison)
                guard !weekdays.isEmpty, weekdays.count == leaves.count else { return unknownCondition(sub) }
                let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
                let sorted = weekdays.sorted()
                return ["type": "weekdays", "weekdays": sorted,
                        "summary": sorted.map { names[$0 - 1] }.joined(separator: ",")]
            }

            if let wd = weekdayComparison(sub) {
                let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
                return ["type": "weekdays", "weekdays": [wd], "summary": names[wd - 1]]
            }

            // Sun-relative time predicate (--time-after / --time-before): NSComparisonPredicate
            // referencing the `sunrise`/`sunset` HMSignificantEvent string. We can't reliably
            // recover the offset from the public predicate API, so offset_minutes is omitted
            // when not 0/representable; the field is always present for shape stability.
            if let cmp = sub as? NSComparisonPredicate {
                for expr in [cmp.leftExpression, cmp.rightExpression] {
                    if let eventStr = expr.safeConstantValue as? String,
                       (eventStr == HMSignificantEvent.sunrise.rawValue || eventStr == HMSignificantEvent.sunset.rawValue)
                    {
                        let eventName = eventStr == HMSignificantEvent.sunrise.rawValue ? "sunrise" : "sunset"
                        let isBefore = cmp.predicateOperatorType == .lessThan || cmp.predicateOperatorType == .lessThanOrEqualTo
                        let relation = isBefore ? "before" : "after"
                        return [
                            "type": "time",
                            "relation": relation,
                            "event": eventName,
                            "summary": "\(relation) \(eventName)",
                        ]
                    }
                }
            }

            // Sun-relative time predicate in key-path form. The non-deprecated factories
            // (`predicateForEvaluatingTriggerOccurring(after/beforeSignificantEvent:)`, which
            // `TimeCondition.predicate()` uses) build `sunset <= now()` /
            // `sunrise + offset > now()`: the event is a key-path expression, not a string
            // constant, so the block above doesn't see it. Which side holds the event
            // decides the relation: `sunset <= now()` is "after sunset".
            if let cmp = sub as? NSComparisonPredicate {
                let sides = [(cmp.leftExpression, true), (cmp.rightExpression, false)]
                for (expr, isLeft) in sides {
                    guard let eventName = Self.sunEventKeyPath(expr) else { continue }
                    let lessThan = cmp.predicateOperatorType == .lessThan || cmp.predicateOperatorType == .lessThanOrEqualTo
                    let greaterThan = cmp.predicateOperatorType == .greaterThan || cmp.predicateOperatorType == .greaterThanOrEqualTo
                    guard lessThan || greaterThan else { return unknownCondition(sub) }
                    // event <= now  → after;  now <= event → before (and mirrored for >).
                    let relation = (lessThan == isLeft) ? "after" : "before"
                    return [
                        "type": "time",
                        "relation": relation,
                        "event": eventName,
                        "summary": "\(relation) \(eventName)",
                    ]
                }
            }

            // Time-of-day predicate ("Time is between 16:00 and 00:00", or before/after a
            // clock time). Home-app conditions compare the current time against a
            // DateComponents holding hour/minute; the opposite side is an NSFunctionExpression
            // (the "now" extraction) — the node that crashed unguarded `constantValue`
            // traversal before #62's `safeConstantValue` guard. A "between" range is stored as
            // an AND of an after-bound and a before-bound, which `flattenTopAnd` splits into two
            // conjuncts that each decode here as a separate `time` condition. We read whichever
            // side is the DateComponents constant and infer the relation from the operator,
            // accounting for which side holds the constant.
            if let cmp = sub as? NSComparisonPredicate {
                let constOnRight = cmp.rightExpression.safeConstantValue is DateComponents
                if let dc = (cmp.rightExpression.safeConstantValue ?? cmp.leftExpression.safeConstantValue) as? DateComponents,
                   dc.weekday == nil, let hour = dc.hour
                {
                    let clock = String(format: "%02d:%02d", hour, dc.minute ?? 0)
                    // `now <op> dc` (constant on the right) vs `dc <op> now` (constant on the
                    // left) invert the meaning of an ordered comparison. Operators outside the
                    // known set fall through to `unknownCondition` rather than guessing.
                    let relation: String
                    switch cmp.predicateOperatorType {
                    case .equalTo:
                        relation = "at"
                    case .lessThan, .lessThanOrEqualTo:
                        relation = constOnRight ? "before" : "after"
                    case .greaterThan, .greaterThanOrEqualTo:
                        relation = constOnRight ? "after" : "before"
                    default:
                        return unknownCondition(sub)
                    }
                    return [
                        "type": "time",
                        "relation": relation,
                        "time": clock,
                        "summary": relation == "at" ? "at \(clock)" : "\(relation) \(clock)",
                    ]
                }
            }

            // Characteristic predicate: HomeKit wraps each as a 2-sub AND
            // (characteristic == <HMCharacteristic> AND characteristicValue <op> X).
            guard let compound = sub as? NSCompoundPredicate, compound.compoundPredicateType == .and else { return unknownCondition(sub) }
            let inner = compound.subpredicates as? [NSPredicate] ?? []
            var foundChar: HMCharacteristic?
            var foundComparison: (value: String, op: String)?
            for innerSub in inner {
                guard let cmp = innerSub as? NSComparisonPredicate else { continue }
                if let hmChar = (cmp.rightExpression.safeConstantValue ?? cmp.leftExpression.safeConstantValue) as? HMCharacteristic,
                   cmp.predicateOperatorType == .equalTo
                {
                    foundChar = hmChar
                } else {
                    foundComparison = characteristicValueComparison(cmp)
                }
            }
            guard inner.count == 2, let char = foundChar, let comparison = foundComparison else { return unknownCondition(sub) }
            let uuid = char.uniqueIdentifier.uuidString.uppercased()
            if let entry = charMap[uuid] {
                var condition: [String: Any] = [
                    "type": "characteristic",
                    "accessory": entry.accessory.name,
                    "accessory_id": entry.accessory.uniqueIdentifier.uuidString,
                    "property": CharacteristicMapper.name(for: entry.characteristic.characteristicType),
                    "operator": comparison.op,
                    "value": comparison.value,
                ]
                for (key, selectorValue) in serviceSelectorFields(for: entry.characteristic) {
                    condition[key] = selectorValue
                }
                return condition
            }
            // Fallback when home lookup is unavailable — surface the raw UUID so callers can resolve.
            return [
                "type": "characteristic",
                "characteristic_id": uuid,
                "operator": comparison.op,
                "value": comparison.value,
            ]
        }
    }

    /// Normalize the value comparison with the characteristic value on the left.
    /// Refuse unfamiliar expressions/modifiers instead of reporting false equality.
    static func characteristicValueComparison(_ comparison: NSComparisonPredicate) -> (value: String, op: String)? {
        guard comparison.comparisonPredicateModifier == .direct, comparison.options.isEmpty else { return nil }
        let constantOnRight = comparison.rightExpression.expressionType == .constantValue
            && comparison.leftExpression.expressionType == .keyPath
        let constantOnLeft = comparison.leftExpression.expressionType == .constantValue
            && comparison.rightExpression.expressionType == .keyPath
        guard constantOnRight || constantOnLeft,
              (constantOnRight ? comparison.leftExpression : comparison.rightExpression).keyPath == "characteristicValue",
              let value = (constantOnRight ? comparison.rightExpression : comparison.leftExpression).safeConstantValue
        else { return nil }
        let op: String
        switch comparison.predicateOperatorType {
        case .equalTo: op = "=="
        case .notEqualTo: op = "!="
        case .lessThan: op = constantOnRight ? "<" : ">"
        case .lessThanOrEqualTo: op = constantOnRight ? "<=" : ">="
        case .greaterThan: op = constantOnRight ? ">" : "<"
        case .greaterThanOrEqualTo: op = constantOnRight ? ">=" : "<="
        default: return nil
        }
        return ("\(value)", op)
    }

    private static func weekdayComparison(_ predicate: NSPredicate) -> Int? {
        guard let cmp = predicate as? NSComparisonPredicate, cmp.comparisonPredicateModifier == .direct,
              cmp.options.isEmpty, cmp.predicateOperatorType == .equalTo,
              let dc = (cmp.rightExpression.safeConstantValue ?? cmp.leftExpression.safeConstantValue) as? DateComponents,
              let weekday = dc.weekday, (1...7).contains(weekday) else { return nil }
        return weekday
    }

    struct OvernightBound: Hashable {
        let minute: Int
        let inclusive: Bool
        var clock: String { String(format: "%02d:%02d", minute / 60, minute % 60) }
    }

    struct OvernightWindow: Hashable {
        let after: OvernightBound
        let before: OvernightBound

        func contains(minute: Int) -> Bool {
            minute > after.minute || minute < before.minute
                || (after.inclusive && minute == after.minute)
                || (before.inclusive && minute == before.minute)
        }
    }

    private static func clockBound(_ predicate: NSPredicate) -> (after: Bool, value: OvernightBound, dynamic: NSExpression, context: [String?])? {
        guard let cmp = predicate as? NSComparisonPredicate, cmp.comparisonPredicateModifier == .direct,
              cmp.options.isEmpty else { return nil }
        let left = cmp.leftExpression.safeConstantValue as? DateComponents
        let right = cmp.rightExpression.safeConstantValue as? DateComponents
        guard (left == nil) != (right == nil), let dc = left ?? right, let hour = dc.hour,
              (0...23).contains(hour), (0...59).contains(dc.minute ?? 0),
              dc.weekday == nil, (dc.second ?? 0) == 0, (dc.nanosecond ?? 0) == 0, dc.day == nil,
              dc.weekdayOrdinal == nil, dc.weekOfMonth == nil, dc.weekOfYear == nil,
              dc.yearForWeekOfYear == nil, dc.quarter == nil, dc.month == nil, dc.year == nil, dc.era == nil
        else { return nil }
        let dynamic = right != nil ? cmp.leftExpression : cmp.rightExpression
        let after: Bool, inclusive: Bool
        switch cmp.predicateOperatorType {
        case .lessThan: after = left != nil; inclusive = false
        case .lessThanOrEqualTo: after = left != nil; inclusive = true
        case .greaterThan: after = right != nil; inclusive = false
        case .greaterThanOrEqualTo: after = right != nil; inclusive = true
        default: return nil
        }
        // Compare a clock-function operand to the actual Apple factory
        // output rather than accepting arbitrary comparisons shaped like time.
        let anchor = TimeCondition(relation: after ? .after : .before,
                                   spec: .calendar(hour: hour, minute: dc.minute ?? 0))
        let built = anchor.predicate() as? NSComparisonPredicate
        let canonical = built.map { comparison in
            comparison.leftExpression.safeConstantValue is DateComponents
                ? comparison.rightExpression : comparison.leftExpression
        }
        let knownClockKey = dynamic.expressionType == .keyPath && ["currentDate", "currentTime"].contains(dynamic.keyPath)
        guard knownClockKey || canonical.map({ dynamic.isEqual($0) || dynamic.description == $0.description }) == true else { return nil }
        return (after, OvernightBound(minute: hour * 60 + (dc.minute ?? 0), inclusive: inclusive), dynamic, [dc.timeZone?.identifier, dc.calendar.map { String(describing: $0) }])
    }

    private enum ConjunctSignature: Hashable {
        case clock(after: Bool, bound: OvernightBound, operand: String, context: [String?])
        case overnight(OvernightWindow, operand: String, context: [String?])
        case weekdays([String])
        case exact(String)
    }

    /// AND order and overnight OR order may be rewritten by HomeKit. Compare
    /// multisets so a same-size substitution or changed duplicate is not verified.
    /// Fall back to the full format where normalization would lose information:
    /// for example solar offsets, value types, characteristic identity or opaque OR.
    static func conjunctsMatch(_ expected: [NSPredicate], _ actual: [NSPredicate]) -> Bool {
        func signature(_ predicate: NSPredicate) -> ConjunctSignature {
            if let bound = clockBound(predicate) {
                return .clock(after: bound.after, bound: bound.value, operand: bound.dynamic.description, context: bound.context)
            }
            if let compound = predicate as? NSCompoundPredicate, compound.compoundPredicateType == .or,
               let leaves = compound.subpredicates as? [NSPredicate], !leaves.isEmpty {
                if let window = overnightWindow(predicate), let bound = clockBound(leaves[0]) {
                    return .overnight(window, operand: bound.dynamic.description, context: bound.context)
                }
                if leaves.allSatisfy({ weekdayComparison($0) != nil }) {
                    return .weekdays(leaves.map(\.predicateFormat).sorted())
                }
            }
            return .exact(predicate.predicateFormat)
        }
        func counts(_ predicates: [NSPredicate]) -> [ConjunctSignature: Int] {
            predicates.reduce(into: [:]) { counts, predicate in counts[signature(predicate), default: 0] += 1 }
        }
        return counts(expected) == counts(actual)
    }

    /// Recognize only the two clock comparisons, with one common dynamic time expression.
    /// Other OR clauses remain opaque to avoid replacing unrelated predicate branches.
    static func overnightWindow(_ predicate: NSPredicate) -> OvernightWindow? {
        guard let compound = predicate as? NSCompoundPredicate, compound.compoundPredicateType == .or,
              let leaves = compound.subpredicates as? [NSPredicate], leaves.count == 2 else { return nil }
        guard let first = clockBound(leaves[0]), let second = clockBound(leaves[1]), first.after != second.after, first.context == second.context,
              (first.dynamic.isEqual(second.dynamic) || first.dynamic.description == second.dynamic.description) else { return nil }
        let after = first.after ? first.value : second.value
        let before = first.after ? second.value : first.value
        guard after.minute > before.minute else { return nil }
        return OvernightWindow(after: after, before: before)
    }

    /// Top-level conjuncts of a trigger predicate, flattened exactly as the decoder
    /// sees them (characteristic leaves stay intact). `HomeKitManager.editAutomation`
    /// uses this to keep the conjunct kinds an edit doesn't replace.
    static func topLevelConjuncts(_ predicate: NSPredicate?) -> [NSPredicate] {
        guard let predicate else { return [] }
        var out: [NSPredicate] = []
        flattenTopAnd(predicate, into: &out)
        return out
    }

    static func retainedConjuncts(
        _ conjuncts: [NSPredicate], replacingCharacteristic: Bool, replacingTime: Bool, replacingWeekdays: Bool
    ) -> [NSPredicate] {
        conjuncts.filter { conjunct in
            switch conjunctKind(conjunct) {
            case "characteristic": return !replacingCharacteristic
            case "time", "time_window": return !replacingTime
            case "weekdays": return !replacingWeekdays
            default: return true
            }
        }
    }

    /// Kind of one top-level conjunct as `extractConditions` classifies it:
    /// `characteristic`, `time`, `time_window`, `weekdays` or `unknown`.
    static func conjunctKind(_ conjunct: NSPredicate) -> String {
        (extractConditions(conjunct, in: nil).first?["type"] as? String) ?? "unknown"
    }

    /// `sunrise` / `sunset` when the expression is the sun-event key path, either bare
    /// or inside the `+` offset function HomeKit builds for `sunset-30`.
    private static func sunEventKeyPath(_ expr: NSExpression) -> String? {
        switch expr.expressionType {
        case .keyPath:
            let path = expr.keyPath
            return path == HMSignificantEvent.sunrise.rawValue ? "sunrise"
                : path == HMSignificantEvent.sunset.rawValue ? "sunset" : nil
        case .function:
            return (expr.arguments ?? []).lazy.compactMap { sunEventKeyPath($0) }.first
        default:
            return nil
        }
    }

    /// Lightweight count of decoded conditions, used by `automationSummary` to annotate
    /// `event_summary` without paying the home-scoped lookup cost.
    private static func countConditions(_ predicate: NSPredicate?) -> Int {
        extractConditions(predicate, in: nil).count
    }

    /// Placeholder for a top-level predicate conjunct we recognize as a real condition node
    /// but can't decode into a typed shape. Surfacing it (instead of silently dropping it via
    /// `nil`) keeps `automations get` honest about unsupported conditions (#65). Uses
    /// `predicateFormat` for a debugging hint — safe on `NSFunctionExpression`, unlike
    /// `constantValue`, since the format string is built from each expression's `description`.
    private static func unknownCondition(_ predicate: NSPredicate) -> [String: Any] {
        var dict: [String: Any] = ["type": "unknown", "summary": "unsupported condition"]
        let format = predicate.predicateFormat
        if !format.isEmpty {
            dict["predicate_format"] = format.count > 200 ? String(format.prefix(200)) + "…" : format
        }
        return dict
    }

    /// Flatten nested top-level AND compounds into a flat subpredicate list.
    /// Successive `updatePredicate` mutations from `add-condition` (which appends
    /// new condition leaves to a trigger's existing predicate) can produce AND-of-
    /// ANDs whose top-level is flat but whose children are themselves the standard
    /// HMEventTrigger characteristic-leaf compounds. This function flattens
    /// unconditionally with `isCharacteristicLeaf` as the leaf signal, so callers
    /// see a flat conjunct list regardless of write-time nesting.
    ///
    /// The characteristic predicate `(characteristic == X AND value == Y)` is a leaf — both
    /// subs are NSComparisonPredicate referencing an HMCharacteristic — so we keep it intact
    /// for the decoder below. Any other AND (mixed comparisons + compounds, e.g. a single
    /// weekday plus a characteristic conjunct, or auto-filled weekdays plus a sun-relative
    /// time predicate) must be flattened so each conjunct can be decoded individually.
    private static func flattenTopAnd(_ p: NSPredicate, into out: inout [NSPredicate]) {
        guard let cmp = p as? NSCompoundPredicate, cmp.compoundPredicateType == .and else {
            out.append(p)
            return
        }
        let subs = cmp.subpredicates as? [NSPredicate] ?? []
        if isCharacteristicLeaf(subs) {
            out.append(p)
            return
        }
        for sub in subs { flattenTopAnd(sub, into: &out) }
    }

    /// Determines whether an NSPredicate is the "characteristic leaf" shape HomeKit
    /// uses to represent a single condition: a 2-element AND of comparisons, with an
    /// HMCharacteristic constant on either side of one comparison. Used by
    /// `extractConditions` via `flattenTopAnd` on the read side, and by
    /// `HomeKitManager.addAutomationCondition` on the write side to decide whether
    /// to wrap or flatten an existing predicate. Introduced for the decoder fix in
    /// 34fd00f; reused for the writer in this PR to keep the leaf-recognition
    /// vocabulary in lockstep.
    static func isCharacteristicLeaf(_ subs: [NSPredicate]) -> Bool {
        guard subs.count == 2 else { return false }
        let comparisons = subs.compactMap { $0 as? NSComparisonPredicate }
        guard comparisons.count == 2 else { return false }
        return comparisons.contains { cmp in
            cmp.rightExpression.safeConstantValue is HMCharacteristic
                || cmp.leftExpression.safeConstantValue is HMCharacteristic
        }
    }

    /// Maps press type integer to human-readable name.
    static func pressTypeName(_ value: Int) -> String {
        switch value {
        case 0: "single_press"
        case 1: "double_press"
        case 2: "long_press"
        default: "press_\(value)"
        }
    }

    /// Reads the ServiceLabelIndex value from the same service as the given characteristic.
    private static func serviceIndexForCharacteristic(_ characteristic: HMCharacteristic) -> Int? {
        guard let service = characteristic.service else { return nil }
        return serviceLabelIndex(of: service)
    }

    /// The ServiceLabelIndex value of a service — which physical channel/button it is.
    static func serviceLabelIndex(of service: HMService) -> Int? {
        guard let indexChar = service.characteristics.first(where: { $0.characteristicType == CharacteristicMapper.serviceLabelIndexType }),
              let value = indexChar.value as? NSNumber
        else { return nil }
        return value.intValue
    }

    // MARK: - Display As

    /// Whether the Home app's "Display As" setting applies to this service.
    /// HomeKit only accepts an associated service type on switch and outlet services.
    static func supportsDisplayAs(_ service: HMService) -> Bool {
        ownDisplayAs(serviceType: service.serviceType) != nil
    }

    /// A service type's own Display As value ("switch" or "outlet"), shown when no
    /// associated service type is set. Nil for types Display As doesn't apply to.
    static func ownDisplayAs(serviceType: String) -> String? {
        switch serviceType {
        case HMServiceTypeSwitch: "switch"
        case HMServiceTypeOutlet: "outlet"
        default: nil
        }
    }

    /// The effective Display As of a switch or outlet service, as the Home app shows
    /// it: "light" or "fan" when an associated service type is set, else the
    /// service's own type. Nil for services Display As doesn't apply to.
    static func displayAs(of service: HMService) -> String? {
        displayAs(serviceType: service.serviceType, associatedServiceType: service.associatedServiceType)
    }

    static func displayAs(serviceType: String, associatedServiceType: String?) -> String? {
        guard let own = ownDisplayAs(serviceType: serviceType) else { return nil }
        guard let associatedServiceType else { return own }
        return displayAsName(forAssociatedType: associatedServiceType)
    }

    /// Display As name for an associated service type. Types other than lightbulb
    /// and fan (set by another app) fall back to their category name or raw UUID.
    static func displayAsName(forAssociatedType type: String) -> String {
        if type == HMServiceTypeLightbulb { return "light" }
        if type == HMServiceTypeFan { return "fan" }
        return CharacteristicMapper.serviceCategory(for: type) ?? type
    }

    /// Resolves a requested Display As value for a service of `serviceType` to the
    /// associated service type to write. `.some(nil)` clears the association (the
    /// service shows as its own type again); `nil` means the value isn't valid here.
    ///
    /// The Home app offers a switch Switch/Light/Fan and an outlet Outlet/Light/Fan,
    /// so "outlet" is rejected on a switch service and vice versa.
    static func associatedServiceType(forDisplayAs value: String, serviceType: String) -> String?? {
        guard let own = ownDisplayAs(serviceType: serviceType) else { return nil }
        switch value.lowercased() {
        case "light": return .some(HMServiceTypeLightbulb)
        case "fan": return .some(HMServiceTypeFan)
        case own, "default": return .some(nil)
        default: return nil
        }
    }

    // MARK: - Service Groups

    /// Kinds the Home app offers "Group with Other Accessories" for: on/off and
    /// position tiles. Buttons, sensors, locks, cameras, climate and media are left
    /// out, since the Home app never builds a group of them and its rendering of one
    /// is unspecified.
    static let groupableKinds: Swift.Set<String> = ["lightbulb", "switch", "outlet", "fan", "window_covering"]

    /// The kind a service counts as when grouping, as the Home app judges it: its
    /// category, except that a switch or outlet displayed as a light or fan counts
    /// as that. Nil for services that can't be group members: supplementary ones
    /// (battery, accessory info, labels, a blind's slats) and kinds outside
    /// `groupableKinds`.
    static func groupKind(serviceType: String, associatedServiceType: String?) -> String? {
        // Slats tilt a blind whose WindowCovering service is the member; counting
        // them would make every slatted blind ambiguous.
        guard serviceType != HMServiceTypeSlats else { return nil }
        var kind = CharacteristicMapper.serviceCategory(for: serviceType)
        // Display As only ever sets light or fan; an association to anything else
        // (another app's doing) leaves the switch or outlet grouping as itself.
        if ownDisplayAs(serviceType: serviceType) != nil,
           let associatedServiceType,
           let associated = CharacteristicMapper.serviceCategory(for: associatedServiceType),
           groupableKinds.contains(associated) {
            kind = associated
        }
        return kind.flatMap { groupableKinds.contains($0) ? $0 : nil }
    }

    static func groupKind(of service: HMService) -> String? {
        groupKind(serviceType: service.serviceType, associatedServiceType: service.associatedServiceType)
    }

    /// The distinct kinds in `kinds`, sorted, when there's more than one; nil when
    /// they're all the same kind. The Home app only groups accessories of one kind.
    static func mixedKinds(_ kinds: [String]) -> [String]? {
        let distinct = Swift.Set(kinds)
        return distinct.count > 1 ? distinct.sorted() : nil
    }

    // MARK: - Home App Display Name

    /// Service types where the Home app prefers the service name over the accessory name.
    private static let serviceNamePreferredTypes: Set<String> = [
        HMServiceTypeGarageDoorOpener,
        HMServiceTypeDoor,
        HMServiceTypeWindowCovering,
        HMServiceTypeWindow,
    ]

    /// Computes the display name that Apple's Home app would show for an accessory.
    /// Applies two transformations:
    /// 1. Prefers the service name for garage doors, window coverings, etc.
    /// 2. Strips the room name prefix (e.g. "Garage Aqara Hub" in "Garage" → "Aqara Hub")
    static func computeHomeAppDisplayName(for accessory: HMAccessory, roomName: String?) -> String {
        var name = accessory.name

        // Prefer service name for garage doors, window coverings, etc.
        for service in accessory.services {
            if serviceNamePreferredTypes.contains(service.serviceType) && !service.name.isEmpty {
                name = service.name
                break
            }
        }

        // Strip room prefix ("Garage Aqara Hub" in "Garage" room → "Aqara Hub")
        if let roomName, !roomName.isEmpty {
            let prefix = roomName + " "
            if name.hasPrefix(prefix) && name.count > prefix.count {
                name = String(name.dropFirst(prefix.count))
            }
        }

        return name
    }

    // MARK: - Helpers

    static func isInterestingState(_ name: String) -> Bool {
        let interesting: Set<String> = [
            "power", "brightness", "current_temperature", "target_temperature",
            "current_heating_cooling", "target_heating_cooling",
            "current_heater_cooler_state", "target_heater_cooler_state",
            "heating_threshold", "cooling_threshold",
            "lock_current_state", "lock_target_state",
            "security_system_current_state", "security_system_target_state",
            "current_door_state", "target_door_state",
            "motion_detected", "contact_state", "battery_level",
            "active", "current_humidity", "color_temperature",
            "current_position", "target_position",
            "input_event", "occupancy_detected",
        ]
        return interesting.contains(name)
    }

    private static func actionSetType(_ actionSet: HMActionSet) -> String {
        switch actionSet.actionSetType {
        case HMActionSetTypeWakeUp: return "wake_up"
        case HMActionSetTypeSleep: return "sleep"
        case HMActionSetTypeHomeDeparture: return "leave"
        case HMActionSetTypeHomeArrival: return "arrive"
        default: return "user_defined"
        }
    }
}
