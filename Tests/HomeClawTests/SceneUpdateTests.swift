import CoreFoundation
import HomeKit
import XCTest
@testable import HomeClaw

final class SceneUpdateTests: XCTestCase {
    func testSocketSceneCommandsSelectReplacementOrMerge() {
        XCTAssertEqual(SocketServer.sceneUpdateReplacement(for: "update_scene"), true)
        XCTAssertEqual(SocketServer.sceneUpdateReplacement(for: "patch_scene"), false)
        XCTAssertNil(SocketServer.sceneUpdateReplacement(for: "import_scene"))
    }

    func testSocketSceneUpdateUsesNameOnlyWhenIDIsAbsent() {
        for invalid in [NSNull(), false, 42, "", " \n"] as [Any] {
            XCTAssertNil(SocketServer.sceneUpdateTarget(in: ["id": invalid, "name": "Evening"]))
        }
        let id = UUID().uuidString
        XCTAssertEqual(SocketServer.sceneUpdateTarget(in: ["id": "Evening", "name": "Other"]), "Evening")
        XCTAssertEqual(SocketServer.sceneUpdateTarget(in: ["id": id, "name": "Evening"]), id)
        XCTAssertEqual(SocketServer.sceneUpdateTarget(in: ["name": "Evening"]), "Evening")
        XCTAssertNil(SocketServer.sceneUpdateTarget(in: [:]))
        XCTAssertNil(SocketServer.sceneUpdateTarget(in: ["name": " "]))
    }

    @MainActor
    func testExistingSecurityActionCanRoundTripButCannotChange() throws {
        let type = HMCharacteristicTypeTargetSecuritySystemState
        let property = CharacteristicMapper.name(for: type)
        let original = NSNumber(value: 1)
        func resolve(_ value: String, existing: NSCopying?) throws -> NSCopying {
            try HomeKitManager.resolveActionValue(
                value, existing: existing, type: type, property: property,
                writable: true, format: HMCharacteristicMetadataFormatUInt8, validValues: nil,
                rowLabel: "Action 1", accessoryName: "Alarm"
            )
        }
        let unchanged = try XCTUnwrap(resolve("1", existing: original) as? NSNumber)
        XCTAssertTrue(unchanged === original)
        for existing in [original, nil] {
            XCTAssertThrowsError(try resolve("2", existing: existing)) { error in
                guard case HomeKitManager.ControlError.characteristicNotWritable = error else {
                    return XCTFail("Expected a not-writable error, got \(error)")
                }
            }
        }
    }

    @MainActor
    func testSceneImportRejectsWholeBatchWithUnsupportedHVACMode() throws {
        let valid = ["accessory": "Thermostat", "property": "target_heating_cooling", "value": "heat"]
        let invalid = ["accessory": "Heater", "property": "target_heater_cooler_state", "value": "off"]

        func prepare(_ rows: [[String: String]], maximum: Double? = nil) throws -> [String] {
            try HomeKitManager.prepareSceneImport(rows) { row, _, property, _ -> HomeKitManager.SceneImportTarget<String>? in
                let accessory = try XCTUnwrap(row["accessory"])
                return HomeKitManager.SceneImportTarget(
                    target: accessory, accessoryName: accessory,
                    type: try XCTUnwrap(CharacteristicMapper.characteristicType(forName: property)),
                    writable: true, format: HMCharacteristicMetadataFormatUInt8, validValues: nil,
                    maximum: maximum
                )
            }.actions.map(\.target)
        }

        XCTAssertEqual(try prepare([valid]), ["Thermostat"])
        XCTAssertThrowsError(try prepare([valid, invalid])) { error in
            XCTAssertTrue(error.localizedDescription.contains("Action 2"))
            XCTAssertTrue(error.localizedDescription.contains("unsupported HVAC value 'off'"))
        }

        for mode in ["auto", "3.0"] {
            let outOfRange = ["accessory": "Second Thermostat", "property": "target_heating_cooling", "value": mode]
            XCTAssertThrowsError(try prepare([valid, outOfRange], maximum: 2)) { error in
                XCTAssertTrue(error.localizedDescription.contains("Action 2"))
                XCTAssertTrue(error.localizedDescription.contains("unsupported HVAC value '\(mode)'"))
            }
        }
    }

