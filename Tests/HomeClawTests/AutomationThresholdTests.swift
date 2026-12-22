import Foundation
import XCTest
@testable import HomeClaw

/// Coverage for create-time numeric threshold bounds.
///
/// `HMCharacteristic` cannot be constructed in a test, so the trigger event itself is
/// exercised live; what is pinned here is every rule that decides whether a bound may be
/// written at all, plus the wording the CLI and demo output render.
///
/// The format and metadata rules are delegated to `CharacteristicEventAppend.value`, the
/// parser `edit-threshold` uses, so these tests also pin that create and edit accept the
/// same set of bounds — two hand-written copies drifting apart is what sharing that code
/// prevents.
final class AutomationThresholdTests: XCTestCase {
    func testExactIntegerBoundsAndDemoUnderflow() throws {
        let ceiling = NSNumber(value: UInt64.max - 1)
        let accepted = try bounds(max: ceiling.stringValue, format: "uint64", maximum: ceiling, valid: [ceiling])
        XCTAssertEqual(accepted.max?.uint64Value, UInt64.max - 1)
        XCTAssertThrowsError(try bounds(max: String(UInt64.max), format: "uint64", maximum: ceiling))
        XCTAssertThrowsError(try bounds(max: String(UInt64.max), format: "uint64", valid: [ceiling]))
        XCTAssertThrowsError(try bounds(min: "1.00000000000000001", format: "int"))
        XCTAssertThrowsError(try bounds(min: "1e-400", format: nil))
        XCTAssertEqual(try bounds(min: "0e-400", format: nil).min, 0)
        XCTAssertNil(CharacteristicEventAppend.value(
            "1.00000000000000001", format: "int", minimum: nil, maximum: nil, valid: nil
        ))
        XCTAssertThrowsError(try CharacteristicEventAppend.thresholdBounds(
            currentMin: 1, currentMax: nil, min: "1.00000000000000001", max: nil,
            format: "int", minimum: nil, maximum: nil, valid: nil
        ))
        XCTAssertEqual(CharacteristicMapper.parseValue("  ready  ", format: "string") as? String, "  ready  ")
        XCTAssertEqual(CharacteristicMapper.parseValue("", format: "string") as? String, "")
        XCTAssertEqual(CharacteristicMapper.parseValue("  2  ", format: "int") as? Int, 2)
    }

    private func bounds(
        min: String? = nil,
        max: String? = nil,
        format: String? = nil,
        minimum: NSNumber? = nil,
        maximum: NSNumber? = nil,
        valid: [NSNumber]? = nil
    ) throws -> AutomationThreshold.Bounds {
        try AutomationThreshold.bounds(
            min: min, max: max, format: format, minimum: minimum, maximum: maximum,
            valid: valid, label: "Lux Sensor.current_light_level"
        )
    }

    func testOneSidedBoundsKeepTheAbsentSideAbsent() throws {
        // A one-sided range stays one-sided: an absent bound is never widened to the
        // characteristic's extreme.
        let upper = try bounds(max: "20")
        XCTAssertNil(upper.min)
        XCTAssertEqual(upper.max, 20)

        let lower = try bounds(min: "20")
        XCTAssertEqual(lower.min, 20)
        XCTAssertNil(lower.max)

        let range = try bounds(min: "20", max: "100")
        XCTAssertEqual(range.min, 20)
        XCTAssertEqual(range.max, 100)
    }

    func testNoBoundIsRejected() {
        XCTAssertThrowsError(try bounds()) { error in
            XCTAssertEqual(error as? AutomationThreshold.Failure, .missingBound)
        }
    }

    func testNonNumericTextIsRejected() {
        for text in ["", "  ", "abc", "twenty", "nan", "inf", "1.2.3", "50%"] {
            XCTAssertThrowsError(try bounds(max: text), text) { error in
                guard case .notNumeric = error as? AutomationThreshold.Failure else {
                    return XCTFail("expected notNumeric for '\(text)', got \(error)")
                }
            }
        }
    }

    func testInvertedRangeIsRejected() {
        XCTAssertThrowsError(try bounds(min: "100", max: "20")) { error in
            guard case .inverted = error as? AutomationThreshold.Failure else {
                return XCTFail("expected inverted, got \(error)")
            }
        }
    }

    func testEqualBoundsAreAccepted() throws {
        // A single-value range is legal in HomeKit; the ordering rule is <=, not <.
        let range = try bounds(min: "20", max: "20")
        XCTAssertEqual(range.min, 20)
        XCTAssertEqual(range.max, 20)
    }

