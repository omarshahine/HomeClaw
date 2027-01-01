import ArgumentParser
import Foundation
import Testing
@testable import homeclaw_cli

// Argument-parsing contract tests for every homeclaw-cli command.
//
// These assert the CLI's *surface*: which arguments are required, what the
// long-flag names resolve to, default values, and multi-value parsing. They run
// without a socket (parse stops before run()), so they cover the one layer that
// is testable in CI today. A failure here means a refactor silently changed the
// public CLI contract — e.g. renamed a flag an agent or script depends on.
//
// Commands whose validation lives in a validate() hook or a static helper are
// covered more deeply elsewhere (AddConditionTests, CreateTimeTests,
// AutomationsHelperTests). Here we focus on parse-time structure.

// MARK: - Read commands

@Suite("list / get / search / status parsing")
struct ReadCommandParsingTests {
    @Test func energy() throws {
        let cmd = try Energy.parse(["Desk Plug", "--home", "Cabin", "--watch", "5", "--json"])
        #expect(cmd.accessory == "Desk Plug")
        #expect(cmd.home == "Cabin")
        #expect(cmd.watch == 5)
        #expect(cmd.json)
        #expect(try Energy.parse(["Plug"]).watch == nil)
        #expect(throws: Error.self) { try Energy.parse(["Plug", "--watch", "0"]) }
        #expect(throws: Error.self) { try Energy.parse([" "]) }
        #expect(throws: Error.self) { try Energy.parse([]) }
    }

    @Test func energyShowsRelayAndWattsSeparately() throws {
        var snapshot: [String: Any] = ["name": "Plug", "observed_at": "2026-10-01T12:00:00.000Z"]
        snapshot["endpoints"] = [["endpoint": 1, "on": true, "active_power_w": 0, "voltage_v": 119.5]]
        let text = try Energy.format(snapshot)
        #expect(text.contains("Endpoint 1: On  0 W  119.5 V"))
        #expect(!text.contains("kWh"))
        let line = try Energy.format(snapshot, json: true)
        #expect(!line.contains("\n"))
        #expect(line.contains(#""active_power_w":0"#))
        #expect(line.contains(#""on":true"#))
        snapshot["endpoints"] = [["endpoint": 1, "on": true]]
        #expect(throws: CommandFailure.self) { try Energy.format(snapshot) }
        #expect(throws: CommandFailure.self) { try Energy.format(snapshot, json: true) }
    }

