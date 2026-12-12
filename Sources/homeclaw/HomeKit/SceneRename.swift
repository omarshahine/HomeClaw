import Foundation
import HomeKit

/// The `rename-scene` decision, kept apart from `HomeKitManager` so it can be
/// unit-tested without a live home. Generic over the scene type: the live path
/// passes `(HMActionSet, hidden)` entries, the demo path its fixtures, and tests
/// plain tuples.
///
/// HomeKit renames a scene in place with `HMActionSet.updateName`, so the scene
/// keeps its UUID and every automation, Siri phrase and Home app tile that points
/// at it keeps working.
enum SceneRename {
    /// Resolves `query` among `scenes`, checks `newName`, and calls `write` unless
    /// `dryRun`. Returns the `{old_name, new_name, id, home, dry_run}` result.
    ///
    /// - `query` matches by UUID (case-insensitive) first, then by name
    ///   (case-insensitive), across visible and hidden (trigger-owned) sets alike.
    /// - Several name matches throw `ambiguousScene` listing each UUID (#136).
    /// - A hidden, automation-owned set is refused (#62): it is not a scene in the
    ///   Home app, and only Apple's Home app may write it (docs/PRIVATE_API.md).
    /// - `newName` is checked by `problem(newName:currentName:otherSceneNames:)`
    ///   against every other set, hidden ones included. Character rules are left
    ///   to HomeKit; `write` should map its errors with `describeError`.
    @MainActor
    static func rename<Scene>(
        _ query: String,
        to newName: String,
        among scenes: [Scene],
        name: (Scene) -> String,
        id: (Scene) -> String,
        hidden: (Scene) -> Bool,
        homeName: String,
        dryRun: Bool,
        write: @MainActor (Scene) async throws -> Void
    ) async throws -> [String: Any] {
        let scene: Scene
        switch HomeKitManager.matchIdentifier(query, in: scenes, id: id, name: name) {
        case .found(let match):
            scene = match
        case .ambiguous(let matches):
            throw HomeKitManager.ControlError.ambiguousScene(
                query, candidates(matches.map { (name($0), id($0), hidden($0)) }))
        case .notFound:
            throw HomeKitManager.ControlError.sceneNotFound(query)
        }

        let oldName = name(scene)
        let sceneID = id(scene)
        if hidden(scene) {
            throw HomeKitManager.ControlError.invalidArgument(hiddenSceneMessage(name: oldName, id: sceneID))
        }
        let otherNames = scenes.filter { id($0) != sceneID }.map(name)
        if let problem = problem(newName: newName, currentName: oldName, otherSceneNames: otherNames) {
            throw HomeKitManager.ControlError.invalidArgument("\(problem) (scene '\(oldName)' in \(homeName))")
        }

        var result: [String: Any] = [
            "old_name": oldName,
            "new_name": newName,
            "id": sceneID,
            "home": homeName,
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }
        try await write(scene)
        result["dry_run"] = false
        return result
    }

    /// Why `newName` can't replace `currentName`, or nil if it can.
    ///
    /// - A blank name is refused.
    /// - The scene's current name is refused: HomeKit answers that rename with
    ///   `HMError.renameWithSimilarName`.
    /// - A name another action set in the home already uses (case-insensitively,
    ///   as lookups by name are), hidden automation-owned ones included, is
    ///   refused: two sets with one name make every later lookup by that name
    ///   ambiguous.
    ///
    /// Which characters a name may contain is HomeKit's call; its errors are
    /// rewritten by `describeError`. The message repeats only the caller's own
    /// name, never another scene's.
    static func problem(newName: String, currentName: String, otherSceneNames: [String]) -> String? {
        if newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "a scene name can't be blank"
        }
        if newName == currentName {
            return "'\(newName)' is already this scene's name; HomeKit refuses a rename to the same name"
        }
        if otherSceneNames.contains(where: { $0.localizedCaseInsensitiveCompare(newName) == .orderedSame }) {
            return "another scene (or automation-owned action set) is already named '\(newName)'; pick a name nothing else in the home uses"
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

    /// Rewrites the HomeKit errors a scene rename can hit into messages that name
    /// the HomeKit error, keeping HomeKit's own text. Any other error is returned
    /// unchanged.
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
            reason = "HomeKit refused '\(newName)' because something in this home already has a similar name (objectWithSimilarNameExists)"
        case .nameContainsProhibitedCharacters:
            reason = "HomeKit refused '\(newName)' because it contains characters HomeKit doesn't allow in names (nameContainsProhibitedCharacters)"
        case .nameDoesNotStartWithValidCharacters:
            reason = "HomeKit refused '\(newName)' because of the characters it starts with (nameDoesNotStartWithValidCharacters)"
        case .nameDoesNotEndWithValidCharacters:
            reason = "HomeKit refused '\(newName)' because of the characters it ends with (nameDoesNotEndWithValidCharacters)"
        default:
            return error
        }
        return HomeKitManager.ControlError.invalidArgument("\(reason). (\(nsError.localizedDescription))")
    }
}
