import Foundation
import XCTest
@testable import HomeClaw

/// The create request has two arguments that describe the same trigger, so they have to be
/// reconciled before either branch runs. These guards live in one function because the native
/// MCP handler and the socket each forward raw arguments and perform no checks of their own:
/// if this returns the wrong answer, a caller gets a range plus an equality event, or a bound
/// attached to nothing.
@MainActor
final class ThresholdCreateRequestTests: XCTestCase {
    private func validate(
        characteristic: String? = "current_light_level",
        triggerValue: String? = nil,
        thresholdMin: String? = nil,
        thresholdMax: String? = nil
    ) throws -> Bool {
        try HomeKitManager.validateTriggerRequest(
            characteristic: characteristic,
            triggerValue: triggerValue,
            thresholdMin: thresholdMin,
            thresholdMax: thresholdMax
        )
    }

    func testBoundsMarkTheRequestAsAThreshold() throws {
        XCTAssertTrue(try validate(thresholdMax: "20"))
        XCTAssertTrue(try validate(thresholdMin: "20"))
        XCTAssertTrue(try validate(thresholdMin: "20", thresholdMax: "100"))
    }

    func testAnEqualityValueIsNotAThreshold() throws {
        XCTAssertFalse(try validate(triggerValue: "true"))
        XCTAssertFalse(try validate(characteristic: nil))
    }

    func testBoundsWithoutACharacteristicAreRefused() {
        XCTAssertThrowsError(try validate(characteristic: nil, thresholdMax: "20")) { error in
            XCTAssertEqual(
                (error as? HomeKitManager.ControlError)?.errorDescription,
                "Invalid argument: 'threshold_min' and 'threshold_max' need 'characteristic': "
                    + "a threshold describes the value range of the watched characteristic."
            )
        }
    }

    func testBoundsAndAnEqualityValueAreRefused() {
        XCTAssertThrowsError(try validate(triggerValue: "1", thresholdMax: "20")) { error in
            XCTAssertEqual(
                (error as? HomeKitManager.ControlError)?.errorDescription,
                "Invalid argument: 'trigger_value' and 'threshold_min'/'threshold_max' are "
                    + "mutually exclusive: a threshold trigger replaces the equality event."
            )
        }
    }

    func testDemoEchoIsNormalizedLikeTheLivePath() throws {
        // Demo mode reports the parsed bound, not the raw text, because the live path reports
        // what it wrote. `1e1` and `20.0` both become `10` and `20`.
        let exponent = try HomeKitManager.demoThresholdBounds(min: nil, max: "1e1", label: "lux")
        XCTAssertEqual(exponent.max, "10")
        XCTAssertNil(exponent.min)

        let decimal = try HomeKitManager.demoThresholdBounds(min: "20.0", max: nil, label: "lux")
        XCTAssertEqual(decimal.min, "20")

        let padded = try HomeKitManager.demoThresholdBounds(min: " 20 ", max: " 100 ", label: "lux")
        XCTAssertEqual(padded.min, "20")
        XCTAssertEqual(padded.max, "100")
    }

    func testDemoEchoRefusesTheSameBadBoundsAsLive() {
        XCTAssertThrowsError(try HomeKitManager.demoThresholdBounds(min: nil, max: "warm", label: "lux"))
        XCTAssertThrowsError(try HomeKitManager.demoThresholdBounds(min: "100", max: "20", label: "lux"))
    }

    func testEditThresholdRequestAcceptsNumericBounds() throws {
        // `edit_threshold` reads bounds through ThresholdRequest: the schema declares string
        // or number and create accepts both, so a JSON number must not be refused here.
        let eventID = UUID().uuidString
        let numeric = try CharacteristicEventAppend.ThresholdRequest([
            "id": "Humidity Low", "event_id": eventID, "threshold_max": 45,
        ])
        XCTAssertEqual(numeric.max, "45")
        XCTAssertNil(numeric.min)

        let text = try CharacteristicEventAppend.ThresholdRequest([
            "id": "Humidity Low", "event_id": eventID, "threshold_min": " 30 ",
        ])
        XCTAssertEqual(text.min, "30")
    }

    func testEditThresholdRequestRefusesBooleanAndNonFiniteBounds() {
        // A JSON boolean bridges as NSNumber; it must not become a bound of 1.
        XCTAssertThrowsError(try CharacteristicEventAppend.ThresholdRequest([
            "id": "Humidity Low", "event_id": UUID().uuidString, "threshold_max": true,
        ]))
        XCTAssertThrowsError(try CharacteristicEventAppend.ThresholdRequest([
            "id": "Humidity Low", "event_id": UUID().uuidString, "threshold_max": "  ",
        ]))
    }

    func testEditThresholdRefusesHexAndNonFiniteBounds() {
        // Same spelling rule as create. `CharacteristicEventAppend.value` parses floats with
        // `Double`, so without the gate an edit would accept `0x10` that a create refuses.
        for refused in ["0x10", "nan", "inf", "20 lux"] {
            XCTAssertThrowsError(
                try CharacteristicEventAppend.thresholdBounds(
                    currentMin: nil, currentMax: NSNumber(value: 50), min: nil, max: refused,
                    format: "float", minimum: 0, maximum: 100, valid: nil
                ),
                "edit must refuse \(refused)"
            )
        }
        let accepted = try? CharacteristicEventAppend.thresholdBounds(
            currentMin: nil, currentMax: NSNumber(value: 50), min: nil, max: "1e1",
            format: "float", minimum: 0, maximum: 100, valid: nil
        )
        XCTAssertEqual(accepted?.max?.doubleValue, 10)
    }

