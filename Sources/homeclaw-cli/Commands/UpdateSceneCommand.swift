import ArgumentParser
import Foundation

struct UpdateScene: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update-scene",
        abstract:
            "Replace the actions on an existing scene in place (preserves UUID; automations remain wired)"
    )

    @Argument(help: "Path to JSON file with scene definition, or '-' to read from stdin")
    var file: String

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview changes without modifying the scene")
    var dryRun = false

    @Flag(name: .long, help: "Merge the supplied actions and preserve omitted actions.")
    var merge = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    var socketCommand: String { merge ? "patch_scene" : "update_scene" }

    static func sceneTarget(in parsed: [String: Any]) throws -> (id: String?, name: String?) {
        // Choose the field before casting so a malformed id cannot redirect the write by name.
        let key = parsed["id"] == nil ? "name" : "id"
        guard let target = parsed[key] as? String,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("Scene '\(key)' must be a non-empty string")
        }
        return (parsed["id"] as? String, parsed["name"] as? String)
    }

    func run() throws {
        let data = try readCommandInputData(file)
        guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let actions = try RowJSON.sceneActionRows(parsed["actions"])
        else {
            throw ValidationError(
                "JSON input must contain 'actions' array of "
                    + "{\"accessory\": \"...\", \"accessory_id\": \"optional UUID\", "
                    + "\"property\": \"...\", \"value\": \"...\"} objects "
                    + "('characteristic' is accepted as an alias for 'property'; optional "
                    + "'service_name', 'service_id', or 'service_index' picks one service), "
                    + "plus either 'id' (preferred) or 'name' to identify the scene"
            )
        }
        let (id, name) = try Self.sceneTarget(in: parsed)

        var args: [String: Any] = [
            "actions": actions,
            "dry_run": dryRun,
        ]
        if let id { args["id"] = id }
        if let name { args["name"] = name }
        if let home { args["home"] = home }

        let response = try SocketClient.sendAny(command: socketCommand, args: args)

        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let result = response.data?.value as? [String: Any] else {
            print("Done.")
            return
        }

        let isDryRun = result["dry_run"] as? Bool ?? false
        let sceneName = result["name"] as? String ?? name ?? id ?? "?"
        let sceneID = result["id"] as? String ?? id ?? "?"
        let homeName = result["home"] as? String ?? "?"
        let warnings = result["warnings"] as? [String] ?? []

        if isDryRun {
            let existingCount = result["existing_action_count"] as? Int ?? 0
            let resolvedCount = result["resolved_actions"] as? Int ?? 0
            print("DRY RUN — no changes made\n")
            print("Scene: \(sceneName) [\(sceneID)]")
            print("Home: \(homeName)")
            print("Existing actions:  \(existingCount)")
            print("Requested actions: \(resolvedCount)")

            if let actions = result["actions"] as? [[String: String]] {
                for action in actions {
                    let accessory = RowJSON.targetLabel(action)
                    let room = action["room"] ?? "?"
                    let characteristic = action["characteristic"] ?? "?"
                    let value = action["value"] ?? "?"
                    print("  \(accessory) (\(room)): \(characteristic) = \(value)")
                }
            }
        } else {
            let removed = result["removed_action_count"] as? Int ?? 0
            let added = result["added_action_count"] as? Int ?? 0
            let updated = result["updated_action_count"] as? Int ?? 0
            print(
                "Updated scene '\(sceneName)' in \(homeName): added \(added), updated \(updated), removed \(removed) action(s)"
            )
            print("UUID preserved: \(sceneID)")
        }

        if !warnings.isEmpty {
            print("\nWarnings:")
            for warning in warnings {
                print("  ⚠ \(warning)")
            }
        }
    }
}
