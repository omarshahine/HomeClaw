import Testing
@testable import homeclaw_cli

@Suite("Configuration warnings")
struct ConfigurationWarningsTests {
    @Test("Old apps and healthy configurations print nothing")
    func nothingToReport() {
        #expect(configurationWarningLines([:]).isEmpty)
        #expect(configurationWarningLines(["unresolved_references": [[String: Any]]()]).isEmpty)
    }

    @Test("Configuration warnings come first")
    func warnings() {
        let lines = configurationWarningLines([
            "config_warnings": [["code": "empty_allow_list", "message": "No accessory is exposed."]],
            "unresolved_references": [["id": "A", "message": "Not found."]],
        ])
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("No accessory is exposed."))
    }

    @Test("Each entry names the saved item, or the trigger that uses it")
    func entries() {
        let lines = configurationWarningLines(["unresolved_references": [
            ["id": "A", "home": "Home A", "room": "Room 1", "name": "Lamp", "message": "Not found."],
            ["id": "B", "trigger_id": "T", "message": "Does not fire."],
        ]])
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("Home A / Room 1 / Lamp: Not found."))
        #expect(lines[1].hasSuffix("T: Does not fire."))
    }

    @Test("A long list of missing accessories becomes one line")
    func longAllowList() {
        func lines(_ count: Int) -> [String] {
            configurationWarningLines(["unresolved_references":
                [["setting": "default_home_id", "id": "H", "message": "Not found."]]
                    + (0..<count).map { ["setting": "allowed_accessory_ids", "id": "A\($0)", "message": "Hidden."] }])
        }
        #expect(lines(5).count == 6)
        #expect(lines(224).count == 2)
        #expect(lines(224)[0].hasSuffix("H: Not found."))
        #expect(lines(224)[1].contains("224 selected accessories"))
        #expect(lines(224)[1].contains("`homeclaw-cli config --json` lists each one"), "The JSON of `config --list-devices` does not")
    }

    @Test("Accessories that wait for a serial number are counted apart")
    func waitingAccessories() {
        let references: [[String: Any]] = (0..<14).map {
            ["setting": "allowed_accessory_ids", "id": "A\($0)", "message": "Hidden.",
             "reason": $0 < 6 ? "not_found" : "serial_not_read"]
        }
        let lines = configurationWarningLines(["unresolved_references": references])
        #expect(lines.count == 2)
        #expect(lines[0].contains("6 selected accessories do not match"))
        #expect(lines[1].contains("8 selected accessories stay hidden until"))
        #expect(!lines[1].contains("do not match"))
    }
}