    func testBooleanCharacteristicIsRejected() {
        XCTAssertThrowsError(try bounds(max: "20", format: "bool")) { error in
            guard case .nonNumericCharacteristic = error as? AutomationThreshold.Failure else {
                return XCTFail("expected nonNumericCharacteristic, got \(error)")
            }
        }
    }

    func testNonNumericFormatsAreRejected() {
        for format in ["string", "data", "tlv8"] {
            XCTAssertThrowsError(try bounds(max: "20", format: format), format) { error in
                guard case .nonNumericCharacteristic = error as? AutomationThreshold.Failure else {
                    return XCTFail("expected nonNumericCharacteristic for \(format), got \(error)")
                }
            }
        }
    }

    func testIntegerFormatsRejectFractionsAndOverflow() {
        XCTAssertThrowsError(try bounds(max: "20.5", format: "uint8")) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
        XCTAssertThrowsError(try bounds(max: "256", format: "uint8")) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
        XCTAssertNoThrow(try bounds(max: "255", format: "uint8"))
        XCTAssertNoThrow(try bounds(min: "-40", max: "120", format: "int"))
    }

    func testUint64BoundsAreExactAndDoNotTrap() throws {
        // uint64 is in the numeric set and is handled by the shared parser rather than being
        // refused, which is what let create accept a bound `edit-threshold` would reject.
        XCTAssertNoThrow(try bounds(max: "1024", format: "uint64"))
        // Above 2^53 a Double cannot represent every integer, so these values prove the parser
        // reads the text exactly instead of rounding it: 2^63 + 1 and UInt64.max both survive.
        XCTAssertEqual(try bounds(max: "9223372036854775809", format: "uint64").max?.uint64Value,
                       9223372036854775809)
        XCTAssertEqual(try bounds(max: "18446744073709551615", format: "uint64").max?.uint64Value,
                       UInt64.max)
        // 2^64 is not representable; a naive UInt64 conversion would trap, so it must be
        // refused rather than crash.
        XCTAssertThrowsError(try bounds(max: "18446744073709551616", format: "uint64")) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
        XCTAssertThrowsError(try bounds(min: "-1", format: "uint64")) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
    }

    func testUint64RejectsTrailingText() {
        // `Decimal(string:)` is scanner-based and would otherwise read "20 lux" as 20, which
        // every other format rejects through `Double(text)`.
        for text in ["20abc", "20 lux", "0x10", "1,000"] {
            XCTAssertNil(
                CharacteristicEventAppend.value(text, format: "uint64", minimum: nil, maximum: nil, valid: nil),
                text
            )
        }
        // The integral spellings the other integer formats accept still work.
        XCTAssertEqual(
            CharacteristicEventAppend.value("2e1", format: "uint64", minimum: nil, maximum: nil, valid: nil)?.uint64Value,
            20
        )
        XCTAssertEqual(
            CharacteristicEventAppend.value("20.0", format: "uint64", minimum: nil, maximum: nil, valid: nil)?.uint64Value,
            20
        )
    }

    func testInvertedRangeReportsTheBoundsAsTyped() {
        // "100.0" reads as a different value than the 100 the caller supplied.
        XCTAssertThrowsError(try bounds(min: "100", max: "20")) { failure in
            XCTAssertEqual(
                (failure as? AutomationThreshold.Failure)?.errorDescription,
                "threshold_min (100) must be less than or equal to threshold_max (20) "
                    + "for 'Lux Sensor.current_light_level'."
            )
        }
    }

    func testSharedParserKeepsUint64ExactForEveryCaller() {
        // `CharacteristicEventAppend.value` is also the validator for append_event,
        // retarget_event and edit_threshold, so the uint64 handling is pinned here rather than
        // only through a threshold bound.
        XCTAssertEqual(
            CharacteristicEventAppend.value("18446744073709551615", format: "uint64", minimum: nil, maximum: nil, valid: nil)?.uint64Value,
            UInt64.max
        )
        XCTAssertNil(
            CharacteristicEventAppend.value("18446744073709551616", format: "uint64", minimum: nil, maximum: nil, valid: nil)
        )
        XCTAssertNil(
            CharacteristicEventAppend.value("1.5", format: "uint64", minimum: nil, maximum: nil, valid: nil)
        )
    }

    func testUnderflowToZeroIsRefused() {
        // A value Double collapses to zero is a typo, not a threshold.
        XCTAssertThrowsError(try bounds(max: "1e-400", format: "float")) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
    }

