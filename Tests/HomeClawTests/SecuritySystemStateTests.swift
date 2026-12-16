import HomeKit
import XCTest
@testable import HomeClaw

final class SecuritySystemStateTests: XCTestCase {
    func testSecurityStateUUIDsRoundTripAndStayReadOnly() {
        let types = [
            (HMCharacteristicTypeCurrentSecuritySystemState, "00000066-0000-1000-8000-0026BB765291", "security_system_current_state"),
            (HMCharacteristicTypeTargetSecuritySystemState, "00000067-0000-1000-8000-0026BB765291", "security_system_target_state"),
        ]
        for (type, uuid, name) in types {
            XCTAssertEqual(type, uuid)
            XCTAssertEqual(CharacteristicMapper.name(for: type), name)
            XCTAssertEqual(CharacteristicMapper.characteristicType(forName: name), type)
            XCTAssertFalse(CharacteristicMapper.isWritable(type))
            XCTAssertTrue(CharacteristicMapper.isWebhookRelevant(name))
            // Cache warmup and accessory callbacks both use this filter before
            // subscribing to notifications or logging events.
            XCTAssertTrue(AccessoryModel.isInterestingState(name))
            XCTAssertEqual(CharacteristicMapper.formatValue(1, for: type), "1")
        }
    }

    @MainActor
    func testWritePathsRejectSecurityStatesEvenWhenHomeKitReportsWritable() throws {
        for type in [HMCharacteristicTypeCurrentSecuritySystemState, HMCharacteristicTypeTargetSecuritySystemState] {
            let property = CharacteristicMapper.name(for: type)
            XCTAssertNoThrow(try HomeKitManager.validateRowAccess(type: type, property: property, forWrite: false))
            XCTAssertThrowsError(try HomeKitManager.validateRowAccess(type: type, property: property, forWrite: true)) {
                XCTAssertEqual($0.localizedDescription, "Characteristic not writable: \(property)")
            }
            XCTAssertThrowsError(try HomeKitManager.validateControlWrite(type: type, property: type, writable: true)) {
                XCTAssertEqual($0.localizedDescription, "Characteristic not writable: \(type)")
            }
            for selector in [property, type.lowercased()] {
                XCTAssertNil(HomeKitManager.parseActionValue("1", property: selector))
            }
        }
        XCTAssertNoThrow(try HomeKitManager.validateControlWrite(
            type: HMCharacteristicTypePowerState, property: "power", writable: true))
        XCTAssertNotNil(HomeKitManager.parseActionValue("1", property: "power"))
    }

    @MainActor
    func testEventNormalizationUsesResolvedType() throws {
        XCTAssertEqual(try HomeKitManager.normalizedEventValue(" Away ", characteristicType: HMCharacteristicTypeTargetSecuritySystemState), "1")
        XCTAssertEqual(try HomeKitManager.normalizedEventValue("triggered", characteristicType: HMCharacteristicTypeCurrentSecuritySystemState), "4")
        XCTAssertThrowsError(try HomeKitManager.normalizedEventValue("triggered", characteristicType: HMCharacteristicTypeTargetSecuritySystemState))
        XCTAssertEqual(try HomeKitManager.normalizedEventValue("1", characteristicType: HMCharacteristicTypePowerState), "1")
    }

    func testNamedAndNumericStatesAreNumbers() throws {
        for property in ["security_system_current_state", "security_system_target_state"] {
            for (number, name) in ["stay", "away", "night", "disarmed", "triggered"].enumerated() {
                if property == "security_system_target_state" && number == 4 { continue }
                for raw in [String(number), name, "  " + name.uppercased() + "  "] {
                    let parsed = try XCTUnwrap(CharacteristicMapper.securityStateValue(raw, property: property))
                    XCTAssertEqual(parsed.intValue, number)
                    XCTAssertNotEqual(String(cString: parsed.objCType), "c", "States must never become boolean operands")
                }
            }
        }
    }

    func testInvalidStatesFailClosed() {
        for property in ["security_system_current_state", "security_system_target_state"] {
            for raw in ["-1", "5", "255", "1.5", "1.0", "true", "false", "on", "", "unknown", "NaN", "inf", "99999999999999999999999"] {
                XCTAssertNil(CharacteristicMapper.securityStateValue(raw, property: property), raw)
            }
        }
        for raw in ["4", "triggered", "TRIGGERED"] {
            XCTAssertNil(CharacteristicMapper.securityStateValue(raw, property: "security_system_target_state"))
        }
        XCTAssertNil(CharacteristicMapper.securityStateValue("away", property: "power"))
    }
}
