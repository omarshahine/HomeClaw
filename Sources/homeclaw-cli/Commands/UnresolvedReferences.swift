import Foundation

/// Warning lines for the `unresolved_references` array in `status` and `config` output.
func unresolvedReferenceLines(_ data: [String: Any]) -> [String] {
    let references = data["unresolved_references"] as? [[String: Any]] ?? []
    return references.map { reference in
        let message = reference["message"] as? String ?? "A saved HomeKit id matches nothing now."
        let place = ["home", "room", "name"].compactMap { reference[$0] as? String }.joined(separator: " / ")
        let subject = place.isEmpty
            ? (reference["trigger_id"] ?? reference["id"]) as? String ?? "?"
            : place
        return "  \u{26A0}\u{FE0F}  \(subject): \(message)"
    }
}
