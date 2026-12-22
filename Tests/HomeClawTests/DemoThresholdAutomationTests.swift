import Foundation
import XCTest
@testable import HomeClaw

/// Demo mode is the only create path reachable without a live HomeKit store, and its output is
/// what an agent sees when it previews a threshold trigger.
///
/// Scope: these call `DemoFixtures` directly, which stores what it is handed — a demo create's
/// normalisation and validation happen one layer up, in `HomeKitManager.demoThresholdBounds`
/// (tested below, since it is a static function that takes no live store). The manager's demo
/// branch that wires the two together is pinned by
/// `scripts/check-threshold-trigger-create.mjs`: reaching it from a test would mean flipping
/// `HomeKitManager.isDemoMode`, a `static let` read from the process environment, which would
/// make every other test in the suite order-dependent.
@MainActor
final class DemoThresholdAutomationTests: XCTestCase {
    private func create(
        characteristic: String = "current_light_level",
        triggerType: String = "threshold",
        triggerValue: String? = nil,
        thresholdMin: String? = nil,
        thresholdMax: String? = nil,
        dryRun: Bool = false
    ) throws -> [String: Any] {
        try XCTUnwrap(DemoFixtures.createAutomation(
            name: "Guest bath at dusk",
            accessoryID: DemoFixtures.accessories[0].id,
            triggerType: triggerType,
            pressType: nil,
            serviceIndex: nil,
            characteristic: characteristic,
            triggerValue: triggerValue,
            thresholdMin: thresholdMin,
            thresholdMax: thresholdMax,
            sceneName: DemoFixtures.scenes[0].name,
            actions: nil,
            conditions: [],
            timeAfter: [],
            timeBefore: [],
            weekdays: [],
            weekdaysAutoFilled: false,
            durationSeconds: nil,
            dryRun: dryRun
        ))
    }

    /// Delete a demo automation this test created. The demo store is static and shared with
    /// every other test in the process, so a created automation must not outlive its test.
    private func remove(_ id: String) throws {
        _ = try DemoFixtures.deleteAutomation(id: id, dryRun: false)
    }

    private func thresholdEvent(id: String) throws -> [String: Any] {
        let detail = try XCTUnwrap(DemoFixtures.getAutomation(id: id))
        let events = try XCTUnwrap(detail["events"] as? [[String: Any]])
        return try XCTUnwrap(events.first { $0["type"] as? String == "threshold" })
    }

    func testTemperatureEventsExposeNativeNumbers() throws {
        let threshold = try create(characteristic: "current_temperature", thresholdMin: "19.5", thresholdMax: "22.25")
        let thresholdID = try XCTUnwrap(threshold["id"] as? String)
        defer { try? remove(thresholdID) }
        let range = try thresholdEvent(id: thresholdID)
        XCTAssertEqual(range["min"] as? Double, 19.5)
        XCTAssertEqual(range["max"] as? Double, 22.25)

        let equality = try create(
            characteristic: "target_temperature", triggerType: "characteristic", triggerValue: "21.5"
        )
        let equalityID = try XCTUnwrap(equality["id"] as? String)
        defer { try? remove(equalityID) }
        let detail = try XCTUnwrap(DemoFixtures.getAutomation(id: equalityID))
        let events = try XCTUnwrap(detail["events"] as? [[String: Any]])
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(event["trigger_value"] as? Double, 21.5)
        XCTAssertEqual(event["trigger_value_display"] as? String, HomeClawConfig.shared.formatTemperature(21.5))
        XCTAssertEqual(event["press_type"] as? String, "target_temperature = 21.5")
    }

    func testDemoCreateEchoesNativeBounds() throws {
        let result = try create(thresholdMax: "20")
        defer { try? remove(try XCTUnwrap(result["id"] as? String)) }
        XCTAssertEqual(result["trigger_type"] as? String, "threshold")
        XCTAssertEqual(result["characteristic"] as? String, "current_light_level")
        XCTAssertEqual(result["threshold_max"] as? String, "20")
        XCTAssertNil(result["threshold_min"])
        // The live create result has no summary field; demo output must not invent one a
        // caller could then depend on.
        XCTAssertNil(result["event_summary"])
    }

    func testDemoCreateKeepsBothBounds() throws {
        let result = try create(thresholdMin: "20", thresholdMax: "100")
        defer { try? remove(try XCTUnwrap(result["id"] as? String)) }
        XCTAssertEqual(result["threshold_min"] as? String, "20")
        XCTAssertEqual(result["threshold_max"] as? String, "100")
    }

