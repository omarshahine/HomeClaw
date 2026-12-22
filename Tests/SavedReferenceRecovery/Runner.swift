import Foundation

@main @MainActor struct Runner {
    static var failures = 0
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

    static func main() async {
        URLProtocol.registerClass(WebhookReceiver.self)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let config = HomeClawConfig.shared

        // Before the restart: a sensor with two equal services, a door that is offline later, and a hidden lamp.
        func sensor() -> HMAccessory { HMAccessory("Sensor", serial: "S1", [("motion", "false"), ("power", "true"), ("power", "false")]) }
        func door() -> HMAccessory { HMAccessory("Door", serial: "S2", [("contact", "closed"), ("late", nil)]) }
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
        }
        new[1].isReachable = true
        manager.accessoryDidUpdateReachability(new[1])
        await wait { new[1].value("late").isNotificationEnabled && manager.recoveredIsEmpty }
        await settle()
        expect(config.allowedIDs, [new[0].id, new[1].id], "It recovers as soon as it is reachable")
        expect(new[0].value("motion").reads, 1, "Only the recovered accessory is read")
        expect(events.count, 2, "Its first read is not an event, but a change during that read is one")
        expect(events.contains { $0["previous_value"] as? String == "closed" }, true, "That event has the value from before")
        expect(WebhookReceiver.count, 2, "The change during the read fires the trigger")
        change(new[1], "late", to: "1")
        await settle()
        expect(events.count, 2, "A first value that comes late is not an event")
        change(new[1], "late", to: "2")
        change(new[1], "contact", to: "closed")
        await wait { WebhookReceiver.count == 4 }
        await settle()
        expect(events.count, 4, "Later changes are events")
        expect(WebhookReceiver.count, 4, "Its trigger fires")

        // The next full read keeps the values instead of dropping them because the list changed.
        let state = CharacteristicCache.shared.cachedState(for: new[1].id)
        Task { await manager.warmCache() }
        await Task.yield()
        expect(CharacteristicCache.shared.cachedState(for: new[1].id), state, "The cache knows the recovered accessories")
        await settle()
        expect(WebhookReceiver.count, 4, "Reading everything again fires nothing")

        print(failures == 0 ? "PASS" : "FAIL: \(failures)")
        exit(failures == 0 ? 0 : 1)
    }
}
