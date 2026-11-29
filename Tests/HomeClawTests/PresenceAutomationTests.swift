import HomeKit
import XCTest
@testable import HomeClaw

/// `automations create-presence`: the PresenceSpec vocabulary and its HomeKit
/// mapping, the shared socket argument parser, the error rewrite for location and
/// permission failures, and the demo-mode contract the manager mirrors. Creating a
/// real presence trigger needs a live home, so the write path is not covered here
/// (see docs/TEST_PLAN.md).
@MainActor
final class PresenceAutomationTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        DemoFixtures.resetState()
    }

    override func tearDown() async throws {
        DemoFixtures.resetState()
        try await super.tearDown()
    }

    func testEventsMapToHomeKitTypes() throws {
        let cases: [(String, HMPresenceEventType)] = [
            ("arrives", .everyEntry), ("anyone-arrives", .everyEntry), ("every_entry", .everyEntry),
            ("leaves", .everyExit), ("anyone_leaves", .everyExit), ("every-exit", .everyExit),
            ("first_arrives", .firstEntry), ("First-Entry", .firstEntry),
            ("last_leaves", .lastExit), ("last exit", .lastExit),
        ]
        for (raw, expected) in cases {
            let spec = try PresenceSpec.parse(event: raw, users: nil)
            XCTAssertEqual(spec.makeEvent().presenceEventType, expected, raw)
            XCTAssertEqual(spec.makeEvent().presenceUserType, .homeUsers, "\(raw) defaults to home users")
        }
    }

    func testUsersMapToHomeKitTypes() throws {
        XCTAssertEqual(try PresenceSpec.parse(event: "arrives", users: "home").users.presenceUserType, .homeUsers)
        XCTAssertEqual(try PresenceSpec.parse(event: "arrives", users: "").users, .home)
        XCTAssertEqual(try PresenceSpec.parse(event: "arrives", users: "current").users.presenceUserType, .currentUser)
        XCTAssertEqual(try PresenceSpec.parse(event: "leaves", users: "current_user").users, .current)
    }

    func testInvalidInputIsRejected() {
        XCTAssertThrowsError(try PresenceSpec.parse(event: "", users: nil))
        XCTAssertThrowsError(try PresenceSpec.parse(event: "enters", users: nil))
        XCTAssertThrowsError(try PresenceSpec.parse(event: "arrives", users: "guests"))
        XCTAssertThrowsError(try PresenceSpec.parse(event: "first_arrives", users: "current"))
        XCTAssertThrowsError(try PresenceSpec.parse(event: "last_leaves", users: "current"))
        XCTAssertThrowsError(try PresenceSpec.parse(event: "anyone_arrives", users: "current"))
    }

    func testSummaryMatchesListRendering() throws {
        XCTAssertEqual(try PresenceSpec.parse(event: "arrives", users: nil).summary, "when anyone arrives")
        XCTAssertEqual(try PresenceSpec.parse(event: "last_leaves", users: nil).summary, "when the last person leaves")
        XCTAssertEqual(try PresenceSpec.parse(event: "arrives", users: "current").summary, "when I arrive")
    }

    func testLocationAndPermissionErrorsAreRewritten() {
        for code in [HMError.Code.locationForHomeDisabled, .notAuthorizedForLocationServices, .insufficientPrivileges, .homeAccessNotAuthorized] {
            let original = NSError(domain: HMErrorDomain, code: code.rawValue)
            let mapped = PresenceSpec.describeTriggerError(original)
            guard case HomeKitManager.ControlError.writeFailed(let message)? = mapped as? HomeKitManager.ControlError else {
                return XCTFail("code \(code.rawValue) was not rewritten")
            }
            XCTAssertTrue(message.contains("presence") || message.contains("HomeKit access"), message)
        }
        let unrelated = NSError(domain: HMErrorDomain, code: HMError.Code.accessoryNotReachable.rawValue)
        XCTAssertTrue((PresenceSpec.describeTriggerError(unrelated) as NSError) === unrelated)
        let foreign = NSError(domain: NSCocoaErrorDomain, code: HMError.Code.locationForHomeDisabled.rawValue)
        XCTAssertTrue((PresenceSpec.describeTriggerError(foreign) as NSError) === foreign)
    }

    func testSharedSocketParserAcceptsAndRejects() throws {
        let parsed = try SocketServer.parseStandaloneCreateArgs([
            "actions": [["accessory": "Vacation Water Mode", "property": "power", "value": "false"]],
            "conditions": [["accessory": "Vacation Water Mode", "property": "power", "value": "true"]],
            "time_after": ["sunset"],
            "duration_seconds": "600",
        ])
        XCTAssertNil(parsed.sceneID)
        XCTAssertEqual(parsed.actions?.count, 1)
        XCTAssertEqual(parsed.conditions.first?["value"], "true")
        XCTAssertEqual(parsed.timeConditions.count, 1)
        XCTAssertEqual(parsed.durationSeconds, 600)

        XCTAssertThrowsError(try SocketServer.parseStandaloneCreateArgs([:]), "needs scene_id or actions")
        XCTAssertThrowsError(try SocketServer.parseStandaloneCreateArgs(["scene_id": "S", "duration_seconds": true]))
        XCTAssertThrowsError(try SocketServer.parseStandaloneCreateArgs(["scene_id": "S", "time_before": ["6:30"]]))
        // Greptile #206: non-array predicates are refused, never dropped.
        XCTAssertThrowsError(try SocketServer.parseStandaloneCreateArgs(["scene_id": "S", "time_after": "sunset"]))
        XCTAssertThrowsError(try SocketServer.parseStandaloneCreateArgs(["scene_id": "S", "weekdays": "mon"]))
        XCTAssertThrowsError(try SocketServer.parseStandaloneCreateArgs(["scene_id": "S", "conditions": ["accessory": "A"]]))
    }

    func testDemoCreateEchoesPresenceFieldsAndDryRunDoesNotStore() throws {
        let spec = try PresenceSpec.parse(event: "arrives", users: nil)
        let preview = DemoFixtures.createPresenceAutomation(
            name: "Welcome Home", presence: spec, sceneName: nil,
            actions: [["accessory": "Vacation Water Mode", "characteristic": "power", "value": "false"]],
            conditions: [["accessory": "Vacation Water Mode", "property": "power", "value": "true", "operator": "=="]],
            timeAfter: [], timeBefore: [], weekdays: [], weekdaysAutoFilled: false,
            durationSeconds: nil, dryRun: true)
        XCTAssertEqual(preview["trigger_type"] as? String, "presence")
        XCTAssertEqual(preview["presence_event"] as? String, "arrives")
        XCTAssertEqual(preview["presence_users"] as? String, "home")
        XCTAssertEqual(preview["event_summary"] as? String, "when anyone arrives")
        XCTAssertEqual(preview["dry_run"] as? Bool, true)
        XCTAssertTrue(DemoFixtures.automations.isEmpty, "dry run stores nothing")

        _ = DemoFixtures.createPresenceAutomation(
            name: "Welcome Home", presence: spec, sceneName: DemoFixtures.scenes[0].name, actions: nil,
            conditions: [], timeAfter: [], timeBefore: [], weekdays: [], weekdaysAutoFilled: false,
            durationSeconds: nil, dryRun: false)
        let stored = try XCTUnwrap(DemoFixtures.automations.first)
        XCTAssertEqual(stored.summaryDict()["trigger_type"] as? String, "presence")
        XCTAssertEqual(stored.summaryDict()["event_summary"] as? String, "when anyone arrives")
    }
}