    func testRetargetingToATimeTriggerClearsThresholdBounds() throws {
        let created = try create(thresholdMin: "20", thresholdMax: "100")
        let id = try XCTUnwrap(created["id"] as? String)
        defer { try? remove(id) }
        // Assert on the stored record, not the rendered detail: the detail only emits
        // `threshold_min`/`threshold_max` for a threshold trigger, so a rendering assertion
        // would pass whether or not the fields were cleared.
        _ = try thresholdEvent(id: id)
        let stored = try XCTUnwrap(DemoFixtures.automations.first { $0.id == id })
        XCTAssertEqual(stored.thresholdMin, "20")
        XCTAssertEqual(stored.thresholdMax, "100")

        _ = try DemoFixtures.editAutomation(
            id: id, newName: nil, time: "07:30", weekdays: nil, conditions: nil,
            timeEchoes: nil, durationSeconds: nil, clearDuration: false, dryRun: false
        )
        // A clock trigger has no characteristic event, so a stale range would describe an event
        // that no longer exists.
        let retargeted = try XCTUnwrap(DemoFixtures.automations.first { $0.id == id })
        XCTAssertEqual(retargeted.triggerType, "time")
        XCTAssertNil(retargeted.thresholdMin)
        XCTAssertNil(retargeted.thresholdMax)
        // And the rendering agrees.
        let detail = try XCTUnwrap(DemoFixtures.getAutomation(id: id))
        XCTAssertNil(detail["threshold_min"])
        XCTAssertNil(detail["threshold_max"])
    }

    func testDemoBoundsAreNormalisedAndRefused() throws {
        // What the manager's demo branch runs before handing the bounds to DemoFixtures:
        // `20.0` is echoed as `20`, and a non-numeric or inverted range is refused rather than
        // written as a dead threshold.
        let normalised = try HomeKitManager.demoThresholdBounds(min: "20.0", max: "2e1", label: "battery_level")
        XCTAssertEqual(normalised.min, "20")
        XCTAssertEqual(normalised.max, "20")
        XCTAssertThrowsError(try HomeKitManager.demoThresholdBounds(min: "warm", max: nil, label: "battery_level"))
        XCTAssertThrowsError(try HomeKitManager.demoThresholdBounds(min: "30", max: "20", label: "battery_level"))
    }

    func testDryRunWritesNothingAndReportsTheSameShape() throws {
        let before = DemoFixtures.automations.count
        let preview = try create(thresholdMax: "20", dryRun: true)
        // A dry run must not create the automation it describes.
        XCTAssertEqual(DemoFixtures.automations.count, before)
        let created = try create(thresholdMax: "20")
        defer { try? remove(try XCTUnwrap(created["id"] as? String)) }
        // Same keys and same rendered bound, since the success path reuses the preview shape.
        XCTAssertEqual(Set(preview.keys), Set(created.keys))
        XCTAssertEqual(preview["trigger_type"] as? String, created["trigger_type"] as? String)
        XCTAssertEqual(preview["threshold_max"] as? String, created["threshold_max"] as? String)
        XCTAssertEqual(preview["threshold_min"] as? String, created["threshold_min"] as? String)
        // Both must agree on presence, not just on absence: comparing two nils would pass.
        XCTAssertEqual(preview["event_summary"] != nil, created["event_summary"] != nil)
    }

    func testDemoReadBackSummarisesTheRangeAlone() throws {
        // `automations get` reports the range as the summary because the characteristic has
        // its own field; demo mode must not prefix the characteristic name into it.
        let created = try create(thresholdMax: "20")
        let id = try XCTUnwrap(created["id"] as? String)
        defer { try? remove(id) }
        let event = try thresholdEvent(id: id)

        XCTAssertEqual(event["summary"] as? String, "≤ 20")
        XCTAssertEqual(event["trigger_type"] as? String, "threshold")
        XCTAssertEqual(event["characteristic"] as? String, "current_light_level")
        XCTAssertEqual(event["max"] as? String, "20")
        XCTAssertNil(event["min"])
    }

    func testDemoReadBackRendersBothBounds() throws {
        let created = try create(thresholdMin: "20", thresholdMax: "100")
        let id = try XCTUnwrap(created["id"] as? String)
        defer { try? remove(id) }
        XCTAssertEqual(try thresholdEvent(id: id)["summary"] as? String, "between 20 and 100")
    }
}
