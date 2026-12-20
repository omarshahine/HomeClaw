import HomeKit
import XCTest
@testable import HomeClaw

/// Heater cooler services (Matter thermostats such as the Eve Thermo appear as one in HomeKit):
/// their characteristics get names, values and write access like a thermostat's.
final class HeaterCoolerMappingTests: XCTestCase {
    func testCharacteristicsHaveNames() {
        XCTAssertEqual(CharacteristicMapper.name(for: HMCharacteristicTypeCurrentHeaterCoolerState), "current_heater_cooler_state")
        XCTAssertEqual(CharacteristicMapper.name(for: HMCharacteristicTypeTargetHeaterCoolerState), "target_heater_cooler_state")
        XCTAssertEqual(CharacteristicMapper.name(for: HMCharacteristicTypeHeatingThreshold), "heating_threshold")
        XCTAssertEqual(CharacteristicMapper.name(for: HMCharacteristicTypeCoolingThreshold), "cooling_threshold")
        XCTAssertEqual(CharacteristicMapper.characteristicType(forName: "heating_threshold"), HMCharacteristicTypeHeatingThreshold)
    }

    func testThresholdsAndTargetModeAreWritableButCurrentStateIsNot() {
        XCTAssertTrue(CharacteristicMapper.isWritable(HMCharacteristicTypeHeatingThreshold))
        XCTAssertTrue(CharacteristicMapper.isWritable(HMCharacteristicTypeCoolingThreshold))
        XCTAssertTrue(CharacteristicMapper.isWritable(HMCharacteristicTypeTargetHeaterCoolerState))
        XCTAssertFalse(CharacteristicMapper.isWritable(HMCharacteristicTypeCurrentHeaterCoolerState))
    }

    func testStatesAreReportedByName() {
        XCTAssertEqual(CharacteristicMapper.formatValue(0, for: HMCharacteristicTypeCurrentHeaterCoolerState), "inactive")
        XCTAssertEqual(CharacteristicMapper.formatValue(1, for: HMCharacteristicTypeCurrentHeaterCoolerState), "idle")
        XCTAssertEqual(CharacteristicMapper.formatValue(2, for: HMCharacteristicTypeCurrentHeaterCoolerState), "heating")
        XCTAssertEqual(CharacteristicMapper.formatValue(3, for: HMCharacteristicTypeCurrentHeaterCoolerState), "cooling")
        XCTAssertEqual(CharacteristicMapper.formatValue(0, for: HMCharacteristicTypeTargetHeaterCoolerState), "auto")
        XCTAssertEqual(CharacteristicMapper.formatValue(1, for: HMCharacteristicTypeTargetHeaterCoolerState), "heat")
        XCTAssertEqual(CharacteristicMapper.formatValue(2, for: HMCharacteristicTypeTargetHeaterCoolerState), "cool")
    }

    func testThresholdsAreFormattedAsTemperatures() {
        XCTAssertEqual(
            CharacteristicMapper.formatValue(21.5, for: HMCharacteristicTypeHeatingThreshold),
            HomeClawConfig.shared.formatTemperature(21.5)
        )
        XCTAssertEqual(
            CharacteristicMapper.formatValue(NSNumber(value: 25.0), for: HMCharacteristicTypeCoolingThreshold),
            HomeClawConfig.shared.formatTemperature(25.0)
        )
    }

    /// A thermostat's "auto" is 3; a heater cooler's is 0.
    func testTargetModeNamesUseTheHeaterCoolerNumbering() {
        XCTAssertEqual(parseState("auto", type: HMCharacteristicTypeTargetHeaterCoolerState), 0)
        XCTAssertEqual(parseState("Automatic", type: HMCharacteristicTypeTargetHeaterCoolerState), 0)
        XCTAssertEqual(parseState("heat", type: HMCharacteristicTypeTargetHeaterCoolerState), 1)
        XCTAssertEqual(parseState("cool", type: HMCharacteristicTypeTargetHeaterCoolerState), 2)
        XCTAssertEqual(parseState("1", type: HMCharacteristicTypeTargetHeaterCoolerState), 1)
        XCTAssertNil(parseState("off", type: HMCharacteristicTypeTargetHeaterCoolerState))
    }

    func testCurrentStateNamesRoundTripAndAliasesUseCurrentStateNumbering() throws {
        let type = HMCharacteristicTypeCurrentHeaterCoolerState
        for value in 0...3 {
            let name = try XCTUnwrap(CharacteristicMapper.formatValue(value, for: type) as? String)
            XCTAssertEqual(parseState(name, type: type), value)
            XCTAssertEqual(parseState(String(value), type: type), value)
        }
        XCTAssertEqual(parseState("heat", type: type), 2)
        XCTAssertEqual(parseState("cool", type: type), 3)
        XCTAssertNil(parseState("off", type: type))
        XCTAssertNil(parseState("auto", type: type))
    }

    private func parseState(_ input: String, type: String) -> Int? {
        CharacteristicMapper.parseValue(
            input, format: HMCharacteristicMetadataFormatUInt8, characteristicType: type
        ) as? Int
    }

    func testHeaterCoolerStateIsCachedAndNumeric() {
        for name in ["current_heater_cooler_state", "target_heater_cooler_state", "heating_threshold", "cooling_threshold"] {
            XCTAssertTrue(AccessoryModel.isInterestingState(name), name)
            XCTAssertTrue(HomeKitManager.knownNumericProperties.contains(name), name)
        }
    }
}
