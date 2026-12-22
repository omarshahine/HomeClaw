import Foundation

/// Bounds for a create-time numeric threshold trigger.
///
/// HomeKit has two different kinds of characteristic trigger. `HMCharacteristicEvent`
/// fires when a characteristic reports exactly the trigger value, which is what
/// `create --characteristic … --trigger-value …` has always written. That value is
/// effectively unreachable for a continuous sensor: `current_light_level` reports 137,
/// not 20, so an equality event on it never fires. Ordered triggers are expressed with
/// `HMCharacteristicThresholdRangeEvent`, whose `HMNumberRange` is inclusive on each
/// bound it carries — one-sided (`≤ 15`, `≥ 20`) or both (`between 20 and 100`).
///
/// HomeClaw could already read and edit those events; this type supplies the piece
/// creation was missing. The rules live here, outside HomeKit, so the live create path,
/// demo mode, and the tests share exactly one definition of a valid bound.
enum AutomationThreshold {
    struct Bounds: Equatable {
        let min: NSNumber?
        let max: NSNumber?
    }

    enum Failure: LocalizedError, Equatable {
        case missingBound
        case nonNumericCharacteristic(format: String, label: String)
        case notNumeric(flag: String, text: String, label: String)
        case outOfMetadata(flag: String, text: String, label: String)
        case inverted(min: String, max: String, label: String)

        var errorDescription: String? {
            switch self {
            case .missingBound:
                return "Supply threshold_min and/or threshold_max for a threshold trigger."
            case let .nonNumericCharacteristic(format, label):
                return "'\(label)' reports format '\(format)', which has no numeric range. "
                    + "A threshold trigger needs a numeric characteristic "
                    + "(for example current_light_level)."
            case let .notNumeric(flag, text, label):
                return "'\(flag)' must be a finite number in the native units of '\(label)'; got '\(text)'."
            case let .outOfMetadata(flag, text, label):
                return "'\(flag)' value '\(text)' is not one '\(label)' can report: it is outside "
                    + "the range, or not a whole number, or not an allowed value. Use a bound the "
                    + "characteristic can actually report."
            case let .inverted(min, max, label):
                return "threshold_min (\(min)) must be less than or equal to threshold_max (\(max)) for '\(label)'."
            }
        }
    }

    /// Formats HomeKit can carry an ordered range on. `bool`, `string`, `data` and `tlv8`
    /// have no ordered domain, so a threshold event over one could never fire and is
    /// refused with an explanation instead of being written as a rule that never matches.
    static let numericFormats: Set<String> = ["int", "uint8", "uint16", "uint32", "uint64", "float"]