    @Test func energyWatchStaysOnTheFirstMeterAndStopsOnFailure() throws {
        func response(_ json: String) throws -> SocketClient.CLIResponse {
            try JSONDecoder().decode(SocketClient.CLIResponse.self, from: Data(json.utf8))
        }
        let meter = "11111111-1111-1111-1111-111111111111"
        let home = "22222222-2222-2222-2222-222222222222"
        var responses = try [
            response(#"{"success":true,"data":{"id":"\#(meter)","home_id":"\#(home)","name":"Desk Plug","#
                + #""observed_at":"2026-10-01T12:00:00.000Z","endpoints":[{"endpoint":1,"active_power_w":5}]}}"#),
            response(#"{"success":false,"error":"Meter offline"}"#),
        ]
        var requests: [[String: String]] = []
        var lines: [String] = []
        var sleeps: [TimeInterval] = []
        let cmd = try Energy.parse(["Desk Plug", "--home", "Cabin", "--watch", "5", "--json"])
        do {
            try cmd.run(
                send: { args in
                    requests.append(args)
                    guard !responses.isEmpty else { throw CommandFailure("Polled after a failure") }
                    return responses.removeFirst()
                },
                emit: { lines.append($0) },
                sleep: { sleeps.append($0) })
            Issue.record("A failed read must end the watch")
        } catch let error as CommandFailure {
            #expect(error.message == "Meter offline")
        }
        #expect(requests == [["id": "Desk Plug", "home_id": "Cabin"], ["id": meter, "home_id": home]])
        #expect(lines.count == 1)
        #expect(sleeps == [5])
    }

    @Test func energyWatchStopsBeforeItShowsAnotherMeter() throws {
        func response(_ ids: String) throws -> SocketClient.CLIResponse {
            try JSONDecoder().decode(SocketClient.CLIResponse.self, from: Data((#"{"success":true,"data":{\#(ids)"#
                + #""name":"Desk Plug","observed_at":"2026-10-01T12:00:00.000Z","#
                + #""endpoints":[{"endpoint":1,"active_power_w":5}]}}"#).utf8))
        }
        let first = #""id":"METER-1","home_id":"HOME-1","#
        for (other, message) in [
            (#""id":"METER-2","home_id":"HOME-1","#, "A different meter answered"),
            (#""id":"METER-1","home_id":"HOME-2","#, "A different meter answered"),
            (#""home_id":"HOME-1","#, "Missing meter identity"),
        ] {
            var responses = try [response(first), response(first), response(other)]
            var lines = 0
            do {
                try Energy.parse(["Desk Plug", "--watch", "5"]).run(
                    send: { _ in
                        guard !responses.isEmpty else { throw CommandFailure("Polled after a change") }
                        return responses.removeFirst()
                    },
                    emit: { _ in lines += 1 }, sleep: { _ in })
                Issue.record("Another meter must end the watch")
            } catch let error as CommandFailure {
                #expect(error.message == message)
            }
            #expect(lines == 2)
        }
    }

    @Test("list takes optional --room and --category filters")
    func list() throws {
        let cmd = try List.parse(["--room", "Kitchen", "--category", "lightbulb", "--json"])
        #expect(cmd.room == "Kitchen")
        #expect(cmd.category == "lightbulb")
        #expect(cmd.json == true)
    }

    @Test("list takes optional --home")
    func listHome() throws {
        let cmd = try List.parse(["--home", "Tranquility", "--room", "Kitchen"])
        #expect(cmd.home == "Tranquility")
        #expect(cmd.room == "Kitchen")
        #expect(try List.parse([]).home == nil)
    }

    @Test("list parses with no arguments (all filters optional)")
    func listBare() throws {
        let cmd = try List.parse([])
        #expect(cmd.room == nil)
        #expect(cmd.category == nil)
        #expect(cmd.home == nil)
        #expect(cmd.json == false)
    }

    // Regression for issue #72: the --category filter must be applied regardless
    // of output format. Previously the JSON path returned the raw, unfiltered
    // payload while only the text path filtered.
    @Test("list --category filter applies (used by both text and JSON output)")
    func listCategoryFilter() {
        let accessories: [[String: Any]] = [
            ["name": "Garage", "category": "garage_door"],
            ["name": "Lamp", "category": "lightbulb"],
            ["name": "Other Garage", "category": "Garage_Door"], // case-insensitive
        ]

        let filtered = List.filterByCategory(accessories, category: "garage_door")
        #expect(filtered.count == 2)
        #expect(filtered.allSatisfy { ($0["category"] as? String)?.lowercased() == "garage_door" })

        // No category → unchanged passthrough.
        let unfiltered = List.filterByCategory(accessories, category: nil)
        #expect(unfiltered.count == 3)

        // Non-matching category → empty.
        #expect(List.filterByCategory(accessories, category: "thermostat").isEmpty)
    }

    @Test("get requires an accessory positional and exposes --no-refresh")
    func get() throws {
        let cmd = try Get.parse(["Floor Lamp", "--no-refresh"])
        #expect(cmd.accessory == "Floor Lamp")
        #expect(cmd.noRefresh == true)
        #expect(cmd.json == false)
    }

    @Test("get takes optional --home")
    func getHome() throws {
        let cmd = try Get.parse(["Floor Lamp", "--home", "Cabin"])
        #expect(cmd.accessory == "Floor Lamp")
        #expect(cmd.home == "Cabin")
        #expect(try Get.parse(["Floor Lamp"]).home == nil)
    }

    @Test("get without an accessory is rejected")
    func getMissingAccessory() {
        #expect(throws: (any Error).self) { _ = try Get.parse([]) }
    }

    @Test("search requires a query and takes optional --category")
    func search() throws {
        let cmd = try Search.parse(["lamp", "--category", "lightbulb"])
        #expect(cmd.query == "lamp")
        #expect(cmd.category == "lightbulb")
    }

    @Test("search takes optional --home")
    func searchHome() throws {
        #expect(try Search.parse(["lamp", "--home", "Cabin"]).home == "Cabin")
        #expect(try Search.parse(["lamp"]).home == nil)
    }

    @Test("search without a query is rejected")
    func searchMissingQuery() {
        #expect(throws: (any Error).self) { _ = try Search.parse([]) }
    }

    @Test("status takes only --json")
    func status() throws {
        #expect(try Status.parse([]).json == false)
        #expect(try Status.parse(["--json"]).json == true)
    }
}

// MARK: - set

@Suite("set parsing")
struct SetCommandParsingTests {
    @Test("three positionals required: accessory, characteristic, value")
    func validSet() throws {
        let cmd = try Set.parse(["Floor Lamp", "power", "on"])
        #expect(cmd.accessory == "Floor Lamp")
        #expect(cmd.characteristic == "power")
        #expect(cmd.value == "on")
        #expect(cmd.dryRun == false)
    }

    @Test("--service-type and --dry-run are parsed")
    func optionalFlags() throws {
        let cmd = try Set.parse(["Lamp", "brightness", "50", "--service-type", "uuid-123", "--dry-run", "--json"])
        #expect(cmd.serviceType == "uuid-123")
        #expect(cmd.dryRun == true)
        #expect(cmd.json == true)
    }

    @Test("set takes optional --home")
    func setHome() throws {
        let cmd = try Set.parse(["Lamp", "power", "on", "--home", "Cabin"])
        #expect(cmd.home == "Cabin")
        #expect(try Set.parse(["Lamp", "power", "on"]).home == nil)
    }

    @Test("missing value positional rejected")
    func missingValue() {
        #expect(throws: (any Error).self) { _ = try Set.parse(["Lamp", "power"]) }
    }

    // Regression for issue #85: every channel of a multi-gang switch shares one
    // service type, so --service-type alone can't pick a channel. --service-name
    // and --service-index are the selectors that can.
    @Test("--service-name and --service-index are parsed")
    func perServiceSelectors() throws {
        let cmd = try Set.parse(["Wall Switch", "power", "true", "--service-name", "Pendentes", "--service-index", "3"])
        #expect(cmd.serviceName == "Pendentes")
        #expect(cmd.serviceIndex == 3)
        #expect(cmd.serviceType == nil)
    }

    @Test("service selectors default to nil")
    func selectorsDefaultNil() throws {
        let cmd = try Set.parse(["Lamp", "power", "on"])
        #expect(cmd.serviceName == nil)
        #expect(cmd.serviceIndex == nil)
    }

    // The ambiguity error tells users to retry with service_id, so the flag it names
    // has to exist and resolve to exactly that spelling.
    @Test("--service-id is parsed")
    func serviceIDSelector() throws {
        let cmd = try Set.parse(["Wall Switch", "power", "true", "--service-id", "B3E0-UUID"])
        #expect(cmd.serviceID == "B3E0-UUID")
        #expect(cmd.serviceName == nil)
    }

    @Test("--service-index rejects non-numeric input")
    func serviceIndexMustBeNumeric() {
        #expect(throws: (any Error).self) {
            _ = try Set.parse(["Lamp", "power", "on", "--service-index", "first"])
        }
    }

    // Verification is on by default; --no-verify is the opt-out for accessories whose
    // readback is unreliable.
    @Test("--no-verify defaults off and parses")
    func noVerifyFlag() throws {
        #expect(try Set.parse(["Lamp", "power", "on"]).noVerify == false)
        #expect(try Set.parse(["Lamp", "power", "on", "--no-verify"]).noVerify == true)
    }
}

// MARK: - scenes

@Suite("scene command parsing")
struct SceneCommandParsingTests {
    @Test("scenes list takes optional --json and --home")
    func scenes() throws {
        #expect(try Scenes.parse(["--json"]).json == true)
        #expect(try Scenes.parse(["--home", "Cabin"]).home == "Cabin")
        #expect(try Scenes.parse([]).home == nil)
    }

    @Test("trigger requires a scene positional and takes optional --home")
    func trigger() throws {
        let bare = try Trigger.parse(["Good Night"])
        #expect(bare.scene == "Good Night")
        #expect(bare.home == nil)
        #expect(try Trigger.parse(["Good Night", "--home", "Cabin"]).home == "Cabin")
        #expect(throws: (any Error).self) { _ = try Trigger.parse([]) }
    }

    @Test("get-scene requires a scene and takes --home")
    func getScene() throws {
        let cmd = try GetScene.parse(["Movie Time", "--home", "My Home"])
        #expect(cmd.scene == "Movie Time")
        #expect(cmd.home == "My Home")
    }

    @Test("import-scene requires a file path and defaults dry-run off")
    func importScene() throws {
        let cmd = try ImportScene.parse(["/tmp/scene.json"])
        #expect(cmd.file == "/tmp/scene.json")
        #expect(cmd.dryRun == false)
    }

    @Test("update-scene requires a file path")
    func updateScene() throws {
        #expect(try UpdateScene.parse(["/tmp/s.json", "--dry-run"]).dryRun == true)
        #expect(throws: (any Error).self) { _ = try UpdateScene.parse([]) }
    }

    @Test("delete-scene requires a name")
    func deleteScene() throws {
        #expect(try DeleteScene.parse(["Old Scene"]).name == "Old Scene")
        #expect(throws: (any Error).self) { _ = try DeleteScene.parse([]) }
    }
}

// MARK: - events / webhook-log (numeric + since options)

@Suite("events / webhook-log parsing")
struct EventsParsingTests {
    @Test("events defaults limit to 50 and parses --type / --since")
    func events() throws {
        let cmd = try Events.parse(["--limit", "10", "--type", "scene_triggered", "--since", "1h"])
        #expect(cmd.limit == 10)
        #expect(cmd.type == "scene_triggered")
        #expect(cmd.since == "1h")
    }

    @Test("events limit default is 50 when omitted")
    func eventsDefaultLimit() throws {
        #expect(try Events.parse([]).limit == 50)
    }

    @Test("non-integer --limit is rejected by the parser")
    func eventsBadLimit() {
        #expect(throws: (any Error).self) { _ = try Events.parse(["--limit", "lots"]) }
    }

    @Test("webhook-log list parses limit/outcome/since")
    func webhookLogList() throws {
        let cmd = try WebhookLog.List.parse(["--limit", "5", "--outcome", "failed", "--since", "2d"])
        #expect(cmd.limit == 5)
        #expect(cmd.outcome == "failed")
        #expect(cmd.since == "2d")
    }

    @Test("webhook-log stats and purge take minimal arguments")
    func webhookLogStatsPurge() throws {
        #expect(try WebhookLog.Stats.parse(["--json"]).json == true)
        _ = try WebhookLog.Purge.parse([]) // no throw
    }
}

// MARK: - device-map (enum-typed option)

@Suite("device-map parsing")
struct DeviceMapParsingTests {
    @Test("--format maps onto the OutputFormat enum")
    func format() throws {
        #expect(try DeviceMapCmd.parse(["--format", "json"]).format == .json)
        #expect(try DeviceMapCmd.parse(["--format", "md"]).format == .md)
        #expect(try DeviceMapCmd.parse(["--format", "agent"]).format == .agent)
    }

    @Test("an unknown --format value is rejected")
    func badFormat() {
        #expect(throws: (any Error).self) { _ = try DeviceMapCmd.parse(["--format", "yaml"]) }
    }

    @Test("--output (-o) sets the destination file; defaults to nil")
    func output() throws {
        #expect(try DeviceMapCmd.parse(["-o", "/tmp/map.txt"]).output == "/tmp/map.txt")
        #expect(try DeviceMapCmd.parse([]).output == nil)
    }

    @Test("device-map takes optional --home")
    func home() throws {
        #expect(try DeviceMapCmd.parse(["--home", "Cabin"]).home == "Cabin")
        #expect(try DeviceMapCmd.parse([]).home == nil)
    }
}

// MARK: - hot-path --home (parity with structure/automations)

@Suite("hot-path --home parsing")
struct HotPathHomeParsingTests {
    // Mirrors "--home is honoured across structure commands" / automations list:
    // every day-to-day command that now forwards home_id must accept --home and
    // default it to nil. Parse-only — run() talks to the socket (app target).
    @Test("--home is honoured across hot-path commands")
    func homeOption() throws {
        #expect(try List.parse(["--home", "Cabin"]).home == "Cabin")
        #expect(try Get.parse(["Lamp", "--home", "Cabin"]).home == "Cabin")
        #expect(try Set.parse(["Lamp", "power", "on", "--home", "Cabin"]).home == "Cabin")
        #expect(try Search.parse(["lamp", "--home", "Cabin"]).home == "Cabin")
        #expect(try Scenes.parse(["--home", "Cabin"]).home == "Cabin")
        #expect(try Trigger.parse(["Good Night", "--home", "Cabin"]).home == "Cabin")
        #expect(try DeviceMapCmd.parse(["--home", "Cabin"]).home == "Cabin")
    }

    @Test("--home defaults to nil on hot-path commands")
    func homeDefaultsNil() throws {
        #expect(try List.parse([]).home == nil)
        #expect(try Get.parse(["Lamp"]).home == nil)
        #expect(try Set.parse(["Lamp", "power", "on"]).home == nil)
        #expect(try Search.parse(["lamp"]).home == nil)
        #expect(try Scenes.parse([]).home == nil)
        #expect(try Trigger.parse(["Good Night"]).home == nil)
        #expect(try DeviceMapCmd.parse([]).home == nil)
    }
}

// MARK: - structure mutation: rooms / zones / rename / remove

@Suite("structure command parsing")
struct StructureCommandParsingTests {
    @Test("create-room / create-zone take a name and default dry-run off")
    func create() throws {
        #expect(try CreateRoom.parse(["Garage"]).name == "Garage")
        #expect(try CreateZone.parse(["Upstairs"]).name == "Upstairs")
        #expect(try CreateRoom.parse(["Garage"]).dryRun == false)
    }

    @Test("rename takes accessory + new name")
    func rename() throws {
        let cmd = try Rename.parse(["Old", "New", "--dry-run"])
        #expect(cmd.accessory == "Old")
        #expect(cmd.newName == "New")
        #expect(cmd.dryRun == true)
    }

    @Test("rename targets one service (gang) with the service selectors")
    func renameService() throws {
        let cmd = try Rename.parse(["Downlight 1", "Downlight 2", "--service-name", "Switch 2", "--service-index", "2", "--service-id", "ABC", "--service-type", "T"])
        #expect(cmd.serviceName == "Switch 2")
        #expect(cmd.serviceIndex == 2)
        #expect(cmd.serviceID == "ABC")
        #expect(cmd.serviceType == "T")
        let bare = try Rename.parse(["Old", "New"])
        #expect(bare.serviceName == nil && bare.serviceIndex == nil && bare.serviceID == nil && bare.serviceType == nil)
        #expect(throws: (any Error).self) { _ = try Rename.parse(["Old", "New", "--service-index", "two"]) }
        #expect(throws: (any Error).self) { _ = try Rename.parse(["Old", "New", "--service-index", "0"]) }
        #expect(throws: (any Error).self) { _ = try Rename.parse(["Old", "New", "--service-index", "-1"]) }
    }

    @Test("set-display-as takes accessory + value, with service selectors")
    func setDisplayAs() throws {
        let cmd = try SetDisplayAs.parse(["Fan", "fan", "--service-index", "1", "--dry-run", "--home", "Lounge"])
        #expect(cmd.accessory == "Fan")
        #expect(cmd.displayAs == .fan)
        #expect(cmd.serviceIndex == 1)
        #expect(cmd.dryRun == true)
        #expect(cmd.home == "Lounge")
        #expect(throws: (any Error).self) { _ = try SetDisplayAs.parse(["Fan"]) }
        for value in ["light", "fan", "switch", "outlet", "default"] {
            #expect(try SetDisplayAs.parse(["Fan", value]).displayAs.rawValue == value)
        }
        // A bad value is a usage error (exit 64), not a runtime failure from the app.
        #expect(throws: (any Error).self) { _ = try SetDisplayAs.parse(["Fan", "thermostat"]) }
        #expect(throws: (any Error).self) { _ = try SetDisplayAs.parse(["Fan", "fan", "--service-index", "0"]) }
    }

    @Test("groups defaults to list and parses every subcommand")
    func groups() throws {
        #expect(try GroupsList.parse(["--home", "Lounge", "--json"]).home == "Lounge")
        let create = try GroupsCreate.parse(["Ceiling", "Downlight 1", "ABC-123", "--allow-mixed", "--dry-run"])
        #expect(create.name == "Ceiling")
        #expect(create.members == ["Downlight 1", "ABC-123"])
        #expect(create.allowMixed == true)
        #expect(create.options.dryRun == true)
        #expect(try GroupsAdd.parse(["Ceiling", "Stairs LED"]).members == ["Stairs LED"])
        #expect(try GroupsRemove.parse(["Ceiling", "Stairs LED"]).group == "Ceiling")
        #expect(try GroupsRename.parse(["Ceiling", "Lounge"]).newName == "Lounge")
        #expect(try GroupsDelete.parse(["Lounge", "--home", "Cabin"]).options.home == "Cabin")
    }

    @Test("groups create/add/remove require at least one member")
    func groupsNeedMembers() {
        #expect(throws: (any Error).self) { _ = try GroupsCreate.parse(["Ceiling"]) }
        #expect(throws: (any Error).self) { _ = try GroupsAdd.parse(["Ceiling"]) }
        #expect(throws: (any Error).self) { _ = try GroupsRemove.parse(["Ceiling"]) }
        #expect(throws: (any Error).self) { _ = try GroupsRename.parse(["Ceiling"]) }
    }

    @Test("--allow-mixed exists only where members are combined (create/add)")
    func groupsAllowMixedScope() {
        #expect(throws: (any Error).self) { _ = try GroupsRemove.parse(["Ceiling", "Lamp", "--allow-mixed"]) }
        #expect(throws: (any Error).self) { _ = try GroupsRename.parse(["Ceiling", "Lounge", "--allow-mixed"]) }
        #expect(throws: (any Error).self) { _ = try GroupsDelete.parse(["Ceiling", "--allow-mixed"]) }
    }

    @Test("positionals after -- may start with a dash; flags before it still parse")
    func groupsDashPositionals() throws {
        // The OpenClaw tool puts every positional after --, so free-text group names,
        // new names, and members like "-Lamp" or "--json" are never read as flags.
        let add = try GroupsAdd.parse(["--dry-run", "--json", "--", "Ceiling", "-Lamp", "--dry-run"])
        #expect(add.group == "Ceiling")
        #expect(add.members == ["-Lamp", "--dry-run"])
        #expect(add.options.dryRun == true)
        #expect(add.options.json == true)

        let create = try GroupsCreate.parse(["--allow-mixed", "--", "-Ceiling", "Lamp"])
        #expect(create.name == "-Ceiling")
        #expect(create.allowMixed == true)

        let rename = try GroupsRename.parse(["--", "Ceiling", "-1"])
        #expect(rename.newName == "-1")

        let delete = try GroupsDelete.parse(["--dry-run", "--", "--json"])
        #expect(delete.group == "--json")
        #expect(delete.options.dryRun == true)
        #expect(delete.options.json == false)
    }

    @Test("rename-room takes room + new name")
    func renameRoom() throws {
        let cmd = try RenameRoom.parse(["Den", "Office"])
        #expect(cmd.room == "Den")
        #expect(cmd.newName == "Office")
    }

    @Test("remove-room / remove-zone / remove-accessory take one positional")
    func removeSingles() throws {
        #expect(try RemoveRoom.parse(["Den"]).room == "Den")
        #expect(try RemoveZone.parse(["Upstairs"]).zone == "Upstairs")
        #expect(try RemoveAccessory.parse(["Lamp"]).accessory == "Lamp")
    }

    @Test("add-room-to-zone / remove-room-from-zone take room + zone")
    func zoneMembership() throws {
        let add = try AddRoomToZone.parse(["Kitchen", "Downstairs"])
        #expect(add.room == "Kitchen")
        #expect(add.zone == "Downstairs")
        let remove = try RemoveRoomFromZone.parse(["Kitchen", "Downstairs"])
        #expect(remove.room == "Kitchen")
        #expect(remove.zone == "Downstairs")
    }

    @Test("assign-rooms takes a JSON file path")
    func assignRooms() throws {
        #expect(try AssignRooms.parse(["/tmp/assign.json"]).file == "/tmp/assign.json")
        #expect(throws: (any Error).self) { _ = try AssignRooms.parse([]) }
    }

    @Test("rename-scene takes scene + new name, with --home / --dry-run / --json")
    func renameScene() throws {
        let cmd = try RenameScene.parse(["Movie Time", "Movie Night", "--home", "Cabin", "--dry-run", "--json"])
        #expect(cmd.scene == "Movie Time")
        #expect(cmd.newName == "Movie Night")
        #expect(cmd.home == "Cabin")
        #expect(cmd.dryRun == true)
        #expect(cmd.json == true)

        let plain = try RenameScene.parse(["Movie Time", "Movie Night"])
        #expect(plain.home == nil)
        #expect(plain.dryRun == false)
        #expect(plain.json == false)

        let escaped = try RenameScene.parse(["--dry-run", "--json", "--", "-Movie Time", "-Movie Night"])
        #expect(escaped.scene == "-Movie Time")
        #expect(escaped.newName == "-Movie Night")
        #expect(escaped.dryRun)
        #expect(escaped.json)
    }

    @Test("rename-scene requires both positionals")
    func renameSceneMissingArg() {
        #expect(throws: (any Error).self) { _ = try RenameScene.parse([]) }
        #expect(throws: (any Error).self) { _ = try RenameScene.parse(["Movie Time"]) }
        #expect(throws: (any Error).self) { _ = try RenameScene.parse(["A", "B", "C"]) }
    }

    @Test("rename-scene summary reads old_name / new_name / dry_run")
    func renameSceneSummary() {
        #expect(RenameScene.summary(["old_name": "Movie Time", "new_name": "Movie Night", "dry_run": false])
            == "Renamed scene 'Movie Time' → 'Movie Night'")
        #expect(RenameScene.summary(["old_name": "Movie Time", "new_name": "Movie Night", "dry_run": true])
            == "DRY RUN — would rename scene 'Movie Time' → 'Movie Night'")
        #expect(RenameScene.summary([:]) == "Renamed scene '?' → '?'")
    }

    @Test("rename-room requires both positionals")
    func renameRoomMissingArg() {
        #expect(throws: (any Error).self) { _ = try RenameRoom.parse(["Den"]) }
    }

    @Test("--home is honoured across structure commands")
    func homeOption() throws {
        #expect(try CreateRoom.parse(["Garage", "--home", "Cabin"]).home == "Cabin")
        #expect(try RemoveZone.parse(["Z", "--home", "Cabin"]).home == "Cabin")
    }
}

// MARK: - config (all-optional surface)

@Suite("config parsing")
struct ConfigParsingTests {
    @Test("config parses with no arguments (show mode)")
    func bare() throws {
        let cmd = try Config.parse([])
        #expect(cmd.defaultHome == nil)
        #expect(cmd.clear == false)
        #expect(cmd.webhookTest == false)
        #expect(cmd.listDevices == false)
    }

    @Test("home/filter/allowlist options parse")
    func settings() throws {
        let cmd = try Config.parse([
            "--default-home", "My Home",
            "--filter-mode", "allowlist",
            "--allow-accessories", "id1,id2",
        ])
        #expect(cmd.defaultHome == "My Home")
        #expect(cmd.filterMode == "allowlist")
        #expect(cmd.allowAccessories == "id1,id2")
    }

    @Test("webhook options and flags parse")
    func webhook() throws {
        let cmd = try Config.parse([
            "--webhook-url", "http://127.0.0.1:18789",
            "--webhook-token", "secret",
            "--webhook-enabled", "true",
        ])
        #expect(cmd.webhookURL == "http://127.0.0.1:18789")
        #expect(cmd.webhookToken == "secret")
        #expect(cmd.webhookEnabled == "true")
    }

    @Test("standalone flags parse: --clear, --webhook-test, --webhook-reset, --list-devices")
    func flags() throws {
        #expect(try Config.parse(["--clear"]).clear == true)
        #expect(try Config.parse(["--webhook-test"]).webhookTest == true)
        #expect(try Config.parse(["--webhook-reset"]).webhookReset == true)
        #expect(try Config.parse(["--list-devices"]).listDevices == true)
    }
}

// MARK: - triggers (webhook routing)

@Suite("triggers parsing")
struct TriggersParsingTests {
    @Test("triggers list takes only --json")
    func list() throws {
        #expect(try ListTriggers.parse(["--json"]).json == true)
    }

    @Test("add requires --label and parses routing options")
    func add() throws {
        let cmd = try AddTrigger.parse([
            "--label", "Front door opened",
            "--accessory-id", "uuid-1",
            "--characteristic", "contact_state",
            "--value", "open",
            "--action", "agent",
            "--agent-prompt", "Someone is at the door",
            "--agent-deliver",
        ])
        #expect(cmd.label == "Front door opened")
        #expect(cmd.accessoryId == "uuid-1")
        #expect(cmd.characteristic == "contact_state")
        #expect(cmd.value == "open")
        #expect(cmd.action == "agent")
        #expect(cmd.agentPrompt == "Someone is at the door")
        #expect(cmd.agentDeliver == true)
    }

    @Test("add without --label is rejected")
    func addMissingLabel() {
        #expect(throws: (any Error).self) { _ = try AddTrigger.parse(["--characteristic", "x"]) }
    }

    @Test("remove requires a trigger id positional")
    func remove() throws {
        #expect(try RemoveTrigger.parse(["trigger-uuid"]).id == "trigger-uuid")
        #expect(throws: (any Error).self) { _ = try RemoveTrigger.parse([]) }
    }

    @Test("update takes an id plus optional fields")
    func update() throws {
        let cmd = try UpdateTrigger.parse(["trigger-uuid", "--label", "Renamed", "--enabled", "false"])
        #expect(cmd.id == "trigger-uuid")
        #expect(cmd.label == "Renamed")
        #expect(cmd.enabled == "false")
    }
}

// MARK: - automations (subcommand tree)

@Suite("automations parsing")
struct AutomationsParsingTests {
    @Test("list takes optional --home")
    func list() throws {
        #expect(try ListAutomations.parse(["--home", "Cabin"]).home == "Cabin")
        #expect(try ListAutomations.parse([]).home == nil)
    }

    @Test("get / delete / enable / disable require an id")
    func idCommands() throws {
        #expect(try GetAutomation.parse(["Porch"]).id == "Porch")
        #expect(try DeleteAutomation.parse(["Porch"]).id == "Porch")
        #expect(try EnableAutomation.parse(["Porch"]).id == "Porch")
        #expect(try DisableAutomation.parse(["Porch"]).id == "Porch")
        #expect(throws: (any Error).self) { _ = try GetAutomation.parse([]) }
    }

    @Test("create requires --name and --accessory; --press defaults to single")
    func createDefaults() throws {
        let cmd = try CreateAutomation.parse([
            "--name", "Porch", "--accessory", "Button", "--scene", "Porch On",
        ])
        #expect(cmd.name == "Porch")
        #expect(cmd.accessory == "Button")
        #expect(cmd.scene == "Porch On")
        #expect(cmd.press == "single")
        #expect(cmd.action.isEmpty)
        #expect(cmd.duration == nil)
    }

    @Test("create without --name or --accessory is rejected")
    func createMissingRequired() {
        #expect(throws: (any Error).self) { _ = try CreateAutomation.parse(["--name", "X"]) }
        #expect(throws: (any Error).self) { _ = try CreateAutomation.parse(["--accessory", "Y"]) }
    }

    @Test("create collects repeatable --action / --condition into arrays")
    func createMultiValue() throws {
        let cmd = try CreateAutomation.parse([
            "--name", "Motion Lights",
            "--accessory", "Motion Sensor",
            "--characteristic", "motion_detected",
            "--trigger-value", "true",
            "--action", "Lamp:power:on", "Strip:power:on",
            "--condition", "Front Door:contact_state:0",
            "--duration", "300",
        ])
        #expect(cmd.action == ["Lamp:power:on", "Strip:power:on"])
        #expect(cmd.condition == ["Front Door:contact_state:0"])
        #expect(cmd.characteristic == "motion_detected")
        #expect(cmd.triggerValue == "true")
        #expect(cmd.duration == 300)
    }

    @Test("create-time requires --name and --time")
    func createTime() throws {
        let cmd = try CreateTimeAutomation.parse([
            "--name", "Coffee", "--time", "06:30",
            "--action", "Coffee Maker:power:1",
            "--days", "mon,tue,wed,thu,fri",
        ])
        #expect(cmd.name == "Coffee")
        #expect(cmd.time == "06:30")
        #expect(cmd.days == "mon,tue,wed,thu,fri")
        #expect(throws: (any Error).self) { _ = try CreateTimeAutomation.parse(["--name", "X"]) }
    }

    @Test("rewire collects repeatable --add-scene / --remove-scene")
    func rewire() throws {
        let cmd = try RewireAutomation.parse([
            "Porch",
            "--add-scene", "Scene A", "--add-scene", "Scene B",
            "--remove-scene", "Scene C",
        ])
        #expect(cmd.id == "Porch")
        #expect(cmd.addScene == ["Scene A", "Scene B"])
        #expect(cmd.removeScene == ["Scene C"])
    }
}


@Test func updateSceneMergeFlagChoosesPatchSocketCommand() throws {
    #expect(try UpdateScene.parse(["scene.json"]).socketCommand == "update_scene")
    #expect(try UpdateScene.parse(["scene.json", "--merge"]).socketCommand == "patch_scene")
}

@Test func updateSceneRejectsInvalidIDInsteadOfFallingBackToName() throws {
    for invalid in [NSNull(), false, 42, "", " \n"] as [Any] {
        #expect(throws: ValidationError.self) {
            try UpdateScene.sceneTarget(in: ["id": invalid, "name": "Evening", "actions": []])
        }
    }
    #expect(throws: ValidationError.self) { try UpdateScene.sceneTarget(in: [:]) }
    #expect(throws: ValidationError.self) { try UpdateScene.sceneTarget(in: ["name": " "]) }
    let named = try UpdateScene.sceneTarget(in: ["name": "Evening"])
    #expect(named.id == nil)
    #expect(named.name == "Evening")
    let id = UUID().uuidString
    #expect(try UpdateScene.sceneTarget(in: ["id": "Evening", "name": "Other"]).id == "Evening")
    #expect(try UpdateScene.sceneTarget(in: ["id": id]).id == id)
    #expect(try UpdateScene.sceneTarget(in: ["id": id, "name": "Evening"]).id == id)
}

@Test func humanLockStateRequiresSuccessfulObservation() throws {
    try GetLockState.checkHumanRead(["refreshed": true])
    #expect(throws: CommandFailure.self) {
        try GetLockState.checkHumanRead(["refreshed": false])
    }
}
