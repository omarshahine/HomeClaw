import Testing
@testable import homeclaw_cli

@Suite("Unresolved saved references")
struct UnresolvedReferencesTests {
    @Test("Old apps and healthy configurations print nothing")
    func nothingToReport() {
        #expect(unresolvedReferenceLines([:]).isEmpty)
        #expect(unresolvedReferenceLines(["unresolved_references": [[String: Any]]()]).isEmpty)
    }

    @Test("Each entry names the saved item, or the trigger that uses it")
    func entries() {
        let lines = unresolvedReferenceLines(["unresolved_references": [
            ["id": "A", "home": "Home A", "room": "Room 1", "name": "Lamp", "message": "Not found."],
            ["id": "B", "trigger_id": "T", "message": "Does not fire."],
        ]])
        #expect(lines.count == 2)
        #expect(lines[0].hasSuffix("Home A / Room 1 / Lamp: Not found."))
        #expect(lines[1].hasSuffix("T: Does not fire."))
    }
}