    /// Whether the text is a decimal number HomeKit will store.
    ///
    /// `Double` alone also accepts `0x10` (a hex float) and `nan`/`inf`, none of which is a
    /// bound. Every bound parser — live, demo, CLI prefix form, CLI flags — goes through this,
    /// so no two entry points disagree about which spellings are numbers.
    static func isDecimalNumber(_ text: String) -> Bool {
        text.wholeMatch(of: /[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?/) != nil
            && Double(text)?.isFinite == true
    }

    static func finiteNumber(_ text: String) -> Double? {
        guard let value = Double(text), value.isFinite else { return nil }
        if value == 0 {
            // A nonzero significand can underflow to zero.
            let unsigned = text.drop(while: { $0 == "+" || $0 == "-" })
            let isHex = unsigned.lowercased().hasPrefix("0x")
            let delimiters = isHex ? "pP" : "eE"
            let digits = unsigned.dropFirst(isHex ? 2 : 0).prefix(while: { !delimiters.contains($0) })
            guard digits.allSatisfy({ $0 == "0" || $0 == "." }) else { return nil }
        }
        return value
    }

    /// Convert an integral decimal spelling to digits without rounding through a float.
    static func integerText(_ text: String) -> String? {
        guard let match = text.wholeMatch(of: /([+-]?)([0-9]*)(?:\.([0-9]*))?(?:[eE]([+-]?[0-9]+))?/) else {
            return nil
        }
        let fraction = match.3 ?? ""
        let digits = match.2 + fraction
        guard !digits.isEmpty else { return nil }
        let significant = digits.drop(while: { $0 == "0" })
        if significant.isEmpty { return "0" }
        guard let exponent = Int(match.4 ?? "0") else { return nil }
        let (shift, overflow) = exponent.subtractingReportingOverflow(fraction.count)
        guard !overflow, shift > -significant.count, shift <= 20 else { return nil }
        let sign = match.1 == "-" ? "-" : ""
        if shift >= 0 { return sign + significant + String(repeating: "0", count: shift) }
        guard significant.suffix(-shift).allSatisfy({ $0 == "0" }) else { return nil }
        return sign + significant.dropLast(-shift)
    }

    /// Validate and normalize the requested bounds.
    ///
    /// `format`/`minimum`/`maximum`/`valid` come from the trigger characteristic's
    /// metadata. Demo mode has no metadata and passes nil, which only skips the domain
    /// checks — the numeric, ordering and one-sided rules are identical either way.
    static func bounds(
        min rawMin: String?,
        max rawMax: String?,
        format: String?,
        minimum: NSNumber?,
        maximum: NSNumber?,
        valid: [NSNumber]?,
        label: String
    ) throws -> Bounds {
        guard rawMin != nil || rawMax != nil else { throw Failure.missingBound }
        let lower = try rawMin.map {
            try number($0, flag: "threshold_min", format: format, minimum: minimum, maximum: maximum, valid: valid, label: label)
        }
        let upper = try rawMax.map {
            try number($0, flag: "threshold_max", format: format, minimum: minimum, maximum: maximum, valid: valid, label: label)
        }
        if let lower, let upper, lower.compare(upper) == .orderedDescending {
            throw Failure.inverted(min: text(lower, format: format), max: text(upper, format: format), label: label)
        }
        return Bounds(min: lower, max: upper)
    }

    private static func number(
        _ raw: String,
        flag: String,
        format: String?,
        minimum: NSNumber?,
        maximum: NSNumber?,
        valid: [NSNumber]?,
        label: String
    ) throws -> NSNumber {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Judged here rather than per branch: `CharacteristicEventAppend` parses float and int
        // spellings with `Double`, which also accepts `0x10`, and this is the one place a bound
        // becomes a trigger.
        guard Self.isDecimalNumber(text) else {
            throw Failure.notNumeric(flag: flag, text: raw, label: label)
        }
        guard let format else {
            // Demo mode only: a demo accessory carries no characteristic metadata, and the live
            // path (`HomeKitManager.thresholdBounds`) refuses a characteristic that reports no
            // format before reaching here, so there is no domain to enforce in this branch.
            guard let value = finiteNumber(text) else {
                throw Failure.notNumeric(flag: flag, text: raw, label: label)
            }
            return NSNumber(value: value)
        }
        guard numericFormats.contains(format) else {
            throw Failure.nonNumericCharacteristic(format: format, label: label)
        }
        // Reuse the parser `edit-threshold` validates against, so a bound create accepts is a
        // bound edit can also modify: same format width, same metadata range, same valid-value
        // set. Duplicating those rules here is what let the two paths disagree.
        guard let value = CharacteristicEventAppend.value(
            text, format: format, minimum: minimum, maximum: maximum, valid: valid
        ) else {
            // Distinguish "not a number at all" from "a number this characteristic cannot
            // report": telling a caller that "warm" is outside the range sends them looking for
            // a different bound instead of a different value.
            throw Failure.outOfMetadata(flag: flag, text: text, label: label)
        }
        return value
    }

    /// A stored bound as text in native units, exactly what `edit-threshold` accepts back.
    ///
    /// `stringValue` keeps uint64 bounds exact and renders "1e3" as "1000", but a float bound
    /// is stored single-precision, where `stringValue` prints 20.3 as "20.299999237060547".
    /// `Float.description` is the shortest text that parses back to the same Float.
    static func text(_ number: NSNumber, format: String?) -> String {
        format == "float" ? number.floatValue.description : number.stringValue
    }

    /// Range-only rendering, e.g. `≤ 20`, `≥ 20`, `between 20 and 100`, `in range`.
    ///
    /// `AccessoryModel.thresholdRangeSummary` delegates here, so a trigger HomeClaw creates
    /// and the same trigger read back by `automations get` cannot describe the range
    /// differently.
    static func describeRange(min: String?, max: String?) -> String {
        switch (min, max) {
        case let (min?, max?): return "between \(min) and \(max)"
        case let (min?, nil): return "≥ \(min)"
        case let (nil, max?): return "≤ \(max)"
        case (nil, nil): return "in range"
        }
    }

    /// Compact one-line description of the trigger: `current_light_level ≤ 20`,
    /// `current_light_level ≥ 20`, `current_light_level between 20 and 100`.
    ///
    /// HomeKit ranges are inclusive on both sides, so `≤`/`≥` are the honest symbols to
    /// report for a one-sided bound. Used for log lines and demo output; the create result
    /// itself reports the native numeric bounds, which is what `edit-threshold` accepts.
    static func describe(min: String?, max: String?, characteristic: String) -> String {
        let range = describeRange(min: min, max: max)
        return characteristic.isEmpty ? range : "\(characteristic) \(range)"
    }
}
