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

    func testAnyChangeTemperatureEventEncodesNullAndKeepsDisplayPlaceholder() throws {
        let type = HMCharacteristicTypeCurrentTemperature
        let value = AccessoryModel.automationEventValue(nil, charType: type)
        let encoded = try JSONSerialization.data(withJSONObject: ["trigger_value": value])
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertTrue(event["trigger_value"] is NSNull)
        XCTAssertEqual(CharacteristicMapper.formatValue(nil, for: type), "--")
    }

    func testAutomationTemperaturesRoundTripInNativeUnitsWithFahrenheitDisplay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = HomeClawConfig(directory: folder)
        config.temperatureUnit = "F"
        let celsius = 20.125
        let eventID = UUID().uuidString

        for type in [HMCharacteristicTypeCurrentTemperature, HMCharacteristicTypeTargetTemperature,
                     HMCharacteristicTypeHeatingThreshold, HMCharacteristicTypeCoolingThreshold] {
            XCTAssertEqual(CharacteristicMapper.formatValue(celsius, for: type, config: config), "68°F")

            let value = AccessoryModel.automationEventValue(celsius, charType: type)
            let encoded = try JSONSerialization.data(withJSONObject: ["trigger_value": value, "min": value, "max": value])
            let event = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: NSNumber])
            let triggerValue = try XCTUnwrap(event["trigger_value"])
            XCTAssertEqual(triggerValue.doubleValue, celsius)
            let retarget = try CharacteristicEventAppend.Request([
                "id": "fixture", "event_id": eventID, "accessory_id": "sensor",
                "characteristic": CharacteristicMapper.name(for: type),
                "trigger_value": triggerValue.stringValue,
            ], retarget: true)
            let threshold = try CharacteristicEventAppend.ThresholdRequest([
                "id": "fixture", "event_id": eventID,
                "threshold_min": try XCTUnwrap(event["min"]), "threshold_max": try XCTUnwrap(event["max"]),
            ])
            for editedValue in [retarget.value, threshold.min, threshold.max] {
                let text = try XCTUnwrap(editedValue)
                let parsed = CharacteristicEventAppend.value(
                    text, format: HMCharacteristicMetadataFormatFloat, minimum: nil, maximum: nil, valid: nil
                )
                XCTAssertEqual(parsed?.doubleValue, celsius)
            }
        }
        XCTAssertEqual(AccessoryModel.automationEventValue(1, charType: HMCharacteristicTypeTargetDoorState) as? String,
                       "closed")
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

    @MainActor
    func testEventEditsNormalizeReportedStatesAndKeepMetadataValidation() throws {
        for (type, lastState) in [(HMCharacteristicTypeCurrentHeaterCoolerState, 3),
                                  (HMCharacteristicTypeTargetHeaterCoolerState, 2)] {
            for state in 0...lastState {
                let name = try XCTUnwrap(CharacteristicMapper.formatValue(state, for: type) as? String)
                let normalized = try HomeKitManager.normalizedEventValue(name, characteristicType: type)
                XCTAssertEqual(normalized, String(state))
                XCTAssertEqual(try HomeKitManager.normalizedEventValue("\(state).0", characteristicType: type), normalized)
                XCTAssertEqual(
                    CharacteristicEventAppend.value(normalized, format: HMCharacteristicMetadataFormatUInt8,
                                                    minimum: nil, maximum: nil, valid: [NSNumber(value: state)])?.intValue,
                    state
                )
                XCTAssertNil(CharacteristicEventAppend.value(normalized, format: HMCharacteristicMetadataFormatUInt8,
                                                             minimum: nil, maximum: nil, valid: [NSNumber(value: state + 1)]))
            }
        }
    }

    @MainActor
    func testOutOfRangeStatesFailControlAndEventParsing() throws {
        for (type, invalid) in [(HMCharacteristicTypeCurrentHeaterCoolerState, ["-1", "4", "255"]),
                                (HMCharacteristicTypeTargetHeaterCoolerState, ["-1", "3", "255"])] {
            for value in invalid {
                XCTAssertNil(parseState(value, type: type))
                XCTAssertThrowsError(try HomeKitManager.normalizedEventValue(value, characteristicType: type))
                XCTAssertThrowsError(try HomeKitManager.normalizedEventValue(value + ".0", characteristicType: type))
            }
        }
    }

    @MainActor
    func testActionModesMatchControlAndRoundTripAsNumbers() throws {
        let cases: [(type: String, names: [String])] = [
            (HMCharacteristicTypeCurrentHeatingCooling, ["off", "heat", "cool"]),
            (HMCharacteristicTypeTargetHeatingCooling, ["off", "heat", "cool", "auto"]),
            (HMCharacteristicTypeCurrentHeaterCoolerState, ["inactive", "idle", "heating", "cooling"]),
            (HMCharacteristicTypeTargetHeaterCoolerState, ["auto", "heat", "cool"]),
        ]

        for (type, names) in cases {
            let property = CharacteristicMapper.name(for: type)
            for (number, name) in names.enumerated() {
                XCTAssertEqual(CharacteristicMapper.formatValue(number, for: type), name)
                XCTAssertEqual(parseState(name, type: type), number)
                let action = try XCTUnwrap(HomeKitManager.parseActionValue(" \(name.uppercased()) ", property: type) as? NSNumber)
                XCTAssertEqual(action.intValue, number)
                let readback = try XCTUnwrap(HomeKitManager.parseActionValue(action.stringValue, property: property) as? NSNumber)
                XCTAssertEqual(readback, action)
                XCTAssertEqual(HomeKitManager.parseActionValue("\(number).0", property: property) as? NSNumber, action)
            }
        }
        XCTAssertEqual(HomeKitManager.parseActionValue("automatic", property: "target_heater_cooler_state") as? NSNumber, 0)
        XCTAssertEqual(HomeKitManager.parseActionValue("heat", property: "current_heater_cooler_state") as? NSNumber, 2)
        XCTAssertEqual(HomeKitManager.parseActionValue("7", property: "target_heater_cooler_state") as? NSNumber, 7)
    }

    @MainActor
    func testUnsupportedActionModeProducesAnError() {
        XCTAssertNil(parseState("auto", type: HMCharacteristicTypeCurrentHeatingCooling))
        XCTAssertEqual(CharacteristicMapper.formatValue(3, for: HMCharacteristicTypeCurrentHeatingCooling), "3")
        XCTAssertNil(HomeKitManager.parseActionValue("auto", property: "current_heating_cooling"))
        XCTAssertNil(HomeKitManager.parseActionValue("auto", property: "current_heater_cooler_state"))
        XCTAssertThrowsError(try HomeKitManager.resolveActionValue(
            "off", existing: nil, type: HMCharacteristicTypeTargetHeaterCoolerState,
            property: "target_heater_cooler_state", writable: true,
            format: HMCharacteristicMetadataFormatUInt8, validValues: nil,
            rowLabel: "Action 1", accessoryName: "Heater"
        )) { error in
            XCTAssertTrue(error.localizedDescription.contains("off"))
            XCTAssertTrue(error.localizedDescription.contains("target_heater_cooler_state"))
        }
    }

    @MainActor
    func testHVACActionsRejectValuesThatRoundToAnInteger() {
        for raw in ["1e-400", "-1e-400", "2.00000000000000001"] {
            XCTAssertNil(HomeKitManager.parseActionValue(raw, property: "target_heating_cooling"), raw)
        }
        for (raw, expected) in [("0", 0), ("-0e-400", 0), ("2.0", 2), ("20e-1", 2)] {
            XCTAssertEqual(HomeKitManager.parseActionValue(raw, property: "target_heating_cooling") as? NSNumber,
                           NSNumber(value: expected), raw)
        }
    }

    @MainActor
    func testHVACActionValidValuesApplyToNamesAndNumbers() {
        let property = "target_heating_cooling"
        for raw in ["cool", "2", "2.0"] {
            XCTAssertNil(HomeKitManager.parseActionValue(raw, property: property, validValues: [0, 1]), raw)
            XCTAssertEqual(HomeKitManager.parseActionValue(raw, property: property, validValues: [0, 2]) as? NSNumber, 2, raw)
        }
    }

    @MainActor
    func testHVACActionRangeAndStepApplyToNamesAndNumbers() {
        let property = "target_heating_cooling"
        for raw in ["auto", "3", "3.0"] {
            XCTAssertNil(HomeKitManager.parseActionValue(raw, property: property, maximum: 2), raw)
            XCTAssertEqual(HomeKitManager.parseActionValue(
                raw, property: property, minimum: 1, maximum: 3, step: 2
            ) as? NSNumber, 3, raw)
        }
        for raw in ["off", "0", "0.0"] {
            XCTAssertNil(HomeKitManager.parseActionValue(raw, property: property, minimum: 1), raw)
        }
        for raw in ["cool", "2", "2.0"] {
            XCTAssertNil(HomeKitManager.parseActionValue(raw, property: property, minimum: 1, step: 2), raw)
            XCTAssertEqual(HomeKitManager.parseActionValue(raw, property: property, step: 2) as? NSNumber, 2, raw)
        }
        XCTAssertNil(HomeKitManager.parseActionValue("1.5", property: property))
    }

    @MainActor
    func testInlineAutomationRejectsNamedAndNumericActionsOnReadOnlyHVACCharacteristic() {
        let type = HMCharacteristicTypeCurrentHeaterCoolerState
        let property = CharacteristicMapper.name(for: type)
        for raw in ["heating", "2"] {
            XCTAssertEqual(HomeKitManager.parseActionValue(raw, property: property) as? NSNumber, 2)
            XCTAssertThrowsError(try HomeKitManager.resolveActionValue(
                raw, existing: nil, type: type, property: property, writable: false,
                format: HMCharacteristicMetadataFormatUInt8, validValues: nil,
                rowLabel: "Action 1", accessoryName: "Heater"
            ), raw) { error in
                guard case HomeKitManager.ControlError.characteristicNotWritable(let detail) = error else {
                    return XCTFail("Expected a not-writable error, got \(error)")
                }
                XCTAssertEqual(detail, "Action 1: current_heater_cooler_state on Heater")
            }
        }
    }

    func testControlAndEqualityParserValidatesEnumDomains() {
        let thermostat = HMCharacteristicTypeTargetHeatingCooling
        XCTAssertEqual(parseState("auto", type: thermostat), 3)
        XCTAssertNil(parseState("4", type: thermostat))
        let door = HMCharacteristicTypeTargetDoorState
        XCTAssertEqual(parseState("closed", type: door), 1)
        XCTAssertNil(parseState("2", type: door))
        XCTAssertEqual(CharacteristicMapper.parseValue(
            "cool", format: "uint8", characteristicType: thermostat, validValues: [0, 2]
        ) as? Int, 2)
        XCTAssertNil(CharacteristicMapper.parseValue(
            "cool", format: "uint8", characteristicType: thermostat, validValues: [0, 1]
        ))
        XCTAssertEqual(CharacteristicMapper.parseValue("42", format: "int") as? Int, 42)
        XCTAssertNil(CharacteristicMapper.parseValue("42", format: "int", validValues: [1, 2]))
    }

    @MainActor
    func testAdvertisedEnumDomainsForControlAndEqualityTriggers() throws {
        // Control and create share parseValue. Append and retarget share automationEventEditValue.
        for type in [HMCharacteristicTypeTargetHeatingCooling, HMCharacteristicTypeTargetHeaterCoolerState,
                     HMCharacteristicTypeStatusFault] {
            func parse(_ raw: String, minimum: NSNumber?, maximum: NSNumber?, list: [NSNumber]? = nil) -> Int? {
                CharacteristicMapper.parseValue(raw, format: "uint8", characteristicType: type,
                                                validValues: list, minimum: minimum, maximum: maximum) as? Int
            }
            func edit(_ raw: String, minimum: NSNumber?, maximum: NSNumber?, list: [NSNumber]? = nil) throws -> Int {
                try HomeKitManager.automationEventEditValue(raw, characteristicType: type, format: "uint8",
                                                           minimum: minimum, maximum: maximum, validValues: list).intValue
            }
            for value in [4, 5] {
                let raw = String(value)
                XCTAssertEqual(parse(raw, minimum: 0, maximum: 5), value)
                XCTAssertEqual(try edit(raw, minimum: 0, maximum: 5), value)
            }
            XCTAssertEqual(parse("5", minimum: nil, maximum: 5, list: []), 5)
            XCTAssertEqual(try edit("5.0", minimum: nil, maximum: 5, list: []), 5)
            XCTAssertNil(parse("6", minimum: 0, maximum: 5))
            XCTAssertThrowsError(try edit("6", minimum: 0, maximum: 5))
            XCTAssertNil(parse("0", minimum: 1, maximum: nil))
            XCTAssertThrowsError(try edit("0", minimum: 1, maximum: nil))
            XCTAssertNil(parse("4", minimum: nil, maximum: nil))
            XCTAssertThrowsError(try edit("4", minimum: nil, maximum: nil))
            XCTAssertNil(parse("4", minimum: 0, maximum: 5, list: [5]))
            XCTAssertThrowsError(try edit("4", minimum: 0, maximum: 5, list: [5]))
        }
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
