import Foundation

@main @MainActor struct Runner {
    static var failures = 0
    static func directSweep() async {
        for succeeds in [true, false] {
            let accessory = HMAccessory("Fixture", serial: "fixture-serial", [
                ("fixture.probe.first", succeeds ? "on" : nil),
                ("fixture.probe.second", succeeds ? "on" : nil),
            ])
            accessory.isReachable = false
            let manager = HomeKitManager()
            let serial = accessory.value("serial_number")
            let probe = accessory.value("fixture.probe.first")
            let second = accessory.value("fixture.probe.second")
            var readOrder: [String] = []
            serial.onRead = { readOrder.append("serial") }
            probe.onRead = { readOrder.append("state") }
            let report = await manager.readSupportedValues(for: accessory)
            expect(readOrder, ["state", "serial"], "State probe precedes metadata in service order")
            expect(probe.reads, 1, "Direct sweep starts one state recovery probe")
            expect(second.reads, succeeds ? 1 : 0, "Direct sweep continues only after successful recovery")
            expect(report.attestation(for: serial.uniqueIdentifier)?.succeeded, true, "Serial read succeeds either way")
            expect(report.attestation(for: probe.uniqueIdentifier)?.succeeded, succeeds, "State probe attestation")
            expect(manager.reportedReachability(of: accessory), succeeds, "Only a successful state probe recovers reachability")
            expect(manager.menuPushes, succeeds ? 1 : 0, "Recovery schedules one menu refresh")
        }

        let metadataOnly = HMAccessory("Metadata fixture", serial: "fixture-serial", [])
        metadataOnly.isReachable = false
        let manager = HomeKitManager()
        let report = await manager.readSupportedValues(for: metadataOnly)
        expect(report.attestation(for: metadataOnly.value("serial_number").uniqueIdentifier)?.succeeded, true,
               "Metadata-only accessory can still return its serial")
        expect(manager.reportedReachability(of: metadataOnly), false, "Metadata-only read is not recovery")
    }

    static func expect<T: Equatable>(_ actual: T, _ expected: T, _ text: String) {
        print("\(actual == expected ? "ok  " : "FAIL") \(text)\(actual == expected ? "" : ": \(actual), expected \(expected)")")
        if actual != expected { failures += 1 }
    }

    /// Long enough for the reads, the updates and a webhook. The conditions below never need all of it.
    static func wait(_ condition: () -> Bool) async {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }
    static func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

    static var events: [[String: Any]] {
        HomeEventLogger.shared.readEvents(since: nil, limit: 100, type: .characteristicChange)
    }

    /// HomeKit reports only accessories that HomeClaw subscribed to, and values that it read.
    static func connect(_ manager: HomeKitManager, _ accessory: HMAccessory) {
        for service in accessory.services {
            for characteristic in service.characteristics {
                characteristic.notify = { manager.accessory(accessory, service: service, didUpdateValueFor: characteristic) }
            }
        }
    }
    static func change(_ accessory: HMAccessory, _ name: String, to value: String) {
        let characteristic = accessory.value(name)
        characteristic.deviceValue = value
        guard characteristic.isNotificationEnabled else { return }
        characteristic.value = value
        characteristic.notify()
    }

