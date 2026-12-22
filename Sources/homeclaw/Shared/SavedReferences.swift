import Foundation

/// HomeKit can issue new `uniqueIdentifier` values after the Mac restarts, so an id
/// saved in `config.json` may stop matching anything. HomeClaw therefore saves these
/// details next to each id and uses them to find the same object again.
struct SavedReferenceDetails: Codable, Equatable, Sendable {
    var home: String
    var name: String
    var room: String?
    var manufacturer: String?
    var model: String?
    /// Only ever narrows a match. Bridged accessories often share one serial number.
    var serial: String?
    /// The id of the accessory's home. A restart changes it together with the accessory id.
    var homeID: String?
    /// Ids of other objects that could not be told apart from this one. An entry with
    /// look-alikes is never matched by details, even if just one candidate is left later.
    var lookalikeIDs: [String] = []
}

enum SavedReferenceKind: String, Sendable {
    case home, accessory, scene
}

/// One home, accessory or scene that HomeKit reports now.
struct LiveReference: Equatable, Sendable {
    let kind: SavedReferenceKind
    let id: String
    let details: SavedReferenceDetails
}

/// A saved setting that matches nothing now. The setting itself is kept.
struct UnresolvedReference: Equatable, Sendable {
    enum Setting: String, Sendable {
        case defaultHome = "default_home_id"
        case allowedAccessory = "allowed_accessory_ids"
        case webhookTrigger = "webhook_trigger"
    }

    let setting: Setting
    let kind: SavedReferenceKind
    let id: String
    let reason: SavedReferenceResolver.Reason
    var details: SavedReferenceDetails?
    var triggerID: String?

    var dictionary: [String: Any] {
        var dict: [String: Any] = [
            "setting": setting.rawValue, "kind": kind.rawValue, "id": id,
            "reason": reason.rawValue, "message": message,
        ]
        if let triggerID {
            // A trigger can target an accessory outside the allow list. Do not name it here.
            dict["trigger_id"] = triggerID
        } else if let details {
            dict["name"] = details.name
            if kind != .home { dict["home"] = details.home }
            if let room = details.room { dict["room"] = room }
        }
        return dict
    }

    private var message: String {
        let cause = switch reason {
        case .notFound: "matches nothing in HomeKit now"
        case .ambiguous: "matches more than one \(kind.rawValue), so HomeClaw did not choose one"
        case .noSavedDetails: "is not a current HomeKit id, and no name was saved with it"
        }
        let effect = switch setting {
        case .defaultHome: "Commands without a home use the primary home. Set the default home again to fix this."
        case .allowedAccessory: "It stays hidden. Select the accessory again to expose it."
        case .webhookTrigger: "The trigger does not fire. Create it again to fix this."
        }
        return "The saved \(kind.rawValue) \(cause). \(effect)"
    }
}

/// Matches saved ids to live HomeKit objects. An id match always wins. Otherwise the
/// saved details must match exactly one object; anything else stays unresolved.
/// An accessory is matched by details only after its home got a new id too. While the
/// home keeps its id, a missing accessory was removed, and an equal one is a new one.
enum SavedReferenceResolver {
    struct Request: Hashable, Sendable {
        let kind: SavedReferenceKind
        let id: String

        /// Key of the details stored in `config.json`.
        var storageKey: String { "\(kind.rawValue):\(id.uppercased())" }
    }

    enum Reason: String, Sendable {
        case notFound = "not_found"
        case ambiguous
        case noSavedDetails = "no_saved_details"
    }

    enum Outcome: Equatable, Sendable {
        case found(id: String, details: SavedReferenceDetails)
        case unresolved(Reason)
    }

    static func resolve(
        _ requests: Set<Request>, saved: [String: SavedReferenceDetails], live: [LiveReference]
    ) -> [Request: Outcome] {
        let byID = Dictionary(
            live.map { (Request(kind: $0.kind, id: $0.id).storageKey, $0) }, uniquingKeysWith: { first, _ in first })
        let byName = Dictionary(grouping: live) { "\($0.kind.rawValue):\($0.details.name)" }
        func candidates(_ kind: SavedReferenceKind, _ details: SavedReferenceDetails) -> [LiveReference] {
            (byName["\(kind.rawValue):\(details.name)"] ?? []).filter { couldBeSame(details, $0.details) }
        }

        func homeIsUnchanged(_ details: SavedReferenceDetails) -> Bool {
            guard let id = details.homeID else { return true }
            return byID[Request(kind: .home, id: id).storageKey] != nil
        }

        var targets: [Request: LiveReference] = [:]
        var outcomes: [Request: Outcome] = [:]
        for request in requests {
            let details = saved[request.storageKey]
            if let current = byID[request.storageKey] {
                targets[request] = current
            } else if let details {
                let found = candidates(request.kind, details)
                if found.count > 1 || (found.count == 1 && !details.lookalikeIDs.isEmpty) {
                    outcomes[request] = .unresolved(.ambiguous)
                } else if let only = found.first, isExactMatch(details, only.details),
                          request.kind != .accessory || !homeIsUnchanged(details) {
                    targets[request] = only
                } else {
                    outcomes[request] = .unresolved(.notFound)
                }
            } else if request.kind == .home, UUID(uuidString: request.id) == nil {
                // The default home may be stored as a name that was unknown when it was set.
                let named = live.filter {
                    $0.kind == .home && $0.details.name.localizedCaseInsensitiveCompare(request.id) == .orderedSame
                }
                if named.count == 1 {
                    targets[request] = named[0]
                } else {
                    outcomes[request] = .unresolved(named.isEmpty ? .notFound : .ambiguous)
                }
            } else {
                outcomes[request] = .unresolved(.noSavedDetails)
            }
        }

        // Two saved ids may end at one object: an accessory that was paired again and then
        // selected again has two entries. Two that existed together are look-alikes instead.
        for (request, target) in targets {
            // A value HomeKit has not loaded yet must not erase the saved one.
            let old = saved[request.storageKey]
            var details = target.details
            details.room = details.room ?? old?.room
            details.manufacturer = details.manufacturer ?? old?.manufacturer
            details.model = details.model ?? old?.model
            details.serial = details.serial ?? old?.serial
            // HomeKit may not list a look-alike for a while. Forget it only when it is seen to differ.
            let remembered = (old?.lookalikeIDs ?? []).filter { id in
                byID[Request(kind: target.kind, id: id).storageKey].map { couldBeSame(details, $0.details) } ?? true
            }
            let current = candidates(target.kind, details).map(\.id).filter { $0 != target.id }
            details.lookalikeIDs = Set(remembered + current).sorted()
            outcomes[request] = .found(id: target.id, details: details)
        }
        return outcomes
    }

    /// Whether two sets of details could describe one object. A value that is unknown on
    /// either side, for example because HomeKit has not loaded it yet, rules nothing out.
    private static func couldBeSame(_ a: SavedReferenceDetails, _ b: SavedReferenceDetails) -> Bool {
        func agree(_ x: String?, _ y: String?) -> Bool { x == nil || y == nil || x == y }
        return a.home == b.home && a.name == b.name && agree(a.room, b.room)
            && agree(a.manufacturer, b.manufacturer) && agree(a.model, b.model) && agree(a.serial, b.serial)
    }

    /// Every value must be equal, including the ones that are missing.
    private static func isExactMatch(_ saved: SavedReferenceDetails, _ live: SavedReferenceDetails) -> Bool {
        saved.home == live.home && saved.name == live.name && saved.room == live.room
            && saved.manufacturer == live.manufacturer && saved.model == live.model && saved.serial == live.serial
    }
}