    @MainActor
    func testSceneImportRejectsReadOnlyHVACCharacteristicForNamesAndNumbers() {
        let valid = ["accessory": "Heater", "property": "target_heater_cooler_state", "value": "heat"]
        for value in ["heating", "2"] {
            let readOnly = ["accessory": "Heater", "property": HMCharacteristicTypeCurrentHeaterCoolerState,
                            "value": value]
            XCTAssertThrowsError(try HomeKitManager.prepareSceneImport([valid, readOnly]) {
                _, offset, _, _ -> HomeKitManager.SceneImportTarget<String>? in
                HomeKitManager.SceneImportTarget(
                    target: "Heater", accessoryName: "Heater",
                    type: offset == 0 ? HMCharacteristicTypeTargetHeaterCoolerState : HMCharacteristicTypeCurrentHeaterCoolerState,
                    writable: offset == 0, format: HMCharacteristicMetadataFormatUInt8, validValues: nil
                )
            }, value) { error in
                guard case HomeKitManager.ControlError.characteristicNotWritable(let detail) = error else {
                    return XCTFail("Expected a not-writable error, got \(error)")
                }
                XCTAssertEqual(detail, "Action 2: current_heater_cooler_state on Heater")
            }
        }
    }

    @MainActor
    func testPreviewWhileSceneWriteIsSuspended() async throws {
        let updates = HomeKitManager.SceneUpdates()
        let sceneID = UUID()
        let (started, signalStarted) = AsyncStream<Void>.makeStream()
        let (resume, resumeWrite) = AsyncStream<Void>.makeStream()
        var sceneValue = 1
        let write = Task { @MainActor in
            defer { signalStarted.finish() }
            return try await updates.run(id: sceneID, name: "Scene", dryRun: false) { _ in
                XCTFail("A write should never preview")
                return sceneValue
            } write: {
                signalStarted.finish()
                for await _ in resume {}
                sceneValue = 2
                return sceneValue
            }
        }
        defer { resumeWrite.finish() }
        for await _ in started {}
        let preview = try await updates.run(id: sceneID, name: "Scene", dryRun: true) { warning in
            XCTAssertTrue(warning?.contains("partially applied") == true)
            return sceneValue
        } write: {
            XCTFail("A preview should never write")
            return sceneValue
        }
        XCTAssertEqual(preview, 1)
        XCTAssertEqual(sceneValue, 1)

        do {
            _ = try await updates.run(id: sceneID, name: "Scene", dryRun: false) { _ in
                XCTFail("A competing write should never preview")
                return sceneValue
            } write: {
                XCTFail("A competing write should never reach the scene")
                return sceneValue
            }
            XCTFail("Expected a competing write to be rejected")
        } catch HomeKitManager.ControlError.writeFailed(let details) {
            XCTAssertTrue(details.contains("already in progress"))
        }

        resumeWrite.finish()
        let written = try await write.value
        XCTAssertEqual(written, 2)
        let after = try await updates.run(id: sceneID, name: "Scene", dryRun: true) { warning in
            XCTAssertNil(warning)
            return sceneValue
        } write: {
            XCTFail("A preview should never write")
            return sceneValue
        }
        XCTAssertEqual(after, 2)
    }

    @MainActor
    func testDemoLockReadUsesDiscoveredServiceAndOnlyAttestsCurrentState() throws {
        let accessory = try XCTUnwrap(DemoFixtures.accessories.first { $0.category == "lock" })
        let id = try XCTUnwrap(UUID(uuidString: accessory.id))
        let homeID = try XCTUnwrap(UUID(uuidString: DemoFixtures.homeID))
        let detail = try XCTUnwrap(DemoFixtures.accessoryDetail(id: accessory.id, refresh: false))
        let services = try XCTUnwrap(detail["services"] as? [[String: Any]])
        let serviceID = try XCTUnwrap((services.first?["id"] as? String).flatMap(UUID.init(uuidString:)))
        let lockState = try XCTUnwrap(DemoFixtures.getLockState(id: id, homeID: homeID, serviceID: serviceID))
        XCTAssertEqual(lockState["refreshed"] as? Bool, true)
        XCTAssertEqual(lockState["demo"] as? Bool, true)
        XCTAssertEqual(lockState["read_attempted"] as? Int, 1)
        let resultServices = try XCTUnwrap(lockState["services"] as? [[String: Any]])
        let rows = try XCTUnwrap(resultServices.first?["characteristics"] as? [[String: Any]])
        XCTAssertEqual(rows.first { $0["name"] as? String == "lock_current_state" }?["value_source"] as? String, "live_read")
        XCTAssertEqual(rows.first { $0["name"] as? String == "lock_target_state" }?["value_source"] as? String, "last_known")
        XCTAssertThrowsError(try DemoFixtures.getLockState(id: id, homeID: homeID, serviceID: UUID()))
    }

    @MainActor
    func testStringActionValuesRoundTripVerbatim() {
        let effectType = "A18E6902-CFA1-4D37-A10F-0071CEEEEEBD"
        for value in ["Relaxing", "  Glimmer  ", "ON", "1", "", "85%"] {
            let parsed = HomeKitManager.parseActionValue(
                value, property: effectType, format: HMCharacteristicMetadataFormatString)
            XCTAssertEqual(parsed as? NSString, value as NSString)
        }
    }

