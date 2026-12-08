import ArgumentParser
import Foundation

struct RenameScene: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename-scene",
        abstract: "Rename a HomeKit scene, keeping its UUID",
        discussion: """
            Renames the scene in place, so automations, Siri and Home app tiles that use
            it keep working. A name shared by several scenes is refused with their UUIDs;
            pass the UUID instead. Hidden, automation-owned action sets (shown with
            "hidden": true in `scenes --json`) can't be renamed: only Apple's Home app can
            change them.
            """
    )

    @Argument(help: "Scene name or UUID")
    var scene: String

    @Argument(help: "New name for the scene")
    var newName: String

    @Option(name: .long, help: "Home name or UUID (defaults to primary home)")
    var home: String?

    @Flag(name: .long, help: "Preview changes without applying")
    var dryRun = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        if let err = validateInput(scene, label: "scene") { throw ValidationError(err) }
        if let err = validateInput(newName, label: "new name") { throw ValidationError(err) }

        var args: [String: Any] = ["id": scene, "new_name": newName, "dry_run": dryRun]
        if let home { args["home_id"] = home }

        let response = try SocketClient.sendAny(command: "rename_scene", args: args)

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
        print(Self.summary(result))
    }

    /// One-line human summary of a `rename_scene` result.
    static func summary(_ result: [String: Any]) -> String {
        let oldName = result["old_name"] as? String ?? "?"
        let renamedTo = result["new_name"] as? String ?? "?"
        let isDryRun = result["dry_run"] as? Bool ?? false
        return isDryRun
            ? "DRY RUN — would rename scene '\(oldName)' → '\(renamedTo)'"
            : "Renamed scene '\(oldName)' → '\(renamedTo)'"
    }
}
