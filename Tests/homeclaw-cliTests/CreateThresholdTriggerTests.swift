import ArgumentParser
import Testing
@testable import homeclaw_cli

/// CLI-layer coverage for create-time threshold triggers.
///
/// The CLI is the only place an operator prefix is interpreted: `--trigger-value "<=20"`
/// becomes an explicit `threshold_max` before anything reaches the socket, so the app
/// never has to guess what a value string meant. These tests pin that translation and the
/// conflicts it refuses — asserting the message the operator actually sees, because the
/// whole point of refusing here is to explain what to write instead.
@Suite("Create threshold triggers (CLI)")
struct CreateThresholdTriggerTests {
    /// The message of the error a `ValidationError` path produced, or nil if it did not
    /// throw. Asserting on text keeps these tests from passing on an unrelated throw.
    ///
    /// `parse` wraps a thrown `ValidationError` in ArgumentParser's internal `CommandError`,
    /// whose description carries the original message inside `userValidationError(...)`.
    /// `CommandError` is not public, so the message is recovered from that description.
    private func refusal(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch let error as ValidationError {
            return error.message
        } catch {
            let text = String(describing: error)
            guard let start = text.range(of: "userValidationError(") else {
                return "unexpected error type: \(type(of: error)): \(text)"
            }
            var message = String(text[start.upperBound...])
            // The wrapper closes with exactly two parens (`…userValidationError(<message>))`),
            // so only those are removed. Stripping every trailing paren would also eat one
            // that belongs to the message, hiding a wording change in an exact assertion.
            for _ in 0..<2 where message.hasSuffix(")") { message.removeLast() }
            return message
        }
    }

    @Test("a <= prefix becomes an upper bound")
    func maxPrefix() throws {
        let shape = try CreateAutomation.triggerShape(value: "<=20", min: nil, max: nil)
        #expect(shape == .threshold(min: nil, max: "20"))
    }

    @Test("a >= prefix becomes a lower bound")
    func minPrefix() throws {
        let shape = try CreateAutomation.triggerShape(value: ">=20", min: nil, max: nil)
        #expect(shape == .threshold(min: "20", max: nil))
    }

    @Test("a prefixed value cannot be merged with an explicit bound")
    func prefixPlusBoundRefused() {
        // Silently merging them would hide which of the two the operator meant.
        let message = refusal { _ = try CreateAutomation.triggerShape(value: ">=20", min: nil, max: "100") }
        #expect(message?.contains("already carries a bound") == true)
    }

