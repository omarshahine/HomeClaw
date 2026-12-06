import Foundation

/// Shared selection rules keep targeted reads from falling back to another service.
enum LockStateRead {
    static let timeout: TimeInterval = 6

    enum SelectionError: Error, LocalizedError {
        case missingOrAmbiguous(String)
        var errorDescription: String? {
            switch self {
            case .missingOrAmbiguous(let kind): return "Expected exactly one \(kind)"
            }
        }
    }

    static func unique<T>(_ candidates: [T], kind: String) throws -> T {
        guard candidates.count == 1, let candidate = candidates.first else {
            throw SelectionError.missingOrAmbiguous(kind)
        }
        return candidate
    }

    static func service<T>(in services: [T], id: UUID, identifier: (T) -> UUID, isLock: (T) -> Bool) throws -> T {
        try unique(services.filter { identifier($0) == id && isLock($0) }, kind: "lock service")
    }

    /// Serialize only the selected lock service. A failed or unattempted value
    /// remains last-known, even when HomeKit still has a plausible cached value.
    static func payload(detail: [String: Any], serviceID: String, report: AccessoryReadReport) throws -> [String: Any] {
        let services = detail["services"] as? [[String: Any]] ?? []
        var service = try unique(services.filter { $0["id"] as? String == serviceID }, kind: "lock service")
        service["characteristics"] = (service["characteristics"] as? [[String: Any]] ?? []).map { row in
            var row = row
            let read = row["read"] as? [String: Any]
            row["value_source"] = read?["succeeded"] as? Bool == true ? "live_read" : "last_known"
            return row
        }
        // Do not include accessorySummary's collapsed state: it can contain
        // values from other lock services with the same characteristic names.
        var result = report.applyingFreshness(to: detail)
        result.removeValue(forKey: "state")
        result["services"] = [service]
        result["read_scope"] = "lock_current_state"
        result["read_service_id"] = serviceID
        return result
    }
}