    /// Mode `all` exposes everything, so only the triggers recover. Their accessories must be subscribed to as well.
    static func modeAll(_ before: HomeKitManager) async {
        let config = HomeClawConfig.shared
        config.filterMode = "all"
        // It has no serial number, so its trigger recovers while it is still offline.
        func plug() -> HMAccessory { HMAccessory("Plug", serial: nil, [("active", "off")]) }
        let oldPlug = plug()
        before.homes[0].accessories.append(oldPlug)
        var trigger = HomeClawConfig.WebhookTrigger.create(label: "Plug")
        trigger.accessoryID = oldPlug.id
        config.addWebhookTrigger(trigger)
        before.refreshSavedReferences()
        await settle()
        let events = Self.events.count, webhooks = WebhookReceiver.count

        let manager = HomeKitManager()
        let sensor = HMAccessory("Sensor", serial: "S1", [("motion", "false")])
        // Its first information service never answers.
        let door = HMAccessory("Door", serial: nil, second: "S2", [("contact", "closed")])
        let lamp = HMAccessory("Lamp", serial: "S3", [("power", "false")])
        let newPlug = plug()
        let all = [sensor, door, lamp, newPlug]
        [door, newPlug].forEach { $0.isReachable = false }
        manager.homes = [HMHome(all)]
        all.forEach { connect(manager, $0) }
        func targets() -> Set<String> { Set(config.webhookTriggers.compactMap(\.accessoryID)) }
        await manager.warmCache()
        await wait { targets().isSuperset(of: [sensor.id, lamp.id, newPlug.id]) }
        await settle()
        expect(targets().isSuperset(of: [sensor.id, lamp.id, newPlug.id]), true, "all: Triggers recover")
        expect([sensor.value("motion").reads, lamp.value("power").reads], [1, 1], "all: Each accessory is read once")
        expect(newPlug.value("active").isNotificationEnabled, false, "all: The offline one is not subscribed yet")

        for accessory in [door, newPlug] {
            accessory.isReachable = true
            manager.accessoryDidUpdateReachability(accessory)
        }
        await wait { door.value("contact").isNotificationEnabled && newPlug.value("active").isNotificationEnabled }
        await settle()
        expect(targets(), Set(all.map(\.id)), "all: The last trigger recovers, with its second serial number")
        expect(door.value("contact").isNotificationEnabled, true, "all: HomeClaw subscribes when the trigger recovers")
        expect(newPlug.value("active").isNotificationEnabled, true, "all: HomeClaw subscribes when it becomes reachable")
        expect([door.value("contact").reads, newPlug.value("active").reads], [1, 1], "all: Both are read once")
        expect(Self.events.count, events, "all: The first read is not an event")
        expect(WebhookReceiver.count, webhooks, "all: The first read fires no trigger")
        change(door, "contact", to: "open")
        change(newPlug, "active", to: "on")
        await wait { WebhookReceiver.count == webhooks + 2 }
        await settle()
        expect(Self.events.count, events + 2, "all: Each change is one event")
        expect(WebhookReceiver.count, webhooks + 2, "all: Both triggers fire")

        // Its trigger recovers at the start of a full read, which must not read it a second time.
        let last = HomeKitManager()
        let lastPlug = plug()
        last.homes = [HMHome([lastPlug])]
        connect(last, lastPlug)
        await last.warmCache()
        await wait { lastPlug.value("active").isNotificationEnabled && last.recoveredIsEmpty }
        await settle()
        expect(targets().contains(lastPlug.id), true, "all: The trigger recovers at the start of a full read")
        expect(lastPlug.value("active").reads, 1, "all: Only one of the two reads it")
        await last.warmCache()
        expect(lastPlug.value("active").reads, 2, "all: The next full read reads it again")
    }

