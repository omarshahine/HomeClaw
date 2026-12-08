import HomeKit
import XCTest
@testable import HomeClaw

/// `rename-scene` name rules and HomeKit error mapping. The HomeKit write itself
/// (HMActionSet.updateName) needs a live home and is not exercised here.
final class SceneRenameTests: XCTestCase {
    private func problem(_ newName: String, current: String = "Movie Time", others: [String] = []) -> String? {
        SceneRename.problem(newName: newName, currentName: current, otherSceneNames: others)
    }

    func testAcceptsAnOrdinaryNewName() {
        XCTAssertNil(problem("Movie Night"))
        XCTAssertNil(problem("Soirée cinéma"), "accented letters are letters")
        XCTAssertNil(problem("Scene 2"))
        XCTAssertNil(problem("2nd floor off"))
        XCTAssertNil(problem("Lights (2) on"), "punctuation inside the name is left to HomeKit")
        XCTAssertNil(problem("Good night, Mr."), "a trailing period is allowed")
    }

    func testRefusesABlankName() {
        XCTAssertEqual(problem(""), "a scene name can't be blank")
        XCTAssertEqual(problem("  \t"), "a scene name can't be blank")
    }

    func testRefusesTheCurrentName() {
        // HomeKit answers this rename with HMError.renameWithSimilarName.
        let message = problem("Movie Time")
        XCTAssertNotNil(message)
        XCTAssertTrue(message!.contains("already this scene's name"), message!)
    }

    func testACaseOnlyChangeIsLeftToHomeKit() {
        XCTAssertNil(problem("movie time"))
    }

    func testRefusesANameAnotherSceneUses() {
        let message = problem("good night", others: ["Good Night", "Arrive Home"])
        XCTAssertNotNil(message)
        XCTAssertTrue(message!.contains("another scene is already named 'good night'"), message!)
        XCTAssertFalse(message!.contains("Arrive Home"), "never names other scenes")
    }

    func testRefusesNamesHomeKitRejectsAtTheEdges() {
        let endsWithParen = problem("Lights (2)")
        XCTAssertNotNil(endsWithParen)
        XCTAssertTrue(endsWithParen!.contains("ends with ')'"), endsWithParen!)

        XCTAssertNotNil(problem("Lights!"))
        XCTAssertNotNil(problem("Lights "), "trailing space")
        XCTAssertNotNil(problem(" Lights"), "leading space")
        XCTAssertNotNil(problem("(Lights"))
        XCTAssertNotNil(problem("-Lights"))
        XCTAssertNotNil(problem("Lights 🎬"))
    }

    func testHiddenSceneMessageNamesTheSetAndTheWayOut() {
        let message = SceneRename.hiddenSceneMessage(name: "Button 1 Open", id: "ABC")
        XCTAssertTrue(message.contains("'Button 1 Open' (ABC)"), message)
        XCTAssertTrue(message.contains("automation-owned"), message)
        XCTAssertTrue(message.contains("automations edit"), message)
    }

    func testAmbiguousCandidatesMarkHiddenSets() {
        let listing = SceneRename.candidates([
            ("Close All", "AAA", false),
            ("Close All", "BBB", true),
        ])
        XCTAssertEqual(listing, "  - Close All (AAA)\n  - Close All [hidden, automation-owned] (BBB)")
        let error = HomeKitManager.ControlError.ambiguousScene("Close All", listing)
        XCTAssertTrue(error.localizedDescription.hasPrefix("Ambiguous: 'Close All' matches multiple scenes."))
        XCTAssertTrue(error.localizedDescription.contains("Pass the scene UUID instead"))
    }

    func testMapsHomeKitNameErrors() {
        let cases: [(HMError.Code, String)] = [
            (.renameWithSimilarName, "too similar to, the scene's current name"),
            (.objectWithSimilarNameExistsInHome, "already has a similar name"),
            (.objectWithSimilarNameExists, "already has a similar name"),
            (.nameContainsProhibitedCharacters, "characters HomeKit doesn't allow"),
            (.nameDoesNotStartWithValidCharacters, "must start with a letter or a number"),
            (.nameDoesNotEndWithValidCharacters, "must end with a letter or a number"),
        ]
        for (code, expected) in cases {
            let mapped = SceneRename.describeError(NSError(domain: HMErrorDomain, code: code.rawValue), newName: "X")
            guard case HomeKitManager.ControlError.invalidArgument(let detail) = mapped else {
                return XCTFail("\(code) was not mapped")
            }
            XCTAssertTrue(detail.contains(expected), "\(code): \(detail)")
            XCTAssertTrue(detail.contains("'X'"), "\(code): \(detail)")
        }
    }

    func testLeavesOtherErrorsUnchanged() {
        let unrelated = NSError(domain: HMErrorDomain, code: HMError.Code.accessoryNotReachable.rawValue)
        XCTAssertTrue(SceneRename.describeError(unrelated, newName: "X") as NSError === unrelated)
        let foreign = NSError(domain: NSCocoaErrorDomain, code: HMError.Code.renameWithSimilarName.rawValue)
        XCTAssertTrue(SceneRename.describeError(foreign, newName: "X") as NSError === foreign)
    }

    @MainActor
    func testDemoRenameKeepsTheIDAndAppliesTheRules() throws {
        DemoFixtures.resetState()
        defer { DemoFixtures.resetState() }
        guard let scene = DemoFixtures.scenes.first else { return XCTFail("demo has no scenes") }
        let newName = "Renamed \(scene.name)"

        let preview = try XCTUnwrap(try DemoFixtures.renameScene(id: scene.name, newName: newName, dryRun: true))
        XCTAssertEqual(preview["dry_run"] as? Bool, true)
        XCTAssertEqual(preview["old_name"] as? String, scene.name)
        XCTAssertEqual(preview["id"] as? String, scene.id)
        XCTAssertEqual(DemoFixtures.scenes.first?.name, scene.name, "a dry run changes nothing")

        let result = try XCTUnwrap(try DemoFixtures.renameScene(id: scene.id, newName: newName, dryRun: false))
        XCTAssertEqual(result["dry_run"] as? Bool, false)
        XCTAssertEqual(result["new_name"] as? String, newName)
        XCTAssertEqual(result["id"] as? String, scene.id)
        XCTAssertEqual(DemoFixtures.scenes.first(where: { $0.id == scene.id })?.name, newName)

        XCTAssertThrowsError(try DemoFixtures.renameScene(id: scene.id, newName: newName, dryRun: false))
        XCTAssertThrowsError(try DemoFixtures.renameScene(id: scene.id, newName: "Bad (name)", dryRun: true))
        XCTAssertNil(try DemoFixtures.renameScene(id: "no such scene", newName: "X", dryRun: true))
    }
}