    func testHexAndNonFiniteSpellingsAreRefusedOnTheLivePathToo() {
        // `CharacteristicEventAppend` parses float/int with `Double`, so without the shared
        // gate `0x10` would become a bound of 16 on a real characteristic.
        for refused in ["0x10", "nan", "inf", "20 lux"] {
            XCTAssertThrowsError(try bounds(max: refused, format: "float")) { failure in
                guard case .notNumeric = failure as? AutomationThreshold.Failure else {
                    return XCTFail("expected notNumeric for \(refused), got \(failure)")
                }
            }
        }
    }

    func testDecimalSpellingsAreStrict() {
        // `Double` alone accepts all of these; HomeKit stores none of them as a bound. Both the
        // live and demo paths go through this predicate.
        for accepted in ["20", "-5", "20.5", ".5", "1e1", "2E2", "+3"] {
            XCTAssertTrue(AutomationThreshold.isDecimalNumber(accepted), accepted)
        }
        for refused in ["0x10", "1e999", "nan", "inf", "-inf", "20 lux", ""] {
            XCTAssertFalse(AutomationThreshold.isDecimalNumber(refused), refused)
        }
    }

    func testMetadataDomainIsEnforced() {
        XCTAssertThrowsError(try bounds(max: "200000", format: "float", maximum: 100000)) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
        XCTAssertThrowsError(try bounds(min: "-1", format: "float", minimum: 0)) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
        XCTAssertNoThrow(try bounds(min: "0", max: "100000", format: "float", minimum: 0, maximum: 100000))
    }

    func testFloatBoundsAreComparedInFloatPrecision() throws {
        // 0.1 is not exactly representable; the bound the characteristic stores is the
        // nearest Float, so it must not read as outside a 0.1 metadata bound.
        let range = try bounds(min: "0.1", max: "0.3", format: "float", minimum: 0.1, maximum: 0.3)
        XCTAssertEqual(range.min?.doubleValue, Double(Float(0.1)))
    }

    func testBoundTextKeepsFloatAndUInt64Exact() throws {
        // A float bound echoes as typed, not as its widened double ("20.299999237060547").
        let float = try XCTUnwrap(bounds(max: "20.3", format: "float").max)
        XCTAssertEqual(AutomationThreshold.text(float, format: "float"), "20.3")
        let uint64 = try XCTUnwrap(bounds(max: "18446744073709551615", format: "uint64").max)
        XCTAssertEqual(AutomationThreshold.text(uint64, format: "uint64"), "18446744073709551615")
        XCTAssertEqual(AutomationThreshold.text(try XCTUnwrap(bounds(max: "1e3", format: "int").max), format: "int"), "1000")
        XCTAssertThrowsError(try bounds(min: "20.3", max: "10.1", format: "float")) { error in
            XCTAssertEqual(error as? AutomationThreshold.Failure,
                           .inverted(min: "20.3", max: "10.1", label: "Lux Sensor.current_light_level"))
        }
    }

    func testValidValueListIsEnforced() {
        XCTAssertThrowsError(try bounds(max: "3", format: "uint8", valid: [0, 1, 2])) { failure in
            guard case .outOfMetadata = failure as? AutomationThreshold.Failure else {
                return XCTFail("expected outOfMetadata, got \(failure)")
            }
        }
        XCTAssertNoThrow(try bounds(max: "2", format: "uint8", valid: [0, 1, 2]))
    }

    func testMissingMetadataAcceptsNumericTextOnly() throws {
        // Demo mode only: no metadata, so only the numeric text is judged. The live path
        // requires a format before it validates a bound, so it never reaches this branch.
        let range = try bounds(min: "0", max: "20.5")
        XCTAssertEqual(range.min, 0)
        XCTAssertEqual(range.max, 20.5)
        XCTAssertThrowsError(try bounds(max: "warm"))
    }

    func testDescribeUsesInclusiveSymbols() {
        XCTAssertEqual(
            AutomationThreshold.describe(min: nil, max: "20", characteristic: "current_light_level"),
            "current_light_level ≤ 20"
        )
        XCTAssertEqual(
            AutomationThreshold.describe(min: "20", max: nil, characteristic: "current_light_level"),
            "current_light_level ≥ 20"
        )
        XCTAssertEqual(
            AutomationThreshold.describe(min: "20", max: "100", characteristic: "current_light_level"),
            "current_light_level between 20 and 100"
        )
        // The read side renders the range alone; create and read must agree on that wording.
        XCTAssertEqual(AutomationThreshold.describeRange(min: nil, max: "20"), "≤ 20")
        XCTAssertEqual(AutomationThreshold.describeRange(min: "20", max: nil), "≥ 20")
        XCTAssertEqual(AutomationThreshold.describeRange(min: "20", max: "100"), "between 20 and 100")
        XCTAssertEqual(AutomationThreshold.describeRange(min: nil, max: nil), "in range")
    }
}