    static func main() async {
        await directSweep()
        URLProtocol.registerClass(WebhookReceiver.self)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let config = HomeClawConfig.shared

        // Before the restart: a sensor with two equal services, a door that is offline later, and a hidden lamp.
        func sensor() -> HMAccessory { HMAccessory("Sensor", serial: "S1", [("motion", "false"), ("power", "true"), ("power", "false")]) }
        func door() -> HMAccessory { HMAccessory("Door", serial: "S2", [
            ("contact", "closed"), ("switch", "on"), ("switch", nil), ("input_event", nil), ("late", nil),
        ]) }
        func lamp() -> HMAccessory { HMAccessory("Lamp", serial: "S3", [("power", "false")]) }
        let before = HomeKitManager()
        let old = [sensor(), door(), lamp()]
        for accessory in old { accessory.value("serial_number").value = accessory.value("serial_number").deviceValue }
        before.homes = [HMHome(old)]
        config.filterMode = "allowlist"
        before.refreshSavedReferences()
        config.setAllowedAccessories([old[0].id, old[1].id])
        config.webhookConfig = .init(enabled: true, url: "http://fixture.invalid", token: "")
        for accessory in old {
            var trigger = HomeClawConfig.WebhookTrigger.create(label: accessory.name)
            trigger.accessoryID = accessory.id
            config.addWebhookTrigger(trigger)
        }
        before.refreshSavedReferences()
        await settle()

        // The Mac restarts: new ids, no serial numbers and no values.
        let manager = HomeKitManager()
        let new = [sensor(), door(), lamp()]
        new[1].isReachable = false
        manager.homes = [HMHome(new)]
        new.forEach { connect(manager, $0) }
        manager.refreshSavedReferences()
        expect(config.allowedIDs, [old[0].id, old[1].id], "Nothing is exposed before a serial number was read")
        await manager.warmCache()
        await wait { new[0].value("motion").isNotificationEnabled && manager.recoveredIsEmpty }
        await settle()
        expect(config.allowedIDs, [new[0].id, old[1].id], "The accessory that answers is exposed again")
        expect(new[0].services.dropFirst().allSatisfy { $0.characteristics[0].isNotificationEnabled }, true, "HomeClaw subscribed to it")
        expect(new[2].value("power").isNotificationEnabled, false, "A hidden accessory is not subscribed")
        expect(new[2].value("power").reads, 0, "A hidden accessory is not read")
        expect(CharacteristicCache.shared.cachedState(for: new[0].id)?["motion"], "false", "Its value is in the cache")
        expect(manager.menuPushes > 0, true, "The menu is updated")
        expect(events.count, 0, "The first read is not an event")
        expect(WebhookReceiver.count, 0, "The first read fires no trigger")

        change(new[0], "motion", to: "true")
        await wait { WebhookReceiver.count == 1 }
        await settle()
        expect(events.count, 1, "A change is one event")
        expect(events.first?["previous_value"] as? String, "false", "The event has the value from before")
        expect(WebhookReceiver.count, 1, "The trigger of the recovered accessory fires once")

        // The door becomes reachable. It opens after its contact was read, while HomeClaw still reads
        // another value, which does not load at first.
        new[1].value("late").onRead = { [door = new[1]] in
            door.value("late").onRead = {}
            change(door, "contact", to: "open")
            change(door, "input_event", to: "single_press")
        }
        new[1].isReachable = true
        manager.accessoryDidUpdateReachability(new[1])
        await wait { new[1].value("late").isNotificationEnabled && manager.recoveredIsEmpty }
        await settle()
        expect(config.allowedIDs, [new[0].id, new[1].id], "It recovers as soon as it is reachable")
        expect(new[0].value("motion").reads, 1, "Only the recovered accessory is read")
        expect(events.count, 3, "Its first read is not an event, but a change and a button press during that read are")
        expect(events.contains { $0["previous_value"] as? String == "closed" }, true, "That event has the value from before")
        expect(events.count { $0["characteristic"] as? String == "input_event" }, 1, "The button press is one event")
        expect(WebhookReceiver.count, 3, "Both fire the trigger")
        change(new[1], "late", to: "1")
        await settle()
        expect(events.count, 3, "A first value that comes late is not an event")
        let second = new[1].services.flatMap(\.characteristics).last { $0.characteristicType == "switch" }!
        second.value = "off"
        second.notify()
        await settle()
        expect(events.count, 3, "Also not if another service of the same kind has a value")
        second.value = "on"
        second.notify()
        await wait { WebhookReceiver.count == 4 }
        await settle()
        expect(events.count, 4, "Its next value is an event")
        change(new[1], "late", to: "2")
        change(new[1], "contact", to: "closed")
        await wait { WebhookReceiver.count == 6 }
        await settle()
        expect(events.count, 6, "Later changes are events")
        expect(WebhookReceiver.count, 6, "Its trigger fires")

        // The next full read keeps the values instead of dropping them because the list changed.
        let state = CharacteristicCache.shared.cachedState(for: new[1].id)
        Task { await manager.warmCache() }
        await Task.yield()
        expect(CharacteristicCache.shared.cachedState(for: new[1].id), state, "The cache knows the recovered accessories")
        await settle()
        expect(WebhookReceiver.count, 6, "Reading everything again fires nothing")

        await modeAll(manager)

        print(failures == 0 ? "PASS" : "FAIL: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