    @Test("a decimal prefix keeps its precision")
    func decimalPrefix() throws {
        #expect(try CreateAutomation.triggerShape(value: "<=20.5", min: nil, max: nil)
            == .threshold(min: nil, max: "20.5"))
    }

    @Test("an explicit == prefix stays an exact-value event")
    func equalityPrefix() throws {
        let shape = try CreateAutomation.triggerShape(value: "==true", min: nil, max: nil)
        #expect(shape == .equality("true"))
    }

    @Test("a plain value stays an exact-value event")
    func plainValueUnchanged() throws {
        #expect(try CreateAutomation.triggerShape(value: "true", min: nil, max: nil) == .equality("true"))
        #expect(try CreateAutomation.triggerShape(value: "0", min: nil, max: nil) == .equality("0"))
    }

    @Test("explicit bounds pass through, singly and together")
    func explicitBounds() throws {
        #expect(try CreateAutomation.triggerShape(value: nil, min: nil, max: "20") == .threshold(min: nil, max: "20"))
        #expect(try CreateAutomation.triggerShape(value: nil, min: "20", max: nil) == .threshold(min: "20", max: nil))
        #expect(try CreateAutomation.triggerShape(value: nil, min: "20", max: "100") == .threshold(min: "20", max: "100"))
        #expect(try CreateAutomation.triggerShape(value: nil, min: "0", max: "0") == .threshold(min: "0", max: "0"))
    }

    @Test("a value that merely opens with a comparison character stays an exact-match value")
    func comparisonLookingStringStaysExact() throws {
        // Regression guard: `splitComparisonPrefix` only peels a prefix in front of a number,
        // so "<none>" and "!=allow" must still be written through as equality values. Refusing
        // them would break creates that worked before bounds existed.
        for value in ["<none>", ">foo", "!=allow", "<=warm"] {
            #expect(try CreateAutomation.triggerShape(value: value, min: nil, max: nil) == .equality(value))
        }
    }

    @Test("a strict comparison is refused with the inclusive spelling to use instead")
    func strictComparisonRefused() {
        // HomeKit stores a threshold range inclusively, so '<20' would be written as
        // '<=20'. Refusing keeps the CLI honest; --condition expresses the strict gate.
        for (input, suggestion) in [("<20", "<="), (">20", ">=")] {
            let message = refusal { _ = try CreateAutomation.triggerShape(value: input, min: nil, max: nil) }
            #expect(message?.contains("stores threshold ranges inclusively") == true)
            #expect(message?.contains(suggestion) == true)
        }
    }

    @Test("a percent-suffixed bound is refused with the unit it should use")
    func percentOperandRefused() {
        // `splitComparisonPrefix` accepts "40%" as numeric, so this really is a comparison. A
        // bound is in native units and the app rejects "%", and writing it as an exact-match
        // value would restore the never-firing event this flag exists to prevent.
        for (value, expected) in [("<=40%", "<=40"), (">=40%", ">=40"), ("<40%", "<=40"), (">40%", ">=40")] {
            let message = refusal { _ = try CreateAutomation.triggerShape(value: value, min: nil, max: nil) }
            #expect(message?.contains("uses a percent suffix") == true)
            #expect(message?.contains("native units") == true)
            // The suggestion must be exactly the inclusive bound, and it must be a real
            // threshold: asserting only that it parses would also pass on a value that fell
            // back to an exact-match trigger.
            #expect(message?.contains("so pass '\(expected)'") == true)
            let shape = try? CreateAutomation.triggerShape(value: expected, min: nil, max: nil)
            #expect(shape == .threshold(min: expected.hasPrefix(">") ? "40" : nil,
                                        max: expected.hasPrefix("<") ? "40" : nil))
        }
    }

    @Test("an exponent operand splits like --trigger-max does")
    func exponentOperandSplits() throws {
        // A bound accepts any finite Double spelling, so the prefix has to split the same forms:
        // otherwise "<=1e1" would silently become an exact-match value.
        #expect(try CreateAutomation.triggerShape(value: "<=1e1", min: nil, max: nil) == .threshold(min: nil, max: "1e1"))
        #expect(try CreateAutomation.triggerShape(value: ">=2E2", min: nil, max: nil) == .threshold(min: "2E2", max: nil))
        // Still an exact-match value when the operand is not a decimal number at all: a hex
        // float and an infinity both parse through `Double` but are not bounds HomeKit stores.
        for refused in ["<=none", "<=0x10", "<=1e999", "<=inf", "<=nan"] {
            #expect(try CreateAutomation.triggerShape(value: refused, min: nil, max: nil) == .equality(refused))
        }
    }

    @Test("literal equality values preserve whitespace and empty strings")
    func literalEquality() throws {
        for value in ["", " ", "  ready  ", " <none> "] {
            #expect(try CreateAutomation.triggerShape(value: value, min: nil, max: nil) == .equality(value))
        }
    }

    @Test("a bare comparison operator is refused rather than sent as an empty value")
    func bareOperatorRefused() {
        for op in ["<", ">", "<=", ">=", "==", "!="] {
            let message = refusal { _ = try CreateAutomation.triggerShape(value: op, min: nil, max: nil) }
            #expect(message == "--trigger-value '\(op)' has no value")
        }
    }

    @Test("a comparison prefix on a non-numeric operand stays an exact-match value")
    func nonNumericPrefixStaysExact() throws {
        // `splitComparisonPrefix` peels boolean tokens too, so "<on" and "<=on" reach the
        // comparison branches. No numeric bound can be made from "on", and refusing the value
        // would break a create that worked before bounds existed, so it is written through.
        for value in ["<on", ">true", "<=on", ">=off", "!=allow", "<none>"] {
            #expect(try CreateAutomation.triggerShape(value: value, min: nil, max: nil) == .equality(value))
        }
    }

    @Test("!= is refused with a pointer to the condition form")
    func notEqualRefused() {
        let message = refusal { _ = try CreateAutomation.triggerShape(value: "!=20", min: nil, max: nil) }
        #expect(message?.contains("cannot express '!='") == true)
        #expect(message?.contains("--condition") == true)
    }

    @Test("a value and bounds cannot be combined")
    func valueAndBoundsConflict() {
        let plain = refusal { _ = try CreateAutomation.triggerShape(value: "20", min: "0", max: nil) }
        #expect(plain?.contains("cannot be combined with --trigger-min/--trigger-max") == true)

        let carried = refusal { _ = try CreateAutomation.triggerShape(value: "<=20", min: nil, max: "30") }
        #expect(carried?.contains("already carries a bound") == true)
    }

    @Test("an inverted range is refused with both numbers named")
    func invertedRange() {
        let message = refusal { _ = try CreateAutomation.triggerShape(value: nil, min: "100", max: "20") }
        #expect(message == "--trigger-min 100 is above --trigger-max 20.")
    }

    @Test("non-numeric bounds are refused")
    func nonNumericBounds() {
        let word = refusal { _ = try CreateAutomation.triggerShape(value: nil, min: nil, max: "warm") }
        #expect(word == "--trigger-max 'warm' is not a number. Threshold bounds use the characteristic's native units, e.g. 20 or 20.5.")

        let blank = refusal { _ = try CreateAutomation.triggerShape(value: nil, min: nil, max: "  ") }
        #expect(blank == "--trigger-max needs a number in the characteristic's native units.")
    }

    @Test("neither a value nor a bound is refused")
    func nothingSupplied() {
        let message = refusal { _ = try CreateAutomation.triggerShape(value: nil, min: nil, max: nil) }
        #expect(message == "--trigger-value or --trigger-min/--trigger-max is required when --characteristic is set")
    }

    @Test("bounds without --characteristic are refused by the command")
    func boundsRequireCharacteristic() {
        let message = refusal {
            let command = try CreateAutomation.parse(["--name", "Dark Room", "--accessory", "FP300", "--trigger-max", "20"])
            try command.validate()
        }
        #expect(message == "--trigger-min and --trigger-max require --characteristic", "got: \(message ?? "nil")")
    }

    @Test("a threshold create parses with an upper bound only")
    func parsesThresholdCreate() throws {
        var command = try CreateAutomation.parse([
            "--name", "Dark Room",
            "--accessory", "FP300",
            "--characteristic", "current_light_level",
            "--trigger-max", "20",
            "--action", "Lamp:power:true",
        ])
        try command.validate()
        #expect(command.triggerMax == "20")
        #expect(command.triggerValue == nil)
    }

    @Test("a threshold create parses with both bounds")
    func parsesClosedRange() throws {
        var command = try CreateAutomation.parse([
            "--name", "Dim hallway",
            "--accessory", "FP300",
            "--characteristic", "current_light_level",
            "--trigger-min", "20",
            "--trigger-max", "100",
            "--action", "Lamp:power:true",
        ])
        try command.validate()
        #expect(command.triggerMin == "20")
        #expect(command.triggerMax == "100")
    }

    @Test("the socket arguments carry bounds and never a trigger_value")
    func wireFormForThreshold() {
        var args: [String: Any] = ["name": "Dark Room", "characteristic": "current_light_level"]
        CreateAutomation.applyTriggerShape(.threshold(min: nil, max: "20"), to: &args)
        #expect(args["threshold_max"] as? String == "20")
        #expect(args["threshold_min"] == nil)
        #expect(args["trigger_value"] == nil)

        var closed: [String: Any] = [:]
        CreateAutomation.applyTriggerShape(.threshold(min: "20", max: "100"), to: &closed)
        #expect(closed["threshold_min"] as? String == "20")
        #expect(closed["threshold_max"] as? String == "100")
        #expect(closed["trigger_value"] == nil)
    }

    @Test("the socket arguments carry an exact value and no bounds")
    func wireFormForEquality() {
        var args: [String: Any] = [:]
        CreateAutomation.applyTriggerShape(.equality("true"), to: &args)
        #expect(args["trigger_value"] as? String == "true")
        #expect(args["threshold_min"] == nil)
        #expect(args["threshold_max"] == nil)
    }

    @Test("a negative bound parses, for a temperature characteristic")
    func negativeBoundParses() throws {
        // ArgumentParser takes a dash-prefixed token for an option unless the option parses
        // unconditionally, and a below-zero bound is ordinary for a temperature sensor.
        let command = try CreateAutomation.parse([
            "--name", "Cold snap",
            "--accessory", "Thermostat",
            "--characteristic", "current_temperature",
            "--trigger-max", "-5",
            "--action", "Heater:power:true",
        ])
        #expect(command.triggerMax == "-5")
        #expect(try CreateAutomation.triggerShape(
            value: nil, min: nil, max: command.triggerMax
        ) == .threshold(min: nil, max: "-5"))

        let range = try CreateAutomation.parse([
            "--name", "Comfort",
            "--accessory", "Thermostat",
            "--characteristic", "current_temperature",
            "--trigger-min", "-5",
            "--trigger-max", "5",
            "--action", "Heater:power:true",
        ])
        #expect(range.triggerMin == "-5")
        #expect(range.triggerMax == "5")
    }

    @Test("result rendering uses the inclusive symbols HomeKit stores")
    func rendering() {
        #expect(CreateAutomation.thresholdDescription(min: nil, max: "20", characteristic: "current_light_level")
            == "current_light_level ≤ 20")
        #expect(CreateAutomation.thresholdDescription(min: "20", max: nil, characteristic: "current_light_level")
            == "current_light_level ≥ 20")
        #expect(CreateAutomation.thresholdDescription(min: "20", max: "100", characteristic: "current_light_level")
            == "current_light_level between 20 and 100")
        // Unreachable in practice (a threshold always has a bound) but kept identical to the
        // app's rendering so the two copies cannot read differently.
        #expect(CreateAutomation.thresholdDescription(min: nil, max: nil, characteristic: "current_light_level")
            == "current_light_level in range")
    }
}
