import HomeKit
import XCTest
@testable import HomeClaw

final class SceneUpdateTests: XCTestCase {
    @MainActor
    func testStringActionValuesRoundTripVerbatim() {
        let effectType = "A18E6902-CFA1-4D37-A10F-0071CEEEEEBD"
        for value in ["Relaxing", "  Glimmer  ", "ON", "1", "", "85%"] {
            let parsed = HomeKitManager.parseActionValue(
                value, property: effectType, format: HMCharacteristicMetadataFormatString)
            XCTAssertEqual(parsed as? NSString, value as NSString)
        }
    }

    func testPartialServiceMatchRequiresAnExplicitSelector() {
        let candidates = [
            HomeKitManager.ServiceDescriptor(name: "Left", type: HMServiceTypeSwitch, id: "left", index: 1),
            HomeKitManager.ServiceDescriptor(name: "Right", type: HMServiceTypeSwitch, id: "right", index: 2),
        ]
        let result = HomeKitManager.resolveRowAmbiguity(
            candidates, hasSelector: false, rowLabel: "Action 2", accessoryName: "Relay",
            property: "power", requireExact: true)
        guard case .fail(let message) = result else { return XCTFail("Ambiguous targets must be rejected") }
        XCTAssertTrue(message.contains("Action 2"))
        XCTAssertTrue(message.contains("service_id"))
    }

    @MainActor
    func testDemoUpdatePreservesOmittedActionsAndRejectsPartialBatch() throws {
        let originalScenes = DemoFixtures.scenes
        defer { DemoFixtures.scenes = originalScenes }

        let scene = try XCTUnwrap(DemoFixtures.scenes.first)
        let brightness = ["accessory": "Floor Lamp", "property": "brightness", "value": "25"]
        let hue = ["accessory": "TV Light Strip", "property": "hue", "value": "120"]
        func update(_ rows: [[String: String]], dryRun: Bool = false) throws -> [String: Any]? {
            try DemoFixtures.updateScene(id: scene.id, home: nil, actions: rows, dryRun: dryRun, replace: false)
        }
        func currentActions() -> [[String: String]]? {
            DemoFixtures.getScene(id: scene.id)?["actions"] as? [[String: String]]
        }

        _ = try update([brightness, hue])
        let before = try XCTUnwrap(currentActions())
        XCTAssertEqual(before.map { $0["value"] }, ["25", "120"])

        let change = brightness.merging(["value": "75"]) { _, new in new }
        let mismatch = ["accessory": "TV Light Strip", "property": "missing", "value": "0"]
        for dryRun in [true, false] {
            XCTAssertThrowsError(try update([change, mismatch], dryRun: dryRun))
            XCTAssertEqual(currentActions(), before)
        }

        _ = try update([change], dryRun: true)
        XCTAssertEqual(currentActions(), before)
        _ = try update([change])
        let after = try XCTUnwrap(currentActions())
        XCTAssertEqual(after.map { $0["value"] }, ["75", "120"])
        XCTAssertEqual(after.last, before.last)
    }

}
