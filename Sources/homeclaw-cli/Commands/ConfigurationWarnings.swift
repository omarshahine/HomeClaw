import Foundation

/// Lines for the `config_warnings` and `unresolved_references` arrays in `status` and `config` output.
func configurationWarningLines(_ data: [String: Any]) -> [String] {
    let warnings = (data["config_warnings"] as? [[String: Any]] ?? []).compactMap { $0["message"] as? String }
        .map { "  \u{26A0}\u{FE0F}  \($0)" }
    let references = data["unresolved_references"] as? [[String: Any]] ?? []
    return warnings + references.map { reference in
        let message = reference["message"] as? String ?? "A saved HomeKit id matches nothing now."
        let place = ["home", "room", "name"].compactMap { reference[$0] as? String }.joined(separator: " / ")
        let subject = place.isEmpty
            ? (reference["trigger_id"] ?? reference["id"]) as? String ?? "?"
            : place
        return "  \u{26A0}\u{FE0F}  \(subject): \(message)"
    }
}
