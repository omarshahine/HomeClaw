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
    /// The look-alikes that HomeKit listed together with this accessory. They are certainly other
    /// accessories, so none of them is ever matched, even if it is the only one left.
    var seenTogetherIDs: [String]?
    /// Accessories with the same name whose serial number was read and differs. They stay ruled out
    /// after HomeClaw restarts, before their serial number is read again.
    var distinctIDs: [String]?
    /// The accessory was missing from its home. An equal one that appears later is another
    /// accessory, so this entry is never matched by details. Seeing the id again clears it.
    var isRemoved = false
}

enum SavedReferenceKind: String, Sendable {
    case home, accessory, scene
}

/// One home, accessory or scene that HomeKit reports now.
struct LiveReference: Equatable, Sendable {
    let kind: SavedReferenceKind
    let id: String
    let details: SavedReferenceDetails
    /// Whether HomeClaw has read the serial number from the accessory since it started. Until then
    /// HomeKit may hold no value, as after each restart of the Mac, or an old one.
    var serialIsRead = true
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
    /// The only accessory that may be the saved one, while HomeClaw waits for its serial number.
    var candidateID: String?

    /// The accessory is probably there. HomeClaw resolves this by itself once it answers.
    var isWaiting: Bool { reason == .serialNotRead }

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
        if isWaiting {
            let waiting = "HomeClaw waits for the serial number of the saved accessory, to confirm that it is the same one."
            return setting == .webhookTrigger
                ? "\(waiting) The trigger does not fire for it until then. If this does not change, create it again."
                : "\(waiting) It stays hidden until then. If this does not change, select it again."
        }
        let cause = switch reason {
        case .notFound: "matches nothing in HomeKit now"
        case .ambiguous: "matches more than one \(kind.rawValue), so HomeClaw did not choose one"
        case .noSavedDetails: "is not a current HomeKit id, and no name was saved with it"
        case .serialNotRead: "is not confirmed yet"
        }
        let effect = switch setting {
        case .defaultHome: "Commands without a home use the primary home. Set the default home again to fix this."
        case .allowedAccessory: "It stays hidden. Select the accessory again to expose it."
        case .webhookTrigger: "The trigger does not fire for it. Create it again to fix this."
        }
        return "The saved \(kind.rawValue) \(cause). \(effect)"
    }
}

