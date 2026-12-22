import XCTest
@testable import HomeClaw

/// Replays a HomeKit id change against saved configuration, without HomeKit.
@MainActor
final class SavedReferencesTests: XCTestCase {
    private var directory: URL!
    private var configFile: URL { directory.appendingPathComponent("config.json") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("homeclaw-refs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    // MARK: - Fixtures

    private func home(_ id: String, _ name: String) -> LiveReference {
        LiveReference(kind: .home, id: id, details: .init(home: name, name: name))
    }

    private func accessory(
        _ id: String, _ name: String, room: String? = "Room 1", home: String = "Home A",
        model: String? = "Model 1", serial: String? = "S1"
    ) -> LiveReference {
        LiveReference(kind: .accessory, id: id, details: .init(
            home: home, name: name, room: room, manufacturer: "Maker", model: model, serial: serial))
    }

    private func scene(_ id: String, _ name: String, home: String = "Home A") -> LiveReference {
        LiveReference(kind: .scene, id: id, details: .init(home: home, name: name))
    }

    private func load() -> HomeClawConfig { HomeClawConfig(directory: directory) }

    private func writeOldConfig(_ fields: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: fields.merging(["configVersion": 2]) { old, _ in old })
            .write(to: configFile)
    }

    /// The same check `HomeKitManager.filterAccessories` makes.
    private func exposed(_ config: HomeClawConfig, _ live: [LiveReference]) -> [String] {
        let accessories = live.filter { $0.kind == .accessory }.map(\.id)
        guard config.filterMode == "allowlist" else { return accessories }
        return accessories.filter { config.allowedIDs?.contains($0) == true }
    }

    // MARK: - Default home

    func testOldConfigMigratesThenRecoversDefaultHomeAfterRestart() throws {
        try writeOldConfig(["defaultHomeID": "OLD-B", "temperatureUnit": "C"])
        load().see([home("OLD-A", "Home A"), home("OLD-B", "Home B")])

        let config = load()
        XCTAssertEqual(config.defaultHomeID, "OLD-B", "Migration must not change the saved id")
        config.see([home("NEW-A", "Home A"), home("NEW-B", "Home B")])
        XCTAssertEqual(config.defaultHomeID, "NEW-B")
        XCTAssertEqual(config.unresolvedReferences, [])
        XCTAssertEqual(load().defaultHomeID, "NEW-B", "The new id must be on disk")
        XCTAssertEqual(load().temperatureUnit, "C")
    }

    func testOldConfigWithStaleIDIsKeptAndReported() throws {
        let stale = UUID().uuidString
        try writeOldConfig(["defaultHomeID": stale])
        let config = load()
        config.see([home("NEW-A", "Home A")])
        XCTAssertEqual(config.defaultHomeID, stale)
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.noSavedDetails])
        XCTAssertEqual(load().defaultHomeID, stale)

