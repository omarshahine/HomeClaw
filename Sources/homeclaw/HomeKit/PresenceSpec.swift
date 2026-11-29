import Foundation
import HomeKit

/// A presence trigger event ("when anyone arrives home", "when the last person
/// leaves") as accepted by `automations create-presence`, the
/// `create_presence_automation` socket command and the MCP `create_presence`
/// action.
///
/// Wire format: `presence_event` is one of the canonical `Event` raw values
/// (aliases accepted, case-insensitive, `-` or space may replace `_`), and
/// `presence_users` is `home` (everyone who shares the home, the default) or
/// `current` (only the HomeKit user the app runs as).
///
/// The CLI mirrors this vocabulary in `CreatePresenceAutomation.canonicalPresence`
/// so bad input fails before the socket round-trip; this type is the source of
/// truth the socket and manager re-validate against.
struct PresenceSpec: Equatable {
    enum Event: String, CaseIterable {
        /// Every time someone arrives (`HMPresenceEventType.everyEntry`).
        case arrives
        /// Every time someone leaves (`.everyExit`).
        case leaves
        /// The first person arrives while nobody is home (`.firstEntry`).
        case firstArrives = "first_arrives"
        /// The last person leaves, so the home is empty (`.lastExit`).
        case lastLeaves = "last_leaves"

        var presenceEventType: HMPresenceEventType {
            switch self {
            case .arrives: return .everyEntry
            case .leaves: return .everyExit
            case .firstArrives: return .firstEntry
            case .lastLeaves: return .lastExit
            }
        }
    }

    enum Users: String, CaseIterable {
        /// Anyone who shares the home (`HMPresenceEventUserType.homeUsers`).
        case home
        /// Only the HomeKit user this app runs as (`.currentUser`).
        case current

        var presenceUserType: HMPresenceEventUserType {
            switch self {
            case .home: return .homeUsers
            case .current: return .currentUser
            }
        }
    }

    struct ParseError: Error, Equatable {
        let message: String
    }

    let event: Event
    let users: Users

    static let eventVocabulary = "arrives, leaves, first-arrives, last-leaves (aliases: anyone-arrives, anyone-leaves, every-entry, every-exit, first-entry, last-exit)"

    private static let eventAliases: [String: Event] = [
        "arrives": .arrives, "anyone_arrives": .arrives, "every_entry": .arrives,
        "leaves": .leaves, "anyone_leaves": .leaves, "every_exit": .leaves,
        "first_arrives": .firstArrives, "first_entry": .firstArrives,
        "last_leaves": .lastLeaves, "last_exit": .lastLeaves,
    ]

    private static let userAliases: [String: Users] = [
        "home": .home, "home_users": .home, "anyone": .home, "everyone": .home,
        "current": .current, "current_user": .current, "me": .current,
    ]

    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }

    /// Parse and validate an event/users pair. `users` nil or empty means `home`.
    static func parse(event rawEvent: String, users rawUsers: String?) throws -> PresenceSpec {
        let eventKey = normalize(rawEvent)
        guard !eventKey.isEmpty else {
            throw ParseError(message: "presence event is empty. Use one of: \(eventVocabulary).")
        }
        guard let event = eventAliases[eventKey] else {
            throw ParseError(message: "Invalid presence event '\(rawEvent)'. Use one of: \(eventVocabulary).")
        }
        let usersKey = rawUsers.map(normalize) ?? ""
        let users: Users
        if usersKey.isEmpty {
            users = .home
        } else if let parsed = userAliases[usersKey] {
            users = parsed
        } else {
            throw ParseError(message: "Invalid presence users '\(rawUsers ?? "")'. Use 'home' (anyone in the home) or 'current' (only you).")
        }
        if users == .current {
            if event == .firstArrives || event == .lastLeaves {
                throw ParseError(message: "'\(rawEvent)' needs users 'home': first/last only make sense across several people. For just you, use 'arrives' or 'leaves'.")
            }
            if eventKey.hasPrefix("anyone_") {
                throw ParseError(message: "'\(rawEvent)' means anyone in the home, which contradicts users 'current'. Use 'arrives' or 'leaves' with users 'current'.")
            }
        }
        return PresenceSpec(event: event, users: users)
    }

    func makeEvent() -> HMPresenceEvent {
        HMPresenceEvent(presenceEventType: event.presenceEventType, presenceUserType: users.presenceUserType)
    }

    /// Same text `automations list` renders for an existing presence trigger.
    var summary: String {
        AccessoryModel.presenceSummary(makeEvent())
    }

    /// Rewrite the HomeKit errors a presence trigger can hit into messages that
    /// say what to change. Presence triggers depend on the home's location and on
    /// the residents' devices sharing their location with the home hub.
    static func describeTriggerError(_ error: Error) -> Error {
        let nsError = error as NSError
        guard nsError.domain == HMErrorDomain, let code = HMError.Code(rawValue: nsError.code) else {
            return error
        }
        switch code {
        case .locationForHomeDisabled:
            return HomeKitManager.ControlError.writeFailed(
                "HomeKit refused the presence trigger because location is turned off for this home. Turn on location for this home in the Home app's Home Settings, then try again. (\(nsError.localizedDescription))")
        case .notAuthorizedForLocationServices:
            return HomeKitManager.ControlError.writeFailed(
                "HomeKit refused the presence trigger because location access is not authorized. Allow Location Services for the Home app on the iPhone that tracks your presence, and allow it for HomeClaw if macOS asks, then try again. (\(nsError.localizedDescription))")
        case .insufficientPrivileges:
            return HomeKitManager.ControlError.writeFailed(
                "HomeKit refused the presence trigger: your account can't add automations to this home. Ask the home owner to make you an admin (Home Settings > People > Allow Editing), then try again. (\(nsError.localizedDescription))")
        case .homeAccessNotAuthorized:
            return HomeKitManager.ControlError.writeFailed(
                "HomeKit access is not authorized for HomeClaw. Turn it on in System Settings > Privacy & Security > Home, then try again. (\(nsError.localizedDescription))")
        default:
            return error
        }
    }
}
