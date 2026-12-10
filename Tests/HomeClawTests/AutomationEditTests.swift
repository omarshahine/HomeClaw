import HomeKit
import XCTest
@testable import HomeClaw

/// `automations edit`: the predicate helpers it relies on to keep the conjunct kinds
/// an edit doesn't replace, and the demo-mode contract the manager mirrors.
/// HomeKit triggers have no public initializers, so the live write path is not
/// covered here (see docs/TEST_PLAN.md).
@MainActor
final class AutomationEditTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        DemoFixtures.resetState()
    }

    override func tearDown() async throws {
        DemoFixtures.resetState()
        try await super.tearDown()
    }

    // MARK: - Conjunct helpers

    private func weekdayPredicate(_ weekday: Int) -> NSPredicate {
        var dc = DateComponents()
        dc.weekday = weekday
        return NSComparisonPredicate(
            leftExpression: NSExpression(forKeyPath: "currentDate"),
            rightExpression: NSExpression(forConstantValue: dc),
            modifier: .direct, type: .equalTo, options: [])
    }

    func testConjunctKindClassifiesTimeWeekdayAndUnknown() throws {
        let sunset = try XCTUnwrap(TimeCondition.parse("sunset-30", relation: .after)?.predicate())
        let clock = try XCTUnwrap(TimeCondition.parse("22:00", relation: .before)?.predicate())
        XCTAssertEqual(AccessoryModel.conjunctKind(sunset), "time")
        XCTAssertEqual(AccessoryModel.conjunctKind(clock), "time")
        XCTAssertEqual(AccessoryModel.conjunctKind(weekdayPredicate(2)), "weekdays")
        XCTAssertEqual(AccessoryModel.conjunctKind(NSPredicate(value: true)), "unknown")
    }

    /// The sun predicates HomeClaw writes use a key-path event (`sunset <= now()`), which
    /// the string-constant branch of the decoder missed; they decoded as `unknown`.
    func testSunPredicatesDecodeWithRelation() throws {
        for (raw, relation, expected) in [
            ("sunset", TimeCondition.Relation.after, ("after", "sunset")),
            ("sunset-30", .after, ("after", "sunset")),
            ("sunrise", .before, ("before", "sunrise")),
            ("sunrise+15", .before, ("before", "sunrise")),
        ] {
            let predicate = try XCTUnwrap(TimeCondition.parse(raw, relation: relation)?.predicate())
            let decoded = try XCTUnwrap(AccessoryModel.extractConditions(predicate, in: nil).first, raw)
            XCTAssertEqual(decoded["type"] as? String, "time", raw)
            XCTAssertEqual(decoded["relation"] as? String, expected.0, raw)
            XCTAssertEqual(decoded["event"] as? String, expected.1, raw)
        }
    }

    func testTopLevelConjunctsFlattensNestedAnds() throws {
        let after = try XCTUnwrap(TimeCondition.parse("sunset", relation: .after)?.predicate())
        let before = try XCTUnwrap(TimeCondition.parse("23:00", relation: .before)?.predicate())
        let nested = NSCompoundPredicate(andPredicateWithSubpredicates: [
            NSCompoundPredicate(andPredicateWithSubpredicates: [after, before]),
            weekdayPredicate(7),
        ])
        let conjuncts = AccessoryModel.topLevelConjuncts(nested)
        XCTAssertEqual(conjuncts.map(AccessoryModel.conjunctKind), ["time", "time", "weekdays"])
        XCTAssertEqual(AccessoryModel.topLevelConjuncts(nil).count, 0)
        // A single non-compound predicate is its own only conjunct.
        XCTAssertEqual(AccessoryModel.topLevelConjuncts(after).count, 1)
    }

    func testOvernightClockFactoryPredicatesDecodeAndKeepOpaqueOrOnEdit() throws {
        let later = try XCTUnwrap(TimeCondition.parse("21:00", relation: .after))
        let early = try XCTUnwrap(TimeCondition.parse("08:00", relation: .before))
        let predicates = TimeCondition.predicates([later, early])
        XCTAssertEqual(predicates.count, 1)
        let overnight = try XCTUnwrap(predicates.first as? NSCompoundPredicate)
        XCTAssertEqual(overnight.compoundPredicateType, .or)
        let window = try XCTUnwrap(AccessoryModel.overnightWindow(overnight))
        XCTAssertTrue(window.contains(minute: 22 * 60))
        XCTAssertTrue(window.contains(minute: 6 * 60))
        XCTAssertFalse(window.contains(minute: 12 * 60))
        XCTAssertEqual(window.contains(minute: 21 * 60), window.after.inclusive)
        XCTAssertEqual(window.contains(minute: 8 * 60), window.before.inclusive)

        // A weekday gate remains an AND on the local time of the event: both
        // halves of the OR window use the day of the fire, not the prior day.
        let weekday = weekdayPredicate(2)
        let opaque = NSCompoundPredicate(orPredicateWithSubpredicates: [weekday, overnight])
        let old = NSCompoundPredicate(andPredicateWithSubpredicates: [weekday, overnight, opaque])
        let decoded = AccessoryModel.extractConditions(old, in: nil)
        XCTAssertEqual(decoded.compactMap { $0["type"] as? String }, ["weekdays", "time_window", "unknown"])
        XCTAssertEqual(decoded[1]["time_after"] as? String, "21:00")
        XCTAssertEqual(decoded[1]["time_before"] as? String, "08:00")
        XCTAssertEqual(decoded[1]["operator"] as? String, "or")
        let retained = AccessoryModel.retainedConjuncts(AccessoryModel.topLevelConjuncts(old),
            replacingCharacteristic: false, replacingTime: true, replacingWeekdays: false)
        XCTAssertEqual(retained.count, 2)
        XCTAssertTrue(retained[0] === weekday)
        XCTAssertTrue(retained[1] === opaque)

        let daytime = try XCTUnwrap(TimeCondition.parse("07:00", relation: .after))
        XCTAssertEqual(TimeCondition.predicates([daytime, early]).count, 2)
        XCTAssertEqual(TimeCondition.predicates([daytime, early]).map(AccessoryModel.conjunctKind), ["time", "time"])
    }

    func testUnrelatedFunctionOrIsNotDecodedAsClockWindow() {
        func comparison(_ hour: Int, _ op: NSComparisonPredicate.Operator) -> NSPredicate {
            var dc = DateComponents()
            dc.hour = hour; dc.minute = 0
            return NSComparisonPredicate(
                leftExpression: NSExpression(forFunction: "sum:", arguments: [NSExpression(forConstantValue: [1, 2])]),
                rightExpression: NSExpression(forConstantValue: dc), modifier: .direct, type: op, options: [])
        }
        let unrelated = NSCompoundPredicate(orPredicateWithSubpredicates: [
            comparison(21, .greaterThanOrEqualTo), comparison(8, .lessThan),
        ])
        XCTAssertEqual(AccessoryModel.conjunctKind(unrelated), "unknown")
    }

    func testPredicateReadbackDetectsSameCountDriftAndAcceptsReorder() throws {
        let after = try XCTUnwrap(TimeCondition.parse("21:00", relation: .after)?.predicate())
        let before = try XCTUnwrap(TimeCondition.parse("08:00", relation: .before)?.predicate())
        let overnight = NSCompoundPredicate(orPredicateWithSubpredicates: [after, before])
        let reorderedOvernight = NSCompoundPredicate(orPredicateWithSubpredicates: [before, after])
        let daytime = try XCTUnwrap(TimeCondition.parse("07:00", relation: .after)?.predicate())
        let changedDaytime = try XCTUnwrap(TimeCondition.parse("09:00", relation: .after)?.predicate())
        let monday = weekdayPredicate(2), tuesday = weekdayPredicate(3)
        let opaque = NSCompoundPredicate(orPredicateWithSubpredicates: [monday, NSPredicate(value: false)])
        let changedOpaque = NSCompoundPredicate(orPredicateWithSubpredicates: [monday, NSPredicate(value: true)])
        let expected = [overnight, daytime, monday, opaque]
        XCTAssertTrue(AccessoryModel.conjunctsMatch(expected, [opaque, monday, daytime, reorderedOvernight]))
        XCTAssertFalse(AccessoryModel.conjunctsMatch(expected, [overnight, changedDaytime, monday, opaque]))
        XCTAssertFalse(AccessoryModel.conjunctsMatch(expected, [overnight, daytime, tuesday, opaque]))
        XCTAssertFalse(AccessoryModel.conjunctsMatch(expected, [overnight, daytime, monday, changedOpaque]))
        XCTAssertFalse(AccessoryModel.conjunctsMatch(expected, [overnight, daytime, monday, monday]))
        func humidity(_ value: Int) -> NSPredicate {
            NSComparisonPredicate(leftExpression: NSExpression(forKeyPath: "humidity"),
                rightExpression: NSExpression(forConstantValue: value),
                modifier: .direct, type: .equalTo, options: [])
        }
        XCTAssertFalse(AccessoryModel.conjunctsMatch([overnight, humidity(45)],
                                                       [reorderedOvernight, humidity(46)]))
    }

    func testWeekdaySetSortsDeduplicatesAndDropsInvalid() {
        func components(_ weekday: Int?) -> DateComponents {
            var dc = DateComponents()
            dc.weekday = weekday
            return dc
        }
        XCTAssertEqual(HomeKitManager.weekdaySet([components(7), components(2), components(2), components(9), components(nil)]), [2, 7])
        XCTAssertEqual(HomeKitManager.weekdaySet(nil), [])
    }

    func testBareEventSummaryStripsSuffixes() {
        XCTAssertEqual(HomeKitManager.bareEventSummary("at sunset-30m (off after 5m) (+2 conditions)"), "at sunset-30m")
        XCTAssertEqual(HomeKitManager.bareEventSummary("Hall Sensor motion_detected = true (+1 condition)"), "Hall Sensor motion_detected = true")
        XCTAssertEqual(HomeKitManager.bareEventSummary("at 03:17"), "at 03:17")
    }

    // MARK: - Demo contract

    private func makeButtonAutomation() throws -> String {
        let created = try XCTUnwrap(DemoFixtures.createAutomation(
            name: "Hall Button", accessoryID: DemoFixtures.accessories[0].id, triggerType: "button",
            pressType: "single", serviceIndex: nil, characteristic: nil, triggerValue: nil,
            sceneName: DemoFixtures.scenes[0].name, actions: nil, conditions: [], timeAfter: [], timeBefore: [],
            weekdays: [], weekdaysAutoFilled: false, durationSeconds: nil, dryRun: false))
        return try XCTUnwrap(created["id"] as? String)
    }

    func testDemoEditKeepsIDAndChangesOnlyGivenFields() throws {
        let id = try makeButtonAutomation()
        let result = try XCTUnwrap(DemoFixtures.editAutomation(
            id: id, newName: "Hall at dusk", time: "sunset", weekdays: nil, conditions: nil, timeEchoes: nil,
            durationSeconds: 300, clearDuration: false, dryRun: false))

        XCTAssertEqual(result["id"] as? String, id)
        XCTAssertEqual(Set(result["changes"] as? [String] ?? []), ["events", "weekdays", "duration", "name"])
        let planned = try XCTUnwrap(result["planned"] as? [String: Any])
        XCTAssertEqual(planned["weekdays"] as? [Int], [1, 2, 3, 4, 5, 6, 7], "a time trigger without --days gets every day auto-filled")
        XCTAssertEqual(planned["weekdays_auto_filled"] as? Bool, true)
        XCTAssertEqual(result["verified"] as? Bool, true)

        let stored = try XCTUnwrap(DemoFixtures.automations.first { $0.id == id })
        XCTAssertEqual(stored.name, "Hall at dusk")
        XCTAssertEqual(stored.triggerType, "time")
        XCTAssertEqual(stored.time, "sunset")
        XCTAssertNil(stored.accessoryName)
        XCTAssertEqual(stored.durationSeconds, 300)
        XCTAssertEqual(stored.sceneName, DemoFixtures.scenes[0].name, "edit leaves the attached scene alone")
    }

    func testDemoDryRunDoesNotMutate() throws {
        let id = try makeButtonAutomation()
        let result = try XCTUnwrap(DemoFixtures.editAutomation(
            id: id, newName: "Renamed", time: nil, weekdays: [2, 3], conditions: nil, timeEchoes: nil,
            durationSeconds: nil, clearDuration: false, dryRun: true))
        XCTAssertEqual(result["dry_run"] as? Bool, true)
        XCTAssertNil(result["automation"])
        XCTAssertEqual(DemoFixtures.automations.first { $0.id == id }?.name, "Hall Button")
        XCTAssertEqual(DemoFixtures.automations.first { $0.id == id }?.weekdays, [])
    }

    func testDemoClearsWithEmptyValues() throws {
        let id = try makeButtonAutomation()
        _ = try DemoFixtures.editAutomation(
            id: id, newName: nil, time: nil, weekdays: [2], conditions: [["accessory": "Front Door", "property": "contact_state", "value": "0"]],
            timeEchoes: (after: ["sunset"], before: []), durationSeconds: 60, clearDuration: false, dryRun: false)
        let result = try XCTUnwrap(DemoFixtures.editAutomation(
            id: id, newName: nil, time: nil, weekdays: [], conditions: [], timeEchoes: (after: [], before: []),
            durationSeconds: nil, clearDuration: true, dryRun: false))

        let stored = try XCTUnwrap(DemoFixtures.automations.first { $0.id == id })
        XCTAssertTrue(stored.conditions.isEmpty)
        XCTAssertTrue(stored.timeAfter.isEmpty)
        XCTAssertEqual(stored.weekdays, [], "a button trigger without a time window is not auto-filled")
        XCTAssertNil(stored.durationSeconds)
        XCTAssertEqual(Set(result["changes"] as? [String] ?? []), ["predicate", "weekdays", "duration"])
    }

    func testDemoExistingOvernightScheduleIsPreservedOnlyForOvernightReplacement() throws {
        let created = try XCTUnwrap(DemoFixtures.createAutomation(
            name: "Overnight humidity", accessoryID: DemoFixtures.accessories[0].id, triggerType: "characteristic",
            pressType: nil, serviceIndex: nil, characteristic: "current_humidity", triggerValue: "45",
            sceneName: DemoFixtures.scenes[0].name, actions: nil, conditions: [],
            timeAfter: ["21:00"], timeBefore: ["08:00"],
            weekdays: [], weekdaysAutoFilled: false, durationSeconds: nil, dryRun: false))
        let id = try XCTUnwrap(created["id"] as? String)
        func edit(after: String, before: String) throws -> [String: Any] {
            try XCTUnwrap(DemoFixtures.editAutomation(
                id: id, newName: nil, time: nil, weekdays: nil, conditions: nil,
                timeEchoes: (after: [after], before: [before]),
                durationSeconds: nil, clearDuration: false, dryRun: false))
        }
        let overnight = try edit(after: "22:00", before: "07:00")
        XCTAssertEqual(overnight["changes"] as? [String], ["predicate"])
        XCTAssertEqual(DemoFixtures.automations.first { $0.id == id }?.weekdays, [])
        let overnightPlan = try XCTUnwrap(overnight["planned"] as? [String: Any])
        XCTAssertNil(overnightPlan["weekdays_auto_filled"])

        let daytime = try edit(after: "07:00", before: "19:00")
        XCTAssertEqual(daytime["changes"] as? [String], ["predicate", "weekdays"])
        XCTAssertEqual(DemoFixtures.automations.first { $0.id == id }?.weekdays, [1, 2, 3, 4, 5, 6, 7])
        let daytimePlan = try XCTUnwrap(daytime["planned"] as? [String: Any])
        XCTAssertEqual(daytimePlan["weekdays_auto_filled"] as? Bool, true)
        XCTAssertEqual(daytimePlan["weekdays"] as? [Int], [1, 2, 3, 4, 5, 6, 7])
    }

    func testDemoUnchangedAndUnknown() throws {
        let id = try makeButtonAutomation()
        let same = try XCTUnwrap(DemoFixtures.editAutomation(
            id: id, newName: "Hall Button", time: nil, weekdays: nil, conditions: nil, timeEchoes: nil,
            durationSeconds: nil, clearDuration: false, dryRun: false))
        XCTAssertEqual(same["unchanged"] as? Bool, true)
        XCTAssertNil(same["automation"])

        XCTAssertNil(try DemoFixtures.editAutomation(
            id: "no such automation", newName: "x", time: nil, weekdays: nil, conditions: nil, timeEchoes: nil,
            durationSeconds: nil, clearDuration: false, dryRun: false))
    }
}