    @MainActor
    func testNumericActionValuesAcceptLegacyBooleanWordsAcrossSceneAndAutomationWrites() throws {
        // Inline automation actions and scene updates resolve the canonical name.
        // Scene imports may pass either the name or the characteristic type UUID.
        let actionProperties = [
            "inline automation": "active",
            "scene import": HMCharacteristicTypeActive,
            "scene update": "active",
        ]
        for (path, property) in actionProperties {
            for (word, expected) in [("ON", 1), ("off", 0), ("true", 1), (" FALSE ", 0), ("1", 1), ("0", 0)] {
                let value = HomeKitManager.parseActionValue(
                    word, property: property, format: HMCharacteristicMetadataFormatUInt8)
                let number = try XCTUnwrap(value as? NSNumber, "\(path): \(word)")
                XCTAssertEqual(number.intValue, expected, "\(path): \(word)")
                XCTAssertNotEqual(CFGetTypeID(number), CFBooleanGetTypeID(), "\(path): \(word)")
            }
        }
    }

    @MainActor
    func testBooleanWordsAreRejectedForNonBinaryNumericActions() {
        let cases = [
            ("brightness", "ON"),
            ("target_position", "OFF"),
            ("lock_target_state", "OFF"),
        ]
        for (property, value) in cases {
            // Conditions use the same parser without metadata.
            XCTAssertNil(HomeKitManager.parseActionValue(value, property: property), property)
            XCTAssertNil(HomeKitManager.parseActionValue(
                value, property: property, format: HMCharacteristicMetadataFormatUInt8), property)
        }
        XCTAssertEqual(HomeKitManager.parseActionValue(
            "ON", property: "active", format: HMCharacteristicMetadataFormatUInt8) as? NSNumber, 1)
    }

    @MainActor
    func testNumericBooleanWordsRequireBinaryEnumMetadataForUnknownProperties() {
        let format = HMCharacteristicMetadataFormatUInt8
        XCTAssertEqual(HomeKitManager.parseActionValue(
            "TRUE", property: "vendor_enum", format: format, validValues: [0, 1]) as? NSNumber, 1)
        XCTAssertNil(HomeKitManager.parseActionValue(
            "FALSE", property: "vendor_enum", format: format, validValues: [0, 1, 2]))
        XCTAssertNil(HomeKitManager.parseActionValue(
            "OFF", property: HMCharacteristicTypeTargetLockMechanismState, format: format, validValues: [0, 1]))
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

        for seeded in DemoFixtures.scenes {
            XCTAssertEqual(seeded.detailDict()["action_count"] as? Int, seeded.actions.count)
        }
        let sceneID = try XCTUnwrap(DemoFixtures.importScene(
            name: "Update regression", actions: [], dryRun: false)["id"] as? String)
        let brightness = ["accessory": "Floor Lamp", "property": "brightness", "value": "25"]
        let hue = ["accessory": "TV Light Strip", "property": "hue", "value": "120"]
        func update(_ rows: [[String: String]], dryRun: Bool = false) throws -> [String: Any]? {
            try DemoFixtures.updateScene(id: sceneID, home: nil, actions: rows, dryRun: dryRun, replace: false)
        }
        func currentActions() -> [[String: String]]? {
            let detail = DemoFixtures.getScene(id: sceneID)
            let actions = detail?["actions"] as? [[String: String]]
            XCTAssertEqual(detail?["action_count"] as? Int, actions?.count)
            return actions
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

        XCTAssertThrowsError(try DemoFixtures.updateScene(
            id: sceneID, home: nil, actions: [change, mismatch], dryRun: false, replace: true))
        XCTAssertEqual(currentActions(), after)

        _ = try DemoFixtures.updateScene(id: sceneID, home: nil, actions: [], dryRun: false, replace: true)
        XCTAssertEqual(currentActions(), [])
    }

    @MainActor
    func testDemoImportStoresActionsForLaterUpdates() throws {
        let originalScenes = DemoFixtures.scenes
        defer { DemoFixtures.scenes = originalScenes }
        let initial = ["accessory": "Floor Lamp", "property": "brightness", "value": "25"]
        let imported = DemoFixtures.importScene(name: "Imported", actions: [initial], dryRun: false)
        let sceneID = try XCTUnwrap(imported["id"] as? String)
        let added = ["accessory": "TV Light Strip", "property": "hue", "value": "120"]
        _ = try DemoFixtures.updateScene(id: sceneID, home: nil, actions: [added], dryRun: false, replace: false)
        let detail = try XCTUnwrap(DemoFixtures.getScene(id: sceneID))
        let actions = try XCTUnwrap(detail["actions"] as? [[String: String]])
        XCTAssertEqual(actions.map { $0["value"] }, ["25", "120"])
        XCTAssertEqual(detail["action_count"] as? Int, 2)
    }
}