/// Matches saved ids to live HomeKit objects. An id match always wins. Otherwise the
/// saved details must match exactly one object; anything else stays unresolved.
/// An accessory is matched by details only right after its home got a new id too, and only
/// if it was present and unique before that. An equal one that appears later is a new one.
///
/// HomeKit forgets all serial numbers when the Mac restarts, until something reads them. A serial
/// number that was not read yet is unknown, so it neither confirms nor rules out an accessory.
/// If no serial number was ever saved, the other details alone decide, as for accessories without one.
///
/// Known limit, accepted on purpose: HomeClaw can match an equal accessory that is not the saved
/// one if it could not see the difference before the restart. Home, name, room, manufacturer,
/// model and serial number must all be equal, which needs a shared serial number, as behind one
/// bridge. It happens when
/// - the saved accessory was removed while HomeClaw did not run, in the first 5 minutes after it
///   started, just before the restart, or as the only accessory of its home, and an equal one is
///   there after the restart; or
/// - an equal accessory was added while HomeClaw did not run, and after the restart HomeKit lists
///   it before the saved one.
/// All ids are new after a restart and HomeKit offers no other stable key, so nothing tells the
/// two apart. Waiting before every match would hide all accessories after each normal restart.
/// The user corrects it by selecting the right accessory in Settings, or avoids it by giving
/// equal accessories different names.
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
        /// The accessory may be there, but a serial number that decides this is not known yet.
        case serialNotRead = "serial_not_read"
    }

    enum Outcome: Equatable, Sendable {
        case found(id: String, details: SavedReferenceDetails)
        /// `details` replaces the saved details, so what was learned about them is kept.
        case unresolved(Reason, details: SavedReferenceDetails? = nil, candidateID: String? = nil)
    }

    /// - Parameter settledHomes: Ids of homes that have listed accessories for long enough to be
    ///   complete. An accessory that is still missing there does not get matched later.
    static func resolve(
        _ requests: Set<Request>, saved: [String: SavedReferenceDetails], live: [LiveReference], settledHomes: Set<String> = []
    ) -> [Request: Outcome] {
        let byID = Dictionary(
            live.map { (Request(kind: $0.kind, id: $0.id).storageKey, $0) }, uniquingKeysWith: { first, _ in first })
        let byName = Dictionary(grouping: live) { "\($0.kind.rawValue):\($0.details.name)" }
        /// What is certain about `live` when it is compared with a saved accessory. A serial number that
        /// was not read may be old, so it does not count.
        func certain(_ live: LiveReference, _ saved: SavedReferenceDetails) -> SavedReferenceDetails {
            var details = live.details
            if !live.serialIsRead, saved.serial != nil { details.serial = nil }
            return details
        }
        func candidates(_ kind: SavedReferenceKind, _ details: SavedReferenceDetails) -> [LiveReference] {
            (byName["\(kind.rawValue):\(details.name)"] ?? []).filter { couldBeSame(details, certain($0, details)) }
        }

        func homeIsUnchanged(_ details: SavedReferenceDetails) -> Bool {
            guard let id = details.homeID else { return true }
            return byID[Request(kind: .home, id: id).storageKey] != nil
        }
        /// HomeKit may not list a look-alike for a while. Forget it only when it is seen to differ.
        func remembered(
            _ kind: SavedReferenceKind, _ ids: [String], unless differs: (LiveReference) -> Bool
        ) -> [String] {
            ids.filter { id in byID[Request(kind: kind, id: id).storageKey].map { !differs($0) } ?? true }
        }

        var targets: [Request: LiveReference] = [:]
        var outcomes: [Request: Outcome] = [:]
        for request in requests {
            let details = saved[request.storageKey]
            if let current = byID[request.storageKey] {
                targets[request] = current
            } else if var details {
                let found = candidates(request.kind, details)
                // The saved accessory may be any of these. If one is renamed or moved, it can be the
                // right one, so only different hardware rules it out.
                details.lookalikeIDs = remembered(request.kind, details.lookalikeIDs) {
                    !couldBeSameHardware(details, certain($0, details))
                }
                if request.kind == .accessory, let id = details.homeID, settledHomes.contains(id) {
                    details.isRemoved = true
                }
                // An accessory can be the only one left once the hardware details of the others have
                // loaded, unless it was listed together with the saved one. Homes and scenes have no
                // such details, so the one that is left may be the look-alike.
                let hasLookalike = details.lookalikeIDs.contains {
                    request.kind != .accessory || $0 != found.first?.id || details.seenTogetherIDs?.contains($0) == true
                }
                let mayMatch = request.kind != .accessory || !(details.isRemoved || homeIsUnchanged(details))
                let isWaiting = request.kind == .accessory && mayMatch && details.serial != nil
                    && found.contains { certain($0, details).serial == nil }
                if found.count > 1 || (found.count == 1 && hasLookalike) {
                    details.lookalikeIDs = Set(details.lookalikeIDs + found.map(\.id)).sorted()
                    outcomes[request] = .unresolved(isWaiting ? .serialNotRead : .ambiguous, details: details)
                } else if let only = found.first, mayMatch, isExactMatch(details, certain(only, details)) {
                    targets[request] = only
                } else if let only = found.first, isWaiting,
                          isExactMatch(details, certain(only, details), ignoringSerial: true) {
                    // It is there, so it is not removed.
                    outcomes[request] = .unresolved(.serialNotRead, details: details, candidateID: only.id)
                } else {
                    if request.kind == .accessory, live.contains(where: {
                        $0.kind == .home && $0.details.name == details.home && settledHomes.contains($0.id)
                    }) {
                        details.isRemoved = true
                    }
                    outcomes[request] = .unresolved(.notFound, details: details)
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

        // Two saved ids may end at one object, for example when the user selected it again after
        // a restart. Two that existed together are look-alikes instead.
        for (request, target) in targets {
            // A value HomeKit has not loaded yet must not erase the saved one.
            let old = saved[request.storageKey]
            var details = target.details
            details.room = details.room ?? old?.room
            details.manufacturer = details.manufacturer ?? old?.manufacturer
            details.model = details.model ?? old?.model
            details.serial = (target.serialIsRead ? details.serial : nil) ?? old?.serial ?? details.serial
            if target.kind == .accessory {
                let known = Set(old?.serial == details.serial ? old?.distinctIDs ?? [] : [])
                let distinct = (byName["\(target.kind.rawValue):\(details.name)"] ?? []).filter {
                    guard $0.id != target.id, let serial = details.serial else { return false }
                    return $0.serialIsRead ? $0.details.serial.map { $0 != serial } ?? false : known.contains($0.id)
                }
                // HomeKit may not list one for a while. Its id stays valid as long as the home has the same id.
                let unlisted = old?.homeID == details.homeID
                    ? known.filter { byID[Request(kind: .accessory, id: $0).storageKey] == nil } : []
                let ids = Set(distinct.map(\.id)).union(unlisted)
                details.distinctIDs = ids.isEmpty ? nil : ids.sorted()
            }
            let distinct = Set(details.distinctIDs ?? [])
            let earlier = remembered(target.kind, old?.lookalikeIDs ?? [], unless: { !couldBeSame(details, certain($0, details)) })
                .filter { $0 != target.id && !distinct.contains($0) }
            let current = candidates(target.kind, details).map(\.id).filter { $0 != target.id && !distinct.contains($0) }
            details.lookalikeIDs = Set(earlier + current).sorted()
            details.seenTogetherIDs = details.lookalikeIDs.isEmpty ? nil : details.lookalikeIDs
            outcomes[request] = .found(id: target.id, details: details)
        }
        return outcomes
    }

    /// Whether two sets of details could describe one object. A value that is unknown on
    /// either side, for example because HomeKit has not loaded it yet, rules nothing out.
    private static func couldBeSame(_ a: SavedReferenceDetails, _ b: SavedReferenceDetails) -> Bool {
        a.home == b.home && a.name == b.name && agree(a.room, b.room) && couldBeSameHardware(a, b)
    }

    /// The details that a user cannot change.
    private static func couldBeSameHardware(_ a: SavedReferenceDetails, _ b: SavedReferenceDetails) -> Bool {
        agree(a.manufacturer, b.manufacturer) && agree(a.model, b.model) && agree(a.serial, b.serial)
    }

    private static func agree(_ x: String?, _ y: String?) -> Bool { x == nil || y == nil || x == y }

    /// Every value must be equal, including the ones that are missing.
    private static func isExactMatch(
        _ saved: SavedReferenceDetails, _ live: SavedReferenceDetails, ignoringSerial: Bool = false
    ) -> Bool {
        saved.home == live.home && saved.name == live.name && saved.room == live.room
            && saved.manufacturer == live.manufacturer && saved.model == live.model
            && (ignoringSerial || saved.serial == live.serial)
    }
}
