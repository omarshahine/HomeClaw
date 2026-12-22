import Foundation

/// Lines for the `config_warnings` and `unresolved_references` arrays in `status` and `config` output.
func configurationWarningLines(_ data: [String: Any]) -> [String] {
    let warnings = (data["config_warnings"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        .map { "  \u{26A0}\u{FE0F}  \($0)" }
    var references = data["unresolved_references"] as? [[String: Any]] ?? []
    let isAllowed: ([String: Any]) -> Bool = { $0["setting"] as? String == "allowed_accessory_ids" }
    let isWaiting: ([String: Any]) -> Bool = { $0["reason"] as? String == "serial_not_read" }
    func summarize(_ isIncluded: ([String: Any]) -> Bool, _ message: String) {
        let count = references.count(where: isIncluded)
        guard count > 5 else { return }
        references.removeAll(where: isIncluded)
        references.append(["id": "Allow list", "message": "\(count) \(message) `homeclaw-cli config --json` lists each one."])
    }
    summarize({ isAllowed($0) && !isWaiting($0) }, "selected accessories do not match exactly one accessory in HomeKit "
        + "now and stay hidden. Select them again to expose them.")
    summarize({ isAllowed($0) && isWaiting($0) }, "selected accessories stay hidden until HomeClaw has read their serial "
        + "numbers, to confirm that they are the same ones. If this does not change, select them again.")
    return warnings + references.map { reference in
        let message = reference["message"] as? String ?? "A saved HomeKit id matches nothing now."
        let place = ["home", "room", "name"].compactMap { reference[$0] as? String }.joined(separator: " / ")
        let subject = place.isEmpty
            ? (reference["trigger_id"] ?? reference["id"]) as? String ?? "?"
            : place
        return "  \u{26A0}\u{FE0F}  \(subject): \(message)"
    }
}