        // HomeKit can return to an earlier set of ids.
        config.see([home(stale, "Home A")])
        XCTAssertEqual(config.unresolvedReferences, [])
        config.see([home("NEW-A", "Home A")])
        XCTAssertEqual(config.defaultHomeID, "NEW-A")
    }

    func testTwoHomesWithTheSameNameAreNotGuessed() {
        let config = load()
        config.see([home("OLD-A", "Home A")])
        config.defaultHomeID = "OLD-A"
        config.see([home("NEW-1", "Home A"), home("NEW-2", "Home A")])
        XCTAssertEqual(config.defaultHomeID, "OLD-A")
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.ambiguous])
    }

    /// HomeKit lists only the other home of that name for a moment, without a restart.
    func testOtherHomeWithTheSameNameNeverReplacesAMissingOne() {
        let config = load()
        let both = [
            home("A", "Home A"), home("B", "Home A"), scene("SCENE-A", "Evening"), scene("SCENE-B", "Evening"),
        ]
        config.see(both)
        var evening = HomeClawConfig.WebhookTrigger.create(label: "Evening")
        evening.sceneID = "SCENE-A"
        config.webhookTriggers = [evening]
        config.defaultHomeID = "A"
        for config in [config, load()] {
            config.see([home("B", "Home A"), scene("SCENE-B", "Evening")])
            XCTAssertEqual(config.defaultHomeID, "A")
            XCTAssertEqual(config.webhookTriggers.map(\.sceneID), ["SCENE-A"])
            XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.ambiguous, .ambiguous])
        }
        config.see(both)
        XCTAssertEqual(config.defaultHomeID, "A")
        XCTAssertEqual(config.unresolvedReferences, [])
    }

    func testRenamedHome() {
        let config = load()
        config.see([home("OLD-A", "Home A"), home("OLD-B", "Home B")])
        config.defaultHomeID = "OLD-B"

        // Renamed while the id was still valid: the new name is saved and used.
        config.see([home("OLD-A", "Home A"), home("OLD-B", "Cabin")])
        config.see([home("MID-A", "Home A"), home("MID-B", "Cabin")])
        XCTAssertEqual(config.defaultHomeID, "MID-B")

        // Renamed and renumbered while HomeClaw did not run: nothing matches.
        config.see([home("NEW-A", "Home A"), home("NEW-B", "Lodge")])
        XCTAssertEqual(config.defaultHomeID, "MID-B")
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.notFound])
    }

    func testDefaultHomeSavedAsNameBecomesID() {
        let config = load()
        config.defaultHomeID = "home b"
        config.see([home("ID-A", "Home A"), home("ID-B", "Home B")])
        XCTAssertEqual(config.defaultHomeID, "ID-B")
    }

    // MARK: - Allow list

    private func allowlist(_ ids: [String], _ live: [LiveReference]) -> HomeClawConfig {
        let config = load()
        config.see(live)
        config.filterMode = "allowlist"
        config.setAllowedAccessories(ids)
        return config
    }

    func testAllowlistFollowsIDsAndExposesNothingElse() {
        let config = allowlist(["OLD-1"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Lock"),
        ])
        let live = [home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lock")]
        XCTAssertEqual(exposed(config, live), [], "Before recovery, stale ids must expose nothing")
        config.see(live)
        XCTAssertEqual(exposed(config, live), ["NEW-1"])
    }

    func testStaleAllowlistWithoutDetailsFailsClosed() throws {
        try writeOldConfig(["accessoryFilterMode": "allowlist", "allowedAccessoryIDs": ["OLD-1", "OLD-2"]])
        let config = load()
        let live = [home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lock")]
        config.see(live)
        XCTAssertEqual(exposed(config, live), [])
        XCTAssertEqual(config.allowedIDs, ["OLD-1", "OLD-2"])
        XCTAssertEqual(config.unresolvedReferences.count, 2)
        XCTAssertEqual(config.warnings.map { $0["code"] }, ["stale_allow_list"])
        config.removeUnresolvedAllowedAccessories()
        XCTAssertEqual(exposed(config, live), [], "An emptied list must expose nothing")
        XCTAssertEqual(config.warnings.map { $0["code"] }, ["empty_allow_list"])
    }

    func testAccessoryIsNotMatchedWhenAnyDetailDiffers() {
        for changed in [
            accessory("NEW", "Lamp 2"), accessory("NEW", "Lamp", room: "Room 2"), accessory("NEW", "Lamp", room: nil),
            accessory("NEW", "Lamp", home: "Home B"), accessory("NEW", "Lamp", model: "Model 2"),
            accessory("NEW", "Lamp", serial: "S2"), accessory("NEW", "Lamp", serial: nil),
        ] {
            let serialIsMissing = changed.details.serial == nil
            let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")])
            let live = [home("H2", "Home A"), home("HB2", "Home B"), changed]
            config.see(live)
            XCTAssertEqual(exposed(config, live), [], "\(changed.details)")
            XCTAssertEqual(config.allowedIDs, ["OLD"])
            XCTAssertEqual(config.unresolvedReferences.map(\.reason), [serialIsMissing ? .serialNotRead : .notFound])
        }
    }

    func testSameNameInAnotherRoomIsStillUnique() {
        let config = allowlist(["OLD-1"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Lamp", room: "Room 2"),
        ])
        config.see([
            home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lamp", room: "Room 2"),
        ])
        XCTAssertEqual(config.allowedIDs, ["NEW-1"])
    }

    /// Only one of two identical accessories was allowed. If the allowed one is gone after
    /// the restart, the other must not take its place.
    func testRemainingTwinIsNotAllowed() {
        let config = allowlist(["OLD-1"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Lamp"),
        ])
        for live in [
            [home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lamp")],
            [home("H2", "Home A"), accessory("NEW-2", "Lamp")],
        ] {
            config.see(live)
            XCTAssertEqual(exposed(config, live), [])
            XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.ambiguous])
        }
    }

    /// HomeKit may list only the allowed twin for a while. That must not make it look unique.
    func testTwinIsRememberedWhileHomeKitDoesNotListIt() {
        let config = allowlist(["OLD-1"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Lamp"),
        ])
        config.see([home("H", "Home A"), accessory("OLD-1", "Lamp")])
        let restarted = load()
        let live = [home("H2", "Home A"), accessory("NEW-2", "Lamp")]
        restarted.see(live)
        XCTAssertEqual(exposed(restarted, live), [])
        XCTAssertEqual(restarted.unresolvedReferences.map(\.reason), [.ambiguous])
    }

    func testTwinIsForgottenOnceItIsSeenToDiffer() {
        let config = allowlist(["OLD-1"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Lamp"),
        ])
        config.see([home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Fan")])
        config.see([home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Fan")])
        XCTAssertEqual(config.allowedIDs, ["NEW-1"])
    }

    private func trigger(on id: String) -> HomeClawConfig.WebhookTrigger {
        var trigger = HomeClawConfig.WebhookTrigger.create(label: "Lamp")
        trigger.accessoryID = id
        return trigger
    }

    /// `OLD` is allowed and has a trigger.
    private func allowedLamp(_ others: [LiveReference] = []) -> HomeClawConfig {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")] + others)
        config.webhookTriggers = [trigger(on: "OLD")]
        return config
    }

    private func assertNothingPassed(_ config: HomeClawConfig, _ live: [LiveReference], line: UInt = #line) {
        XCTAssertEqual(exposed(config, live), [], line: line)
        XCTAssertEqual(config.allowedIDs?.contains("OLD"), true, line: line)
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["OLD"], line: line)
    }

    /// The accessory was paired again and selected again. Its old entry must not matter.
    func testReplacementSelectedByTheUserSurvivesARestart() {
        let config = allowedLamp()
        let paired = [home("H", "Home A"), accessory("PAIRED", "Lamp")]
        let start = SuspendingClock.now
        config.see(paired, now: start)
        config.see(paired, now: start + .seconds(300))
        assertNothingPassed(config, paired)
        config.setAllowedAccessories([.init(id: "PAIRED", isAllowed: true, isChosen: true)])
        XCTAssertEqual(exposed(config, paired), ["PAIRED"])

        let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
        config.see(live)
        XCTAssertEqual(exposed(config, live), ["NEW"])
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["OLD"], "This trigger must be created again")
    }

    func testRemovedAccessoryNeverPassesItsPermission() {
        let gone = [home("H", "Home A"), accessory("FAN", "Fan")]
        let equal = [home("H2", "Home A"), accessory("NEW", "Lamp")]
        for steps in [
            [gone, equal],                                                         // removed, restart with an equal one
            [gone, [home("H2", "Home A")], equal],                                 // removed, restart, added
            [gone, [home("H", "Home A"), accessory("FAN", "Lamp")], equal],        // another one renamed, restart
        ] {
            try? FileManager.default.removeItem(at: configFile)
            _ = allowedLamp([accessory("FAN", "Fan")])
            for live in steps {
                let config = load()
                let start = SuspendingClock.now
                config.see(live, now: start)
                config.see(live, now: start + .seconds(300))
                assertNothingPassed(config, live)
            }
        }
    }

    /// Removed while HomeClaw did not run, so only the view after the restart shows it.
    func testAccessoryMissingAfterARestartIsNotMatchedLater() {
        let config = allowedLamp()
        let partial = [home("H2", "Home A"), accessory("NEW-F", "Fan")]
        let start = SuspendingClock.now
        config.see(partial, now: start)
        config.see(partial, now: start + .seconds(300))
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
        config.see(live)
        assertNothingPassed(config, live)
    }

    /// `accessory` in the home with this id. Both homes have the same name.
    private func lamp(_ id: String, homeID: String, serial: String?) -> LiveReference {
        var details = accessory("", "Lamp", serial: serial).details
        details.homeID = homeID
        return LiveReference(kind: .accessory, id: id, details: details)
    }

    /// HomeKit lists only the other home for a moment, without a restart.
    func testEqualAccessoryInAnotherHomeWithTheSameNameNeverReplacesAMissingOne() {
        for serial in ["S1", nil] {
            try? FileManager.default.removeItem(at: configFile)
            let onlyB = [home("B", "Home A"), lamp("LAMP-B", homeID: "B", serial: serial)]
            let both = [home("A", "Home A"), lamp("OLD", homeID: "A", serial: serial)] + onlyB
            let config = allowlist(["OLD"], both)
            config.webhookTriggers = [trigger(on: "OLD")]
            for config in [config, load()] {
                let start = SuspendingClock.now
                for seconds in [0, 300, 600] {
                    config.see(onlyB, now: start + .seconds(seconds))
                    assertNothingPassed(config, onlyB)
                    XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.ambiguous, .ambiguous])
                }
                config.see(both)
                XCTAssertEqual(exposed(config, both), ["OLD"])
                XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["OLD"])
                XCTAssertEqual(config.unresolvedReferences, [])
            }
        }
    }

    /// Two saved ids become one. What was known about look-alikes must survive in either order.
    func testMergedEntriesKeepTheLookalikesSeenTogether() throws {
        var old = accessory("", "Lamp").details
        old.homeID = "GONE"
        var current = old
        current.homeID = "A"
        current.lookalikeIDs = ["LAMP-B"]
        current.seenTogetherIDs = ["LAMP-B"]
        for ids in [["OLD", "NEW"], ["NEW", "OLD"]] {
            var data = HomeClawConfig.ConfigData()
            data.configVersion = 2
            data.accessoryFilterMode = "allowlist"
            data.allowedAccessoryIDs = ids
            data.savedReferences = ["accessory:OLD": old, "accessory:NEW": current]
            try JSONEncoder().encode(data).write(to: configFile)
            load().see([home("A", "Home A"), lamp("NEW", homeID: "A", serial: "S1")])

            let saved = try JSONDecoder().decode(HomeClawConfig.ConfigData.self, from: Data(contentsOf: configFile))
            XCTAssertEqual(saved.allowedAccessoryIDs, ["NEW"])
            XCTAssertEqual(saved.savedReferences?.keys.sorted(), ["accessory:NEW"])
            XCTAssertEqual(saved.savedReferences?["accessory:NEW"]?.lookalikeIDs, ["LAMP-B"])
            XCTAssertEqual(saved.savedReferences?["accessory:NEW"]?.seenTogetherIDs, ["LAMP-B"])
            let onlyB = [home("B", "Home A"), lamp("LAMP-B", homeID: "B", serial: "S1")]
            let config = load()
            config.see(onlyB)
            XCTAssertEqual(exposed(config, onlyB), [])
        }
    }

    func testSavedDetailsWithoutSeenTogetherIDsStillRecover() throws {
        _ = allowedLamp()
        var file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configFile)) as? [String: Any])
        var references = try XCTUnwrap(file["savedReferences"] as? [String: [String: Any]])
        for key in references.keys { references[key]?["seenTogetherIDs"] = nil }
        file["savedReferences"] = references
        try JSONSerialization.data(withJSONObject: file).write(to: configFile)
        let config = load()
        config.see([home("H2", "Home A"), accessory("NEW", "Lamp")])
        XCTAssertEqual(config.allowedIDs, ["NEW"])
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["NEW"])
    }

    func testLookalikeAddedWhileHomeClawDidNotRunIsRemembered() {
        for selectsAgain in [false, true] {
            try? FileManager.default.removeItem(at: configFile)
            let config = allowedLamp()
            let both = [home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lamp")]
            config.see(both)
            assertNothingPassed(config, both)
            if selectsAgain {
                config.setAllowedAccessories([.init(id: "NEW-1", isAllowed: true, isChosen: true), .init(id: "NEW-2", isAllowed: false)])
                XCTAssertEqual(exposed(config, both), ["NEW-1"])
            }
            for live in [
                [home("H2", "Home A"), accessory("NEW-2", "Lamp")], [home("H3", "Home A"), accessory("LAST", "Lamp")],
            ] {
                let restarted = load()
                restarted.see(live)
                assertNothingPassed(restarted, live)
            }
        }
    }

    /// The renamed one may be the allowed one, so the other must not get its permission.
    func testRenamingOneOfTwoLookalikesAfterARestartDoesNotChooseTheOther() {
        for changed in [accessory("NEW-2", "Lamp 2"), accessory("NEW-2", "Lamp", room: "Room 2")] {
            try? FileManager.default.removeItem(at: configFile)
            let config = allowedLamp()
            config.see([home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lamp")])
            let live = [home("H2", "Home A"), accessory("NEW-1", "Lamp"), changed]
            config.see(live)
            assertNothingPassed(config, live)
        }
    }

    /// With no network at login, HomeKit can show a home long before its accessories.
    func testHomeThatStaysEmptyAfterARestartRecoversWhenItLoads() {
        let config = allowlist(["OLD", "OLD-F"], [
            home("H", "Home A"), accessory("OLD", "Lamp"), accessory("OLD-F", "Fan"),
        ])
        config.webhookTriggers = [trigger(on: "OLD")]
        let empty = [home("H2", "Home A")]
        let start = SuspendingClock.now
        config.see(empty, now: start)
        config.see(empty, now: start + .seconds(3600))
        // The 5 minutes start with the first accessory, not with the home.
        config.see(empty + [accessory("NEW-F", "Fan")], now: start + .seconds(3601))
        config.see(empty + [accessory("NEW-F", "Fan")], now: start + .seconds(3900))
        let live = empty + [accessory("NEW-F", "Fan"), accessory("NEW", "Lamp")]
        config.see(live, now: start + .seconds(3901))
        XCTAssertEqual(Set(exposed(config, live)), ["NEW", "NEW-F"])
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["NEW"])
        XCTAssertEqual(config.unresolvedReferences, [])
    }

    func testEmptyHomeMarksNothingAndARestartStillRecovers() {
        let config = allowedLamp()
        let start = SuspendingClock.now
        config.see([home("H", "Home A"), accessory("OLD", "Lamp")], now: start)
        config.see([home("H", "Home A")], now: start + .seconds(600))
        config.see([home("H", "Home A")], now: start + .seconds(1200))
        // The Mac restarts now, and again while the home is still empty.
        for id in ["H2", "H3"] {
            let empty = load()
            empty.see([home(id, "Home A")], now: start)
            empty.see([home(id, "Home A")], now: start + .seconds(600))
        }
        let restarted = load()
        let live = [home("H4", "Home A"), accessory("NEW", "Lamp")]
        restarted.see(live)
        XCTAssertEqual(exposed(restarted, live), ["NEW"])
        XCTAssertEqual(restarted.webhookTriggers.map(\.accessoryID), ["NEW"])
    }

    /// HomeClaw starts again without an id change, and HomeKit first lists only some accessories.
    func testRestartDuringAPartialListOfTheSameHomeStillRecovers() {
        for (seconds, recovers) in [(299, true), (300, false)] {
            try? FileManager.default.removeItem(at: configFile)
            _ = allowedLamp([accessory("FAN", "Fan")])
            let partial = [home("H", "Home A"), accessory("FAN", "Fan")]
            let config = load()
            let start = SuspendingClock.now
            config.see(partial, now: start)
            config.see(partial, now: start + .seconds(seconds))
            let restarted = load()
            let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("NEW-F", "Fan")]
            restarted.see(live)
            XCTAssertEqual(exposed(restarted, live), recovers ? ["NEW"] : [])
            XCTAssertEqual(restarted.webhookTriggers.map(\.accessoryID), [recovers ? "NEW" : "OLD"])
        }
    }

    func testPartialLoadDoesNotLoseThePermission() {
        let config = allowedLamp()
        config.see([home("H", "Home A")])
        config.see([home("H", "Home A"), accessory("OLD", "Lamp")])
        // After a restart the home can load before its accessories.
        config.see([home("H2", "Home A")])
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
        config.see(live)
        XCTAssertEqual(exposed(config, live), ["NEW"])
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["NEW"])
        XCTAssertEqual(config.unresolvedReferences, [])
    }

    func testBadSavedDetailsDoNotMakeTheConfigUnreadable() throws {
        _ = allowedLamp()
        let good = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configFile)) as? [String: Any])
        let references = try XCTUnwrap(good["savedReferences"] as? [String: Any])
        for (bad, allowed) in [
            (references.merging(["accessory:X": ["name": 1]]) { old, _ in old } as Any, ["NEW"]),
            (["accessory:OLD": "text"] as Any, ["OLD"]), ("text" as Any, ["OLD"]),
        ] {
            try JSONSerialization.data(withJSONObject: good.merging(["savedReferences": bad]) { _, new in new })
                .write(to: configFile)
            let config = load()
            XCTAssertEqual(config.warnings.count, 0)
            XCTAssertEqual(config.filterMode, "allowlist")
            config.see([home("H2", "Home A"), accessory("NEW", "Lamp")])
            XCTAssertEqual(config.allowedIDs, Set(allowed))
        }
    }

    /// Two equal accessories were both allowed. Which one is left cannot be known.
    func testTwoAllowedTwinsAreNotMatched() {
        let config = allowlist(["OLD-1", "OLD-2"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Lamp"),
        ])
        config.see([home("H2", "Home A"), accessory("NEW-2", "Lamp")])
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.ambiguous, .ambiguous])
    }

    /// An accessory was removed and an equal one was added while the Mac kept running.
    func testEqualReplacementInAnUnchangedHomeIsNotMatched() {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")])
        var trigger = HomeClawConfig.WebhookTrigger.create(label: "Lamp")
        trigger.accessoryID = "OLD"
        config.webhookTriggers = [trigger]
        let live = [home("H", "Home A"), accessory("ADDED", "Lamp")]
        config.see(live)
        XCTAssertEqual(exposed(config, live), [])
        XCTAssertEqual(config.allowedIDs, ["OLD"])
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["OLD"])
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.notFound, .notFound])

        // The same accessory in a second home with that name does not mean this home has a new id.
        var details = accessory("", "Lamp").details
        details.homeID = "H9"
        config.see([home("H", "Home A"), home("H9", "Home A"), LiveReference(kind: .accessory, id: "ADDED", details: details)])
        XCTAssertEqual(config.allowedIDs, ["OLD"])
    }

    func testHardwareDetailUnknownWhenSavedMustStillBeUnknown() {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp", serial: nil)])
        config.see([home("H2", "Home A"), accessory("OTHER", "Lamp", serial: "S2")])
        XCTAssertEqual(config.allowedIDs, ["OLD"], "A device with a new serial number may be another device")
        config.see([home("H2", "Home A"), accessory("NEW", "Lamp", serial: nil)])
        XCTAssertEqual(config.allowedIDs, ["NEW"])
    }

    func testPartlyLoadedTwinMakesAMatchAmbiguous() {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")])
        config.see([
            home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lamp", serial: nil),
        ])
        XCTAssertEqual(config.allowedIDs, ["OLD"])
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.serialNotRead])
        // Once the serial number has loaded, the two are distinct.
        config.see([
            home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Lamp", serial: "S2"),
        ])
        XCTAssertEqual(config.allowedIDs, ["NEW-1"])
    }

    // MARK: - Serial number not loaded after a restart of the Mac

    /// HomeKit gives no serial number after a restart of the Mac until something reads it.
    private func notRead(_ reference: LiveReference) -> LiveReference {
        var reference = reference
        reference.serialIsRead = false
        return reference
    }

    /// Shows `live` for longer than the time after which a missing accessory counts as removed.
    private func seeForLong(_ config: HomeClawConfig, _ live: [LiveReference]) {
        let start = SuspendingClock.now
        for seconds in [0, 300, 600] { config.see(live, now: start + .seconds(seconds)) }
    }

    func testSerialNumberThatLoadsLateStillRecovers() {
        // `S0` stands for an old value that HomeKit still holds. An equal one is no proof either.
        for held in [nil, "S0", "S1"] {
            try? FileManager.default.removeItem(at: configFile)
            allowedLamp().defaultHomeID = "H"
            let config = load()
            let early = [home("H2", "Home A"), notRead(accessory("NEW", "Lamp", serial: held))]
            seeForLong(config, early)
            XCTAssertEqual(config.defaultHomeID, "H2", "A home needs no serial number")
            assertNothingPassed(config, early)
            XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.serialNotRead, .serialNotRead])

            for config in [config, load()] {
                let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
                config.see(live)
                XCTAssertEqual(exposed(config, live), ["NEW"])
                XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["NEW"])
                XCTAssertEqual(config.unresolvedReferences, [])
            }
        }
    }

    func testAnotherSerialNumberReadFromTheDeviceIsNeverMatched() {
        let config = allowedLamp()
        seeForLong(config, [home("H2", "Home A"), notRead(accessory("NEW", "Lamp", serial: nil))])
        let other = [home("H2", "Home A"), accessory("NEW", "Lamp", serial: "S2")]
        seeForLong(config, other)
        assertNothingPassed(config, other)
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.notFound, .notFound])
        // The saved one was missing, so an equal one that appears now is a new accessory.
        let added = other + [accessory("ADDED", "Lamp")]
        config.see(added)
        assertNothingPassed(config, added)
    }

    func testUnreadSerialNumberDoesNotReplaceTheSavedOne() {
        for held in [nil, "S0"] {
            try? FileManager.default.removeItem(at: configFile)
            let config = allowedLamp()
            seeForLong(config, [home("H", "Home A"), notRead(accessory("OLD", "Lamp", serial: held))])
            let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
            let restarted = load()
            restarted.see(live)
            XCTAssertEqual(exposed(restarted, live), ["NEW"])
        }
    }

    /// An unread value must not make one of two possible accessories look like the only one.
    func testTwoWithUnreadSerialNumbersAreNotGuessed() {
        for held in [nil, "S0"] {
            try? FileManager.default.removeItem(at: configFile)
            let config = allowedLamp()
            let early = [
                home("H2", "Home A"), notRead(accessory("NEW-1", "Lamp", serial: held)), accessory("NEW-2", "Lamp"),
            ]
            seeForLong(config, early)
            assertNothingPassed(config, early)
            XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.serialNotRead, .serialNotRead])
            XCTAssertEqual(config.waitingTriggerCandidates, [:], "Neither may be shown as the saved one")

            let live = [home("H2", "Home A"), accessory("NEW-1", "Lamp", serial: "S2"), accessory("NEW-2", "Lamp")]
            config.see(live)
            XCTAssertEqual(exposed(config, live), ["NEW-2"])
        }
    }

    /// HomeKit holds an old serial number for a look-alike. After a restart it lists only that one.
    func testOldSerialNumberDoesNotRuleOutALookalike() {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp"), accessory("TWIN", "Lamp")])
        config.see([home("H", "Home A"), accessory("OLD", "Lamp"), notRead(accessory("TWIN", "Lamp", serial: "S0"))])
        let restarted = load()
        let live = [home("H2", "Home A"), accessory("NEW-TWIN", "Lamp")]
        restarted.see(live)
        XCTAssertEqual(exposed(restarted, live), [])
        XCTAssertEqual(restarted.unresolvedReferences.map(\.reason), [.ambiguous])
    }

    /// Two lamps with the same name were told apart once. A later start in which one is offline must not undo that.
    func testLampsThatWereToldApartStillRecover() {
        for held in [nil, "S2"] {
            try? FileManager.default.removeItem(at: configFile)
            _ = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp"), accessory("OTHER", "Lamp", serial: "S2")])
            for _ in 0..<2 {
                load().see([home("H", "Home A"), accessory("OLD", "Lamp"), notRead(accessory("OTHER", "Lamp", serial: held))])
            }
            let config = load()
            let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("NEW-OTHER", "Lamp", serial: "S2")]
            config.see(live)
            XCTAssertEqual(exposed(config, live), ["NEW"])
        }
    }

    /// HomeKit lists the other lamp a moment later than the saved one, and its serial number is not read again.
    func testLampsThatWereToldApartStillRecoverWhenOneWasNotListedForAMoment() {
        _ = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp"), accessory("OTHER", "Lamp", serial: "S2")])
        let restarted = load()
        restarted.see([home("H", "Home A"), accessory("OLD", "Lamp")])
        restarted.see([home("H", "Home A"), accessory("OLD", "Lamp"), notRead(accessory("OTHER", "Lamp", serial: nil))])
        let config = load()
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("NEW-OTHER", "Lamp", serial: "S2")]
        config.see(live)
        XCTAssertEqual(exposed(config, live), ["NEW"])
    }

    func testRecoveryReturnsOnlyTheAccessoriesThatAreExposedAgain() {
        let config = allowlist(["OLD-1", "OLD-2", "OLD-3"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Fan"), accessory("OLD-3", "Lock"),
        ])
        let early = [home("H2", "Home A"), accessory("NEW-1", "Lamp"), notRead(accessory("NEW-2", "Fan", serial: nil))]
        XCTAssertEqual(config.updateLiveReferences(withHomeIDs(early)), ["NEW-1"])
        XCTAssertEqual(config.updateLiveReferences(withHomeIDs(early)), [])
        let later = [home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Fan")]
        config.filterMode = "all"
        XCTAssertEqual(config.updateLiveReferences(withHomeIDs(later)), [], "All are exposed already")
    }

    func testRecoveryReturnsTheAccessoryOfARecoveredTriggerInBothModes() {
        for mode in ["allowlist", "all"] {
            try? FileManager.default.removeItem(at: configFile)
            let config = allowlist([], [home("H", "Home A"), accessory("OLD", "Lamp")])
            config.webhookTriggers = [trigger(on: "OLD")]
            config.filterMode = mode
            let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
            XCTAssertEqual(config.updateLiveReferences(withHomeIDs(live)), ["NEW"])
            XCTAssertEqual(config.updateLiveReferences(withHomeIDs(live)), [])
        }
    }

    // MARK: - Settings while an accessory waits

    /// `OLD` is allowed and waits for the serial number of `NEW`.
    private func waitingConfig() -> HomeClawConfig {
        try? FileManager.default.removeItem(at: configFile)
        let config = allowedLamp()
        config.see([home("H2", "Home A"), notRead(accessory("NEW", "Lamp", serial: nil)), accessory("FAN", "Fan")])
        return config
    }

    private func rows(_ config: HomeClawConfig) -> [HomeClawConfig.AllowListRow] {
        [.init(id: "NEW", isAllowed: true, waitingIDs: config.waitingAccessories.map(\.id)), .init(id: "FAN", isAllowed: false)]
    }

    func testMessagesSayThatHomeClawWaits() {
        let config = waitingConfig()
        XCTAssertEqual(config.waitingAccessories.map(\.candidateID), ["NEW"])
        XCTAssertEqual(Set(config.waitingTriggerCandidates.values), ["NEW"])
        XCTAssertEqual(config.warnings.map { $0["code"] }, ["waiting_allow_list"])
        for reference in config.unresolvedReferences {
            let message = reference.dictionary["message"] as? String ?? ""
            XCTAssertTrue(message.contains("waits for the serial number"), message)
            XCTAssertTrue(message.contains(reference.triggerID == nil ? "stays hidden" : "does not fire"), message)
            XCTAssertFalse(message.contains("matches nothing"), message)
        }
    }

    func testRemoveMissingKeepsWaitingAccessories() {
        let config = waitingConfig()
        config.setAllowedAccessories(["OLD", "GONE"])
        config.removeUnresolvedAllowedAccessories()
        XCTAssertEqual(config.allowedIDs, ["OLD"])
    }

    func testChangingAnotherAccessoryKeepsAWaitingOneHiddenAndSelected() {
        let config = waitingConfig()
        var list = rows(config)
        list[1].isAllowed = true
        list[1].isChosen = true
        config.setAllowedAccessories(list)
        XCTAssertEqual(config.allowedIDs, ["OLD", "FAN"], "NEW is not confirmed yet")
        config.see([home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("FAN", "Fan")])
        XCTAssertEqual(config.allowedIDs, ["NEW", "FAN"])

        // The list was read before the recovery and is saved after it.
        config.setAllowedAccessories(list)
        XCTAssertEqual(config.allowedIDs, ["NEW", "FAN"])
    }

    func testDeselectedWaitingAccessoryIsNeverExposed() {
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("FAN", "Fan")]
        for savesAfterRecovery in [false, true] {
            let config = waitingConfig()
            var list = rows(config)
            list[0].isAllowed = false
            list[0].isChosen = true
            if savesAfterRecovery { config.see(live) }
            config.setAllowedAccessories(list)
            config.see(live)
            XCTAssertEqual(exposed(config, live), [])
        }
        // Two may match, so the waiting one has no row. Deselect All removes it by its saved id.
        let config = waitingConfig()
        config.setAllowedAccessories([.init(id: "NEW", isAllowed: false), .init(id: "FAN", isAllowed: false)], removing: ["OLD"])
        config.see(live)
        XCTAssertEqual(exposed(config, live), [])
    }

    func testChoosingAWaitingAccessoryAgainExposesItAtOnce() {
        let config = waitingConfig()
        var list = rows(config)
        list[0].isChosen = true
        config.setAllowedAccessories(list)
        XCTAssertEqual(config.allowedIDs, ["NEW"])
    }

    /// A client can save the new id while the old one still waits. They are one selection, so removing
    /// the new id, in Settings or by a client, must be enough.
    func testRemovingAnAllowedCandidateAlsoRemovesTheWaitingID() {
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("FAN", "Fan")]
        let removals: [(HomeClawConfig) -> Void] = [
            { $0.setAllowedAccessories([.init(id: "NEW", isAllowed: false, isChosen: true), .init(id: "FAN", isAllowed: false)]) },
            { config in config.setAllowedAccessories((config.allowedIDs ?? []).filter { $0 != "NEW" }) },
        ]
        for remove in removals {
            let config = waitingConfig()
            config.setAllowedAccessories(["OLD", "NEW", "FAN"])
            XCTAssertEqual(config.allowedIDs, ["NEW", "FAN"])
            XCTAssertEqual(config.waitingAccessories, [])
            remove(config)
            config.see(live)
            XCTAssertEqual(exposed(config, live), ["FAN"])
        }
    }

    /// `OLD` waits, and `NEW` and `TWIN` may both be it, so neither is shown as selected.
    private func twoCandidates() -> HomeClawConfig {
        let config = waitingConfig()
        config.see([
            home("H2", "Home A"), notRead(accessory("NEW", "Lamp", serial: nil)), notRead(accessory("TWIN", "Lamp", serial: nil)),
        ])
        return config
    }

    /// The list was read before the recovery and is saved after it.
    func testSavingAnotherChangeKeepsAnAccessoryThatRecoveredMeanwhile() {
        let config = twoCandidates()
        config.see([home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("TWIN", "Lamp", serial: "S2")])
        XCTAssertEqual(config.allowedIDs, ["NEW"])
        config.setAllowedAccessories([
            .init(id: "NEW", isAllowed: false), .init(id: "TWIN", isAllowed: false), .init(id: "FAN", isAllowed: true, isChosen: true),
        ])
        XCTAssertEqual(config.allowedIDs, ["NEW", "FAN"])
    }

    /// In mode `all` everything starts selected, so the first change must save the others too.
    func testFirstChangeSavesTheRowsThatStartSelected() {
        let config = load()
        var list: [HomeClawConfig.AllowListRow] = [.init(id: "A", isAllowed: true), .init(id: "B", isAllowed: true)]
        list[0].isAllowed = false
        list[0].isChosen = true
        config.setAllowedAccessories(list, allStartSelected: true)
        XCTAssertEqual(config.allowedIDs, ["B"])

        // A client limited access while the list was open.
        config.setAllowedAccessories(["C"])
        config.setAllowedAccessories(list, allStartSelected: true)
        XCTAssertEqual(config.allowedIDs, ["C"])
    }

    /// The list shows A as selected. Then a client clears the selection, and the user selects B.
    func testSelectionThatAClientClearedStaysCleared() {
        let config = load()
        config.setAllowedAccessories(["A"])
        config.setAllowedAccessories([])
        config.setAllowedAccessories([.init(id: "A", isAllowed: true), .init(id: "B", isAllowed: true, isChosen: true)])
        XCTAssertEqual(config.allowedIDs, ["B"])
    }

    func testSettingsReloadsWhenTheOnlyCandidateIsRuledOut() {
        let config = waitingConfig()
        var reloads = 0
        let observer = NotificationCenter.default.addObserver(forName: .savedReferencesDidRecover, object: config, queue: nil) { _ in
            MainActor.assumeIsolated { reloads += 1 }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let ruledOut = [home("H2", "Home A"), accessory("NEW", "Lamp", serial: "S2"), accessory("FAN", "Fan")]
        config.see(ruledOut)
        XCTAssertEqual(config.waitingAccessories, [])
        XCTAssertEqual(config.allowedIDs, ["OLD"])
        XCTAssertEqual(reloads, 1)
        config.see(ruledOut)
        XCTAssertEqual(reloads, 1, "Nothing changed")
    }

    func testAChoiceIsSavedOnce() {
        let config = load()
        var list: [HomeClawConfig.AllowListRow] = [
            .init(id: "A", isAllowed: true, isChosen: true), .init(id: "B", isAllowed: false),
        ]
        config.setAllowedAccessories(list)
        for index in list.indices { list[index].didSave() }
        // A client replaces the selection while the list is open.
        config.setAllowedAccessories(["C"])
        list[1].isAllowed = true
        list[1].isChosen = true
        config.setAllowedAccessories(list)
        XCTAssertEqual(config.allowedIDs, ["B", "C"])
    }

    /// Two may match and one is allowed itself. After it was deselected, the other is ruled out.
    func testDeselectingOneOfTwoCandidatesNeverExposesItLater() {
        // It can also be switched on and off again before the list is saved.
        for ids in [["OLD", "NEW"], ["OLD"]] {
            let config = twoCandidates()
            config.setAllowedAccessories(ids)
            config.setAllowedAccessories([.init(id: "NEW", isAllowed: false, isChosen: true), .init(id: "TWIN", isAllowed: false)])
            let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), accessory("TWIN", "Lamp", serial: "S2")]
            config.see(live)
            XCTAssertEqual(exposed(config, live), [])
        }
    }

    /// The saved accessory can be the other one, so it must not be lost.
    func testChoosingOneOfTwoCandidatesKeepsTheWait() {
        for (new, twin, expected) in [("S1", "S2", ["NEW"]), ("S2", "S1", ["NEW", "TWIN"])] {
            let config = twoCandidates()
            config.setAllowedAccessories([.init(id: "NEW", isAllowed: true, isChosen: true), .init(id: "TWIN", isAllowed: false)])
            XCTAssertEqual(config.allowedIDs, ["OLD", "NEW"])
            XCTAssertEqual(config.waitingAccessories.map(\.id), ["OLD"])
            let live = [home("H2", "Home A"), accessory("NEW", "Lamp", serial: new), accessory("TWIN", "Lamp", serial: twin)]
            config.see(live)
            XCTAssertEqual(exposed(config, live).sorted(), expected)
        }
    }

    func testWebhookTabShowsAWaitingTriggerAtItsAccessory() {
        let config = waitingConfig()
        let shown = WebhookTriggerSelection(config.webhookTriggers, candidates: config.waitingTriggerCandidates)
        XCTAssertEqual(shown.accessoryIDs, ["NEW"], "Otherwise the user adds a second trigger")
        XCTAssertEqual(config.waitingTriggerIDs(home: "Home A"), config.webhookTriggers.map(\.id))
        XCTAssertEqual(config.waitingTriggerIDs(home: "Home B"), [])
    }

    /// Without a saved serial number there is nothing to wait for, and a new one still rules a match out.
    func testUnreadSerialNumberIsNotIgnoredWhenNoneWasSaved() {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp", serial: nil)])
        let live = [home("H2", "Home A"), notRead(accessory("OTHER", "Lamp", serial: "S2"))]
        config.see(live)
        XCTAssertEqual(exposed(config, live), [])
    }

    func testUnreadSerialNumberInAnUnchangedHomeStillCountsAsRemoved() {
        let config = allowedLamp()
        let added = [home("H", "Home A"), notRead(accessory("ADDED", "Lamp", serial: nil))]
        seeForLong(config, added)
        XCTAssertEqual(config.unresolvedReferences.map(\.reason), [.notFound, .notFound])
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
        config.see(live)
        assertNothingPassed(config, live)
    }

    func testSerialNumbersAreReadForSavedAccessoriesAndTheirNamesakesOnly() {
        let config = allowlist(["OLD-1", "OLD-2"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Fan"), accessory("OLD-3", "Lock"),
        ])
        config.see([
            home("H2", "Home A"), accessory("OLD-2", "Fan"), notRead(accessory("NEW-1", "Lamp", serial: nil)),
            accessory("NEW-4", "Lamp", room: "Room 2"), accessory("NEW-3", "Lock"), accessory("NEW-5", "Lamp", home: "Home B"),
        ])
        XCTAssertEqual(config.accessoriesNeedingSerial(), ["NEW-1", "NEW-4", "OLD-2"], "Unmatched ones first")
    }

    func testSettingsSaveKeepsMissingAccessories() {
        let config = allowlist(["OLD-1", "OLD-2"], [
            home("H", "Home A"), accessory("OLD-1", "Lamp"), accessory("OLD-2", "Fan"),
        ])
        config.see([home("H2", "Home A"), accessory("NEW-1", "Lamp")])
        // Deselecting the visible accessory must not expose everything or drop the other one.
        config.setAllowedAccessories([.init(id: "NEW-1", isAllowed: false, isChosen: true)])
        XCTAssertEqual(config.allowedIDs, ["OLD-2"])

        config.setAllowedAccessories([.init(id: "NEW-1", isAllowed: true, isChosen: true)])
        XCTAssertEqual(config.allowedIDs, ["NEW-1", "OLD-2"])
        config.see([home("H2", "Home A"), accessory("NEW-1", "Lamp"), accessory("NEW-2", "Fan")])
        XCTAssertEqual(config.allowedIDs, ["NEW-1", "NEW-2"])
    }

    func testRemoveMissingKeepsAccessoriesThatMatch() {
        let config = allowlist(["ID-1", "GONE"], [home("H", "Home A"), accessory("ID-1", "Lamp")])
        config.removeUnresolvedAllowedAccessories()
        XCTAssertEqual(config.allowedIDs, ["ID-1"])
        XCTAssertEqual(config.unresolvedReferences, [])
    }

    func testMissingAccessoriesAreReportedOnlyWhileTheAllowListIsUsed() {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")])
        config.see([home("H2", "Home A")])
        XCTAssertEqual(config.unresolvedReferences.map(\.id), ["OLD"])
        config.filterMode = "all"
        XCTAssertEqual(config.unresolvedReferences, [])
        XCTAssertEqual((config.toDict()["unresolved_references"] as? [Any])?.count, 0)
        // The list is kept and still recovers, so switching back works.
        config.see([home("H2", "Home A"), accessory("NEW", "Lamp")])
        config.filterMode = "allowlist"
        XCTAssertEqual(config.allowedIDs, ["NEW"])
        XCTAssertEqual(config.unresolvedReferences, [])
    }

    // MARK: - Webhook triggers

    func testTriggersFollowAccessoryAndSceneIDs() {
        let config = load()
        config.see([home("H", "Home A"), accessory("OLD", "Lamp"), scene("OLD-S", "Evening")])
        var lamp = HomeClawConfig.WebhookTrigger.create(label: "Lamp")
        lamp.accessoryID = "OLD"
        lamp.wakeMode = "now"
        var evening = HomeClawConfig.WebhookTrigger.create(label: "Evening")
        evening.sceneID = "OLD-S"
        config.webhookTriggers = [lamp, evening]

        config.see([home("H2", "Home A"), accessory("NEW", "Lamp"), scene("NEW-S", "Evening")])
        lamp.accessoryID = "NEW"
        evening.sceneID = "NEW-S"
        XCTAssertEqual(config.webhookTriggers, [lamp, evening])

        config.see([home("H3", "Home A"), accessory("LAST", "Lamp")])
        XCTAssertEqual(config.webhookTriggers.map(\.sceneID), [nil, "NEW-S"])
        XCTAssertEqual(config.unresolvedReferences.map(\.triggerID), [evening.id])
        XCTAssertNil(config.unresolvedReferences[0].dictionary["name"])
    }

    func testTriggerUpdateKeepsARecoveredID() {
        let config = load()
        config.see([home("H", "Home A"), accessory("OLD", "Lamp")])
        var trigger = HomeClawConfig.WebhookTrigger.create(label: "Lamp")
        trigger.accessoryID = "OLD"
        config.webhookTriggers = [trigger]
        let updated = config.updateWebhookTrigger(id: trigger.id, refresh: {
            config.see([home("H2", "Home A"), accessory("NEW", "Lamp")])
        }, change: { $0.label = "Lamp 2" })
        XCTAssertEqual(updated?.accessoryID, "NEW")
        XCTAssertEqual(config.webhookTriggers.map(\.accessoryID), ["NEW"])
        XCTAssertEqual(config.webhookTriggers.map(\.label), ["Lamp 2"])
        XCTAssertEqual(config.unresolvedReferences, [])
        XCTAssertNil(config.updateWebhookTrigger(id: "none", refresh: {}, change: { _ in }))
    }

    func testWebhookTabReadsRecoveredTriggers() {
        let config = load()
        config.see([home("H", "Home A"), accessory("OLD", "Lamp"), scene("OLD-S", "Evening")])
        var lock = trigger(on: "OLD")
        lock.characteristic = "power"
        lock.wakeMode = "now"
        var evening = HomeClawConfig.WebhookTrigger.create(label: "Evening")
        evening.sceneID = "OLD-S"
        config.webhookTriggers = [trigger(on: "OLD"), lock, evening]

        // What the tab holds is read again when this is posted.
        var shown = WebhookTriggerSelection(config.webhookTriggers)
        var posts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .savedReferencesDidRecover, object: config, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                posts += 1
                shown = WebhookTriggerSelection(config.webhookTriggers)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp"), scene("NEW-S", "Evening")]
        config.see(live)
        config.see(live)
        XCTAssertEqual(posts, 1, "Nothing changed the second time")
        XCTAssertEqual(shown.accessoryIDs, ["NEW"])
        XCTAssertEqual(shown.characteristics, ["NEW:power"])
        XCTAssertEqual(shown.sceneIDs, ["NEW-S"])
        XCTAssertEqual(shown.wakeModes, ["NEW": "next-heartbeat", "NEW:power": "now", "NEW-S": "next-heartbeat"])
    }

    // MARK: - Unchanged behavior and output

    func testRefreshDoesNotSaveOverAnEditMadeByHand() throws {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")])
        var edited = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configFile)) as? [String: Any])
        edited["temperatureUnit"] = "C"
        let contents = try JSONSerialization.data(withJSONObject: edited)
        try contents.write(to: configFile)
        let live = [home("H2", "Home A"), accessory("NEW", "Lamp")]
        config.see(live)
        XCTAssertEqual(try Data(contentsOf: configFile), contents)
        XCTAssertEqual(exposed(config, live), ["NEW"], "The running app still recovers")

        // After a restart of HomeClaw the edit is used and the id is recovered again.
        let restarted = load()
        restarted.see(live)
        XCTAssertEqual(load().temperatureUnit, "C")
        XCTAssertEqual(load().allowedIDs, ["NEW"])

        // A change the user makes in Settings or the CLI is saved as before.
        try contents.write(to: configFile)
        restarted.filterMode = "all"
        XCTAssertEqual(load().filterMode, "all")
    }

    func testUnchangedIDsDoNotRewriteTheFile() throws {
        let live = [home("H", "Home A"), accessory("ID-1", "Lamp")]
        let config = allowlist(["ID-1"], live)
        config.defaultHomeID = "H"
        try FileManager.default.removeItem(at: configFile)
        config.see(live)
        XCTAssertFalse(FileManager.default.fileExists(atPath: configFile.path))
        XCTAssertEqual(config.allowedIDs, ["ID-1"])
        XCTAssertEqual(config.defaultHomeID, "H")
    }

    func testEmptyHomeKitSnapshotIsIgnored() {
        let config = allowlist(["ID-1"], [home("H", "Home A"), accessory("ID-1", "Lamp")])
        config.see([])
        XCTAssertEqual(config.unresolvedReferences, [])
        // The home loads before its accessories.
        config.see([home("H2", "Home A")])
        config.see([home("H2", "Home A"), accessory("ID-2", "Lamp")])
        XCTAssertEqual(config.allowedIDs, ["ID-2"])
    }

    func testConfigOutputReportsUnresolvedAndKeepsExistingFields() throws {
        let config = allowlist(["OLD"], [home("H", "Home A"), accessory("OLD", "Lamp")])
        XCTAssertEqual((config.toDict()["unresolved_references"] as? [Any])?.count, 0)
        config.see([home("H", "Home A")])
        let output = config.toDict()
        XCTAssertEqual(output["allowed_accessory_ids"] as? [String], ["OLD"])
        let entry = try XCTUnwrap((output["unresolved_references"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["setting"] as? String, "allowed_accessory_ids")
        XCTAssertEqual(entry["reason"] as? String, "not_found")
        XCTAssertEqual(entry["name"] as? String, "Lamp")
        XCTAssertNil(entry["serial"])
    }
}

/// Each accessory carries the id of its home, as in HomeKit.
private func withHomeIDs(_ live: [LiveReference]) -> [LiveReference] {
    live.map { item in
        guard item.kind == .accessory, item.details.homeID == nil else { return item }
        var details = item.details
        details.homeID = live.first { $0.kind == .home && $0.details.name == details.home }?.id
        return LiveReference(kind: item.kind, id: item.id, details: details, serialIsRead: item.serialIsRead)
    }
}

private extension HomeClawConfig {
    /// Reports `live` as HomeKit does.
    func see(_ live: [LiveReference], now: SuspendingClock.Instant = .now) {
        updateLiveReferences(withHomeIDs(live), now: now)
    }
}
