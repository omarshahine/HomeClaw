import Testing
@testable import homeclaw_cli

// `automations create-presence`: the CLI owns the user-facing errors for --event /
// --users; the app's PresenceSpec re-validates whatever reaches the socket.

@Suite("CreatePresenceAutomation.canonicalPresence")
struct CanonicalPresenceTests {
    @Test("canonical events and their aliases map to the wire values")
    func eventAliases() throws {
        let cases: [(String, String)] = [
            ("arrives", "arrives"), ("anyone-arrives", "arrives"), ("every-entry", "arrives"),
            ("leaves", "leaves"), ("anyone-leaves", "leaves"), ("every_exit", "leaves"),
            ("first-arrives", "first_arrives"), ("first_entry", "first_arrives"),
            ("last-leaves", "last_leaves"), ("LAST EXIT", "last_leaves"),
        ]
        for (raw, expected) in cases {
            #expect(try CreatePresenceAutomation.canonicalPresence(event: raw, users: nil).event == expected, "\(raw)")
        }
    }

    @Test("users default to home; aliases accepted")
    func usersDefaultAndAliases() throws {
        #expect(try CreatePresenceAutomation.canonicalPresence(event: "arrives", users: nil).users == "home")
        #expect(try CreatePresenceAutomation.canonicalPresence(event: "arrives", users: "").users == "home")
        #expect(try CreatePresenceAutomation.canonicalPresence(event: "arrives", users: "Home").users == "home")
        #expect(try CreatePresenceAutomation.canonicalPresence(event: "arrives", users: "current").users == "current")
        #expect(try CreatePresenceAutomation.canonicalPresence(event: "leaves", users: "me").users == "current")
    }

    @Test("unknown event or users rejected")
    func unknownRejected() {
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.canonicalPresence(event: "enters", users: nil) }
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.canonicalPresence(event: "", users: nil) }
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.canonicalPresence(event: "arrives", users: "guests") }
    }

    @Test("first/last and anyone-* need --users home")
    func currentUserCombinations() {
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.canonicalPresence(event: "first-arrives", users: "current") }
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.canonicalPresence(event: "last-leaves", users: "current") }
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.canonicalPresence(event: "anyone-arrives", users: "current") }
    }
}

@Suite("CreatePresenceAutomation argument parsing")
struct CreatePresenceParsingTests {
    @Test("Omar's welcome-home rule maps to the expected socket arguments")
    func welcomeHome() throws {
        let cmd = try CreatePresenceAutomation.parse([
            "--name", "Welcome Home",
            "--event", "anyone-arrives",
            "--action", "Vacation Water Mode:power:false",
            "--action", "Lutron Smart Away:power:false",
            "--condition", "Vacation Water Mode:power:true",
            "--dry-run",
        ])
        let args = try cmd.socketArgs()
        #expect(args["name"] as? String == "Welcome Home")
        #expect(args["presence_event"] as? String == "arrives")
        #expect(args["presence_users"] as? String == "home")
        #expect(args["dry_run"] as? Bool == true)
        let actions = try #require(args["actions"] as? [[String: String]])
        #expect(actions.count == 2)
        #expect(actions[1]["accessory"] == "Lutron Smart Away")
        #expect(actions[1]["value"] == "false")
        let conditions = try #require(args["conditions"] as? [[String: String]])
        #expect(conditions == [["accessory": "Vacation Water Mode", "property": "power", "value": "true"]])
        #expect(args["scene_id"] == nil)
        #expect(args["weekdays"] == nil)
    }

    @Test("scene, users, days, time window, duration and home are forwarded")
    func allPredicates() throws {
        let cmd = try CreatePresenceAutomation.parse([
            "--name", "Away", "--event", "leaves", "--users", "current",
            "--scene", "Away Scene", "--days", "mon,fri",
            "--time-after", "sunset-30", "--time-before", "23:00",
            "--duration", "600", "--home", "Cabin", "--json",
        ])
        let args = try cmd.socketArgs()
        #expect(args["presence_event"] as? String == "leaves")
        #expect(args["presence_users"] as? String == "current")
        #expect(args["scene_id"] as? String == "Away Scene")
        #expect(args["actions"] == nil)
        #expect(args["weekdays"] as? [Int] == [2, 6])
        #expect(args["time_after"] as? [String] == ["sunset-30"])
        #expect(args["time_before"] as? [String] == ["23:00"])
        #expect(args["duration_seconds"] as? Int == 600)
        #expect(args["home_id"] as? String == "Cabin")
        #expect(args["dry_run"] as? Bool == false)
    }

    @Test("--condition-json and --action-json rows are accepted")
    func jsonRows() throws {
        let cmd = try CreatePresenceAutomation.parse([
            "--name", "N", "--event", "first-arrives",
            "--action-json", #"{"accessory":"Covelight","property":"power","value":"true","service_index":2}"#,
            "--condition-json", #"{"accessory":"Lux","property":"current_light_level","value":"30","operator":"<"}"#,
        ])
        let args = try cmd.socketArgs()
        let actions = try #require(args["actions"] as? [[String: String]])
        #expect(actions.first?["service_index"] == "2")
        let conditions = try #require(args["conditions"] as? [[String: String]])
        #expect(conditions.first?["operator"] == "<")
    }

    @Test("missing action source, both sources, bad duration and bad event fail before the socket")
    func validationFailures() throws {
        let noSource = try CreatePresenceAutomation.parse(["--name", "N", "--event", "arrives"])
        #expect(throws: (any Error).self) { _ = try noSource.socketArgs() }

        let both = try CreatePresenceAutomation.parse(["--name", "N", "--event", "arrives", "--scene", "S", "--action", "A:power:true"])
        #expect(throws: (any Error).self) { _ = try both.socketArgs() }

        let badDuration = try CreatePresenceAutomation.parse(["--name", "N", "--event", "arrives", "--scene", "S", "--duration", "0"])
        #expect(throws: (any Error).self) { _ = try badDuration.socketArgs() }

        let badEvent = try CreatePresenceAutomation.parse(["--name", "N", "--event", "enters", "--scene", "S"])
        #expect(throws: (any Error).self) { _ = try badEvent.socketArgs() }

        let badTime = try CreatePresenceAutomation.parse(["--name", "N", "--event", "arrives", "--scene", "S", "--time-after", "6:30"])
        #expect(throws: (any Error).self) { _ = try badTime.socketArgs() }
    }

    @Test("--event and --name are required")
    func requiredOptions() {
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.parse(["--name", "N", "--scene", "S"]) }
        #expect(throws: (any Error).self) { _ = try CreatePresenceAutomation.parse(["--event", "arrives", "--scene", "S"]) }
    }
}
