import Foundation
import XCTest
@testable import HomeClaw

/// The socket is HomeClaw's public write boundary, so `threshold_min` / `threshold_max` are
/// parsed strictly here: a JSON `true` bridges to `NSNumber` and would otherwise become a
/// bound of 1, and an empty string would become a bound the manager cannot parse.
final class ThresholdBoundArgTests: XCTestCase {
    func testMissingAndNullArgsMeanNoBound() throws {
        XCTAssertNil(try SocketServer.parseThresholdBoundArg(nil, fieldName: "threshold_max"))
        XCTAssertNil(try SocketServer.parseThresholdBoundArg(NSNull(), fieldName: "threshold_max"))
    }

    func testStringArgIsTrimmedAndPassedThrough() throws {
        // The manager validates the numeric text against the characteristic's metadata, so
        // the socket's job is only to hand it across unaltered.
        XCTAssertEqual(try SocketServer.parseThresholdBoundArg("20", fieldName: "threshold_max"), "20")
        XCTAssertEqual(try SocketServer.parseThresholdBoundArg(" 20.5 ", fieldName: "threshold_max"), "20.5")
    }

    func testNumberArgBecomesItsNumericText() throws {
        XCTAssertEqual(try SocketServer.parseThresholdBoundArg(20, fieldName: "threshold_max"), "20")
        XCTAssertEqual(try SocketServer.parseThresholdBoundArg(20.5, fieldName: "threshold_min"), "20.5")
        XCTAssertEqual(try SocketServer.parseThresholdBoundArg(-3, fieldName: "threshold_min"), "-3")
    }

    func testEmptyStringIsRejected() {
        XCTAssertThrowsError(try SocketServer.parseThresholdBoundArg("   ", fieldName: "threshold_min")) { error in
            XCTAssertEqual(
                (error as? SocketServer.ThresholdBoundArgError)?.message,
                "'threshold_min' must be a number, not an empty string."
            )
        }
    }

    func testBooleanIsRejectedRatherThanBecomingOne() {
        // JSON `true` arrives as an NSNumber; accepting it would silently write a bound of 1.
        XCTAssertThrowsError(try SocketServer.parseThresholdBoundArg(true, fieldName: "threshold_max")) { error in
            XCTAssertEqual(
                (error as? SocketServer.ThresholdBoundArgError)?.message,
                "'threshold_max' must be a finite number or a numeric string (native characteristic units)."
            )
        }
    }

    func testNonFiniteNumberIsRejected() {
        XCTAssertThrowsError(
            try SocketServer.parseThresholdBoundArg(Double.infinity, fieldName: "threshold_max")
        ) { error in
            XCTAssertEqual(
                (error as? SocketServer.ThresholdBoundArgError)?.message,
                "'threshold_max' must be a finite number."
            )
        }
    }

    func testTriggerValueNullIsAbsentButOtherTypesAreRefused() {
        // A JSON null means "absent"; any other non-string is refused here rather than being
        // dropped by the cast and reported later as a missing value.
        XCTAssertFalse(SocketServer.isInvalidTriggerValueArg(nil))
        XCTAssertFalse(SocketServer.isInvalidTriggerValueArg(NSNull()))
        XCTAssertFalse(SocketServer.isInvalidTriggerValueArg("0"))
        XCTAssertTrue(SocketServer.isInvalidTriggerValueArg(1))
        XCTAssertTrue(SocketServer.isInvalidTriggerValueArg(true))
    }

    func testWrongTypeIsRejected() {
        let cases: [Any] = [["20"], ["min": 20]]
        for raw in cases {
            XCTAssertThrowsError(try SocketServer.parseThresholdBoundArg(raw, fieldName: "threshold_min")) { error in
                XCTAssertEqual(
                    (error as? SocketServer.ThresholdBoundArgError)?.message,
                    "'threshold_min' must be a finite number or a numeric string (native characteristic units)."
                )
            }
        }
    }
}