    func testNullBoundMeansAbsent() {
        // A JSON null is how a client spells "no bound"; the socket treats it as absent, so the
        // native validator must not refuse the whole call over it. Asserted on the validator,
        // because `boundText` returns nil for every unusable value and cannot tell the two apart.
        XCTAssertTrue(ToolHandlers.validateArguments(["threshold_max": NSNull()], tool: "homekit_automations"))
        XCTAssertTrue(ToolHandlers.validateArguments(["threshold_max": 20], tool: "homekit_automations"))
        XCTAssertTrue(ToolHandlers.validateArguments(["threshold_max": "20"], tool: "homekit_automations"))
        XCTAssertFalse(ToolHandlers.validateArguments(["threshold_max": true], tool: "homekit_automations"))
        XCTAssertFalse(ToolHandlers.validateArguments(["threshold_max": "  "], tool: "homekit_automations"))
        XCTAssertFalse(ToolHandlers.validateArguments(["threshold_max": ["20"]], tool: "homekit_automations"))
    }

    func testMalformedBoundIsReportedAsNotANumber() {
        // "warm" is a malformed bound, not a value outside the characteristic's range; the two
        // errors send the caller to different fixes.
        XCTAssertThrowsError(try AutomationThreshold.bounds(
            min: nil, max: "warm", format: "uint8", minimum: 0, maximum: 255, valid: nil, label: "lux"
        )) { failure in
            guard case .notNumeric = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected notNumeric, got \(failure)")
            }
        }
        XCTAssertThrowsError(try AutomationThreshold.bounds(
            min: nil, max: "300", format: "uint8", minimum: 0, maximum: 255, valid: nil, label: "lux"
        )) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
    }

    func testLiveThresholdRefusals() {
        // The live guards take the reported values rather than an HMCharacteristic, so each
        // refusal is reachable here instead of only on a real accessory.
        func bounds(
            format: String? = "float",
            minimum: NSNumber? = nil,
            maximum: NSNumber? = nil,
            valid: [NSNumber]? = nil,
            notifies: Bool = true,
            max: String? = "20"
        ) throws -> AutomationThreshold.Bounds {
            try HomeKitManager.thresholdBounds(
                min: nil, max: max, format: format, minimum: minimum, maximum: maximum,
                valid: valid, supportsEventNotification: notifies, label: "FP300.current_light_level"
            )
        }

        XCTAssertThrowsError(try bounds(notifies: false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("does not publish event notifications"))
        }
        XCTAssertThrowsError(try bounds(format: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("reports no characteristic metadata"))
        }
        XCTAssertThrowsError(try bounds(maximum: 100, max: "200")) { error in
            XCTAssertTrue(error.localizedDescription.contains("is not one"))
        }
        // A malformed bound surfaces as an invalid-argument error carrying the shared wording.
        XCTAssertThrowsError(try bounds(max: "warm")) { error in
            XCTAssertTrue(error.localizedDescription.contains("must be a finite number"))
        }
        XCTAssertEqual(try bounds(maximum: 100).max?.stringValue, "20")
    }

    func testDemoTriggerTypeSelection() {
        // A button create is never a threshold, and a characteristic create is one only when
        // bounds were supplied.
        XCTAssertEqual(HomeKitManager.demoTriggerTypeName(isButton: true, wantsThreshold: false), "button")
        XCTAssertEqual(HomeKitManager.demoTriggerTypeName(isButton: true, wantsThreshold: true), "button")
        XCTAssertEqual(HomeKitManager.demoTriggerTypeName(isButton: false, wantsThreshold: true), "threshold")
        XCTAssertEqual(HomeKitManager.demoTriggerTypeName(isButton: false, wantsThreshold: false), "characteristic")
    }

    func testNativeBoundTextAcceptsStringsAndNumbers() {
        // `string(_:_:)` returned nil for a JSON number, which is how a numeric bound was
        // accepted by validation and then dropped on the way to createAutomation.
        XCTAssertEqual(ToolHandlers.boundText(["threshold_max": "20"], "threshold_max"), "20")
        XCTAssertEqual(ToolHandlers.boundText(["threshold_max": 20], "threshold_max"), "20")
        XCTAssertEqual(ToolHandlers.boundText(["threshold_max": 20.5], "threshold_max"), "20.5")
        XCTAssertEqual(ToolHandlers.boundText(["threshold_max": " 20 "], "threshold_max"), "20")
        XCTAssertNil(ToolHandlers.boundText(["threshold_max": true], "threshold_max"))
        // A blank bound must be refused here, as the socket and stdio handler refuse it, rather
        // than reaching the manager and being reported as "not a number" with the raw text.
        XCTAssertNil(ToolHandlers.boundText(["threshold_max": ""], "threshold_max"))
        XCTAssertNil(ToolHandlers.boundText(["threshold_max": "   "], "threshold_max"))
        XCTAssertNil(ToolHandlers.boundText([:], "threshold_max"))
    }
}
