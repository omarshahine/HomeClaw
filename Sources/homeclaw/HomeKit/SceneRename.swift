import Foundation
import HomeKit

/// Pure rules for `rename-scene`, kept apart from `HomeKitManager` so they can be
/// unit-tested without a live home.
///
/// HomeKit renames a scene in place with `HMActionSet.updateName`, so the scene
/// keeps its UUID and every automation, Siri phrase and Home app tile that points
/// at it keeps working. These checks catch the names HomeKit would refuse before
/// anything is written, so a `--dry-run` reports them too.
enum SceneRename {
    /// Why `newName` can't replace `currentName`, or nil if it can.
    ///
    /// - A blank name is refused.
    /// - The scene's current name is refused: HomeKit answers that rename with
    ///   `HMError.renameWithSimilarName`.
    /// - A name another scene in the home already uses (case-insensitively, as
    ///   lookups by name are) is refused: two scenes with one name make every
    ///   later lookup by that name ambiguous.
    /// - HomeKit requires names to start with a letter or a number and to end
    ///   with a letter, a number or a period, so `Lights (2)` or ` Lights` are
    ///   refused here rather than by HomeKit after the request is sent.
    ///
    /// The message repeats only the caller's own name, never another scene's.
    static func problem(newName: String, currentName: String, otherSceneNames: [String]) -> String? {
        if newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "a scene name can't be blank"
        }
        if newName == currentName {
            return "'\(newName)' is already this scene's name; HomeKit refuses a rename to the same name"
        }
        if otherSceneNames.contains(where: { $0.localizedCaseInsensitiveCompare(newName) == .orderedSame }) {
            return "another scene is already named '\(newName)'; pick a name no other scene uses"
        }
        if let first = newName.first, !(first.isLetter || first.isNumber) {
            return "HomeKit requires a scene name to start with a letter or a number; '\(newName)' starts with '\(first)'"
        }
        if let last = newName.last, !(last.isLetter || last.isNumber || last == ".") {
            return "HomeKit requires a scene name to end with a letter, a number or a period; '\(newName)' ends with '\(last)'"
        }
        return nil
    }

    /// Error for a trigger-owned (hidden) action set. Those sets belong to one
    /// automation, have no tile in the Home app, and HomeKit only lets Apple's Home
    /// app write them (docs/PRIVATE_API.md), so HomeClaw never tries.
    static func hiddenSceneMessage(name: String, id: String) -> String {
        "'\(name)' (\(id)) is a hidden, automation-owned action set, not a scene: it has no tile in the Home app "
            + "and only Apple's Home app can change it. Rename the automation instead "
            + "('automations edit <automation> --name <new name>'), or rename a visible scene."
    }

    /// Candidate lines for an ambiguous scene name, marking automation-owned sets
    /// so the caller can tell which UUID is the visible scene.
    static func candidates(_ matches: [(name: String, id: String, hidden: Bool)]) -> String {
        HomeKitManager.formatCandidates(matches.map { match in
            (match.hidden ? "\(match.name) [hidden, automation-owned]" : match.name, match.id)
        })
    }

    /// Rewrites the HomeKit errors a scene rename can hit into messages that say
    /// what to change. Any other error is returned unchanged.
    static func describeError(_ error: Error, newName: String) -> Error {
        let nsError = error as NSError
        guard nsError.domain == HMErrorDomain, let code = HMError.Code(rawValue: nsError.code) else {
            return error
        }
        let reason: String
        switch code {
        case .renameWithSimilarName:
            reason = "HomeKit refused '\(newName)' because it is the same as, or too similar to, the scene's current name (renameWithSimilarName)"
        case .objectWithSimilarNameExistsInHome, .objectWithSimilarNameExists:
            reason = "HomeKit refused '\(newName)' because something in this home already has a similar name"
        case .nameContainsProhibitedCharacters:
            reason = "HomeKit refused '\(newName)' because it contains characters HomeKit doesn't allow in names"
        case .nameDoesNotStartWithValidCharacters:
            reason = "HomeKit refused '\(newName)': a name must start with a letter or a number"
        case .nameDoesNotEndWithValidCharacters:
            reason = "HomeKit refused '\(newName)': a name must end with a letter or a number"
        default:
            return error
        }
        return HomeKitManager.ControlError.invalidArgument("\(reason). (\(nsError.localizedDescription))")
    }
}
