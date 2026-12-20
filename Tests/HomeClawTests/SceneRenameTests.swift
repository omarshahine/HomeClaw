import HomeKit
import XCTest
@testable import HomeClaw

/// `rename-scene`: lookup, refusal and name rules through `SceneRename.rename`,
/// plus the HomeKit error mapping. The HomeKit write itself
/// (HMActionSet.updateName) needs a live home and is replaced by a recording
/// closure here.
@MainActor
final class SceneRenameTests: XCTestCase {
    private typealias Entry = (name: String, id: String, hidden: Bool)

    private let movie: Entry = ("Movie Time", "11111111-AAAA-4000-8000-000000000001", false)
    private let goodNight: Entry = ("Good Night", "22222222-BBBB-4000-8000-000000000002", false)
    private let closeAllVisible: Entry = ("Close All", "33333333-CCCC-4000-8000-000000000003", false)
    private let closeAllHidden: Entry = ("Close All", "44444444-DDDD-4000-8000-000000000004", true)
    private let buttonHidden: Entry = ("Button 1 Open", "55555555-EEEE-4000-8000-000000000005", true)
    /// A scene whose *name* is another scene's UUID, to prove UUID beats name.
    private lazy var namedLikeAUUID: Entry = (goodNight.id, "66666666-FFFF-4000-8000-000000000006", false)

    private var home: [Entry] { [movie, goodNight, closeAllVisible, closeAllHidden, buttonHidden] }

    /// Runs the shared decision over `scenes`, recording every write.
    private func rename(
        _ query: String, to newName: String, in scenes: [Entry]? = nil, dryRun: Bool = false
    ) async throws -> (result: [String: Any], writes: [String]) {
        var writes: [String] = []
        let result = try await SceneRename.rename(
            query, to: newName, among: scenes ?? home,
            name: { $0.name }, id: { $0.id }, hidden: { $0.hidden },
            homeName: "Home", dryRun: dryRun
        ) { writes.append($0.id) }
        return (result, writes)
    }

    private func assertRefused(
        _ query: String, to newName: String, in scenes: [Entry]? = nil, dryRun: Bool = false,
        containing expected: String, file: StaticString = #filePath, line: UInt = #line
    ) async {
        var writes: [String] = []
        do {
            _ = try await SceneRename.rename(
                query, to: newName, among: scenes ?? home,
                name: { $0.name }, id: { $0.id }, hidden: { $0.hidden },
                homeName: "Home", dryRun: dryRun
            ) { writes.append($0.id) }
            XCTFail("expected '\(query)' → '\(newName)' to be refused", file: file, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(expected),
                          "\(error.localizedDescription) lacks \(expected)", file: file, line: line)
        }
        XCTAssertEqual(writes, [], "a refused rename never writes", file: file, line: line)
    }

    // MARK: - Lookup

    func testRenamesByNameAndReportsTheRequestedName() async throws {
        let (result, writes) = try await rename("movie time", to: "Movie Night")
        XCTAssertEqual(writes, [movie.id])
        XCTAssertEqual(result["old_name"] as? String, "Movie Time")
        XCTAssertEqual(result["new_name"] as? String, "Movie Night")
        XCTAssertEqual(result["id"] as? String, movie.id)
        XCTAssertEqual(result["home"] as? String, "Home")
        XCTAssertEqual(result["dry_run"] as? Bool, false)
    }

    func testUUIDBeatsName() async throws {
        let scenes = home + [namedLikeAUUID]
        let (result, writes) = try await rename(goodNight.id, to: "Bedtime", in: scenes)
        XCTAssertEqual(writes, [goodNight.id])
        XCTAssertEqual(result["old_name"] as? String, "Good Night")
    }

    func testLowercaseUUIDResolves() async throws {
        let (_, writes) = try await rename(movie.id.lowercased(), to: "Movie Night")
        XCTAssertEqual(writes, [movie.id])
    }

    func testUnknownSceneIsNotFound() async {
        await assertRefused("Nope", to: "X", containing: "Scene not found: Nope")
    }

    func testHiddenSetFoundByUUIDIsRefused() async {
        await assertRefused(buttonHidden.id, to: "Button 1", containing: "hidden, automation-owned action set")
    }

    func testHiddenSetFoundByNameIsRefused() async {
        await assertRefused("button 1 open", to: "Button 1", containing: "automations edit")
    }

    func testVisibleAndHiddenWithOneNameAreAmbiguousAndBothListed() async {
        await assertRefused("Close All", to: "Close Everything", containing: "matches multiple scenes")
        await assertRefused("Close All", to: "Close Everything", containing: "  - Close All (\(closeAllVisible.id))")
        await assertRefused("Close All", to: "Close Everything",
                            containing: "  - Close All [hidden, automation-owned] (\(closeAllHidden.id))")
    }

    func testAnAmbiguousNameIsResolvedByUUID() async throws {
        let (_, writes) = try await rename(closeAllVisible.id, to: "Close Everything")
        XCTAssertEqual(writes, [closeAllVisible.id])
    }

    // MARK: - Name rules

    func testRefusesABlankName() async {
        await assertRefused("Movie Time", to: "", containing: "can't be blank")
        await assertRefused("Movie Time", to: "  \t", containing: "can't be blank")
    }

    func testRefusesTheCurrentName() async {
        // HomeKit answers this rename with HMError.renameWithSimilarName.
        await assertRefused("Movie Time", to: "Movie Time", containing: "already this scene's name")
    }

    func testACaseOnlyChangeIsLeftToHomeKit() async throws {
        let (_, writes) = try await rename("Movie Time", to: "movie time")
        XCTAssertEqual(writes, [movie.id])
    }

    func testRefusesANameAnotherVisibleSceneUses() async {
        await assertRefused("Movie Time", to: "good night", containing: "already named 'good night'")
    }

    func testDuplicateCheckIncludesHiddenSets() async {
        // A visible scene renamed to a hidden set's name would make later lookups
        // by that name ambiguous.
        await assertRefused("Movie Time", to: "Button 1 Open", containing: "already named 'Button 1 Open'")
    }

    func testCharacterRulesAreLeftToHomeKit() async throws {
        for name in ["Lights (2)", "Soirée cinéma", "-Lights", "Lights!", "Good night, Mr."] {
            let (_, writes) = try await rename("Movie Time", to: name)
            XCTAssertEqual(writes, [movie.id], name)
        }
    }

    func testDuplicateMessageNeverNamesOtherScenes() {
        let message = SceneRename.problem(newName: "good night", currentName: "Movie Time",
                                          otherSceneNames: ["Good Night", "Arrive Home"])
        XCTAssertNotNil(message)
        XCTAssertFalse(message!.contains("Arrive Home"))
    }

    // MARK: - Dry run

    func testDryRunNeverWrites() async throws {
        let (result, writes) = try await rename("Movie Time", to: "Movie Night", dryRun: true)
        XCTAssertEqual(writes, [])
        XCTAssertEqual(result["dry_run"] as? Bool, true)
        XCTAssertEqual(result["id"] as? String, movie.id)
        XCTAssertEqual(result["new_name"] as? String, "Movie Night")
    }

    func testDryRunStillRefuses() async {
        await assertRefused("Movie Time", to: "Good Night", dryRun: true, containing: "already named")
        await assertRefused(buttonHidden.id, to: "X", dryRun: true, containing: "automation-owned")
    }

    func testAWriteFailureIsPropagated() async {
        struct Boom: Error {}
        do {
            _ = try await SceneRename.rename(
                "Movie Time", to: "Movie Night", among: home,
                name: { $0.name }, id: { $0.id }, hidden: { $0.hidden },
                homeName: "Home", dryRun: false
            ) { _ in throw Boom() }
            XCTFail("expected the write error")
        } catch {
            XCTAssertTrue(error is Boom)
        }
    }

    // MARK: - HomeKit errors

    func testMapsHomeKitNameErrors() {
        let cases: [(HMError.Code, String)] = [
            (.renameWithSimilarName, "renameWithSimilarName"),
            (.objectWithSimilarNameExistsInHome, "objectWithSimilarNameExists"),
            (.objectWithSimilarNameExists, "objectWithSimilarNameExists"),
            (.nameContainsProhibitedCharacters, "nameContainsProhibitedCharacters"),
            (.nameDoesNotStartWithValidCharacters, "nameDoesNotStartWithValidCharacters"),
            (.nameDoesNotEndWithValidCharacters, "nameDoesNotEndWithValidCharacters"),
        ]
        for (code, expected) in cases {
            let mapped = SceneRename.describeError(NSError(domain: HMErrorDomain, code: code.rawValue), newName: "X")
            guard case HomeKitManager.ControlError.invalidArgument(let detail) = mapped else {
                return XCTFail("\(code) was not mapped")
            }
            XCTAssertTrue(detail.contains(expected), "\(code): \(detail)")
            XCTAssertTrue(detail.contains("HomeKit refused 'X'"), "\(code): \(detail)")
        }
    }

    func testLeavesOtherErrorsUnchanged() {
        let unrelated = NSError(domain: HMErrorDomain, code: HMError.Code.accessoryNotReachable.rawValue)
        XCTAssertTrue(SceneRename.describeError(unrelated, newName: "X") as NSError === unrelated)
        let foreign = NSError(domain: NSCocoaErrorDomain, code: HMError.Code.renameWithSimilarName.rawValue)
        XCTAssertTrue(SceneRename.describeError(foreign, newName: "X") as NSError === foreign)
    }

    // MARK: - Demo mode

    func testDemoRenameUpdatesPrimaryAndAdditionalSceneLinks() async throws {
        DemoFixtures.resetState()
        defer { DemoFixtures.resetState() }
        let scene = try XCTUnwrap(DemoFixtures.scenes.first)
        let otherScene = try XCTUnwrap(DemoFixtures.scenes.dropFirst().first)
        let primaryTarget = scene.name.lowercased()
        for (name, target) in [("Primary link", primaryTarget), ("Additional link", otherScene.name)] {
            _ = DemoFixtures.createTimeAutomation(
                name: name, time: "08:00", sceneName: target, actions: nil,
                conditions: [], timeAfter: [], timeBefore: [], weekdays: [],
                weekdaysAutoFilled: false, durationSeconds: nil, dryRun: false
            )
        }
        _ = try DemoFixtures.updateAutomation(
            id: "Primary link", addScenes: [otherScene.name], removeScenes: [], dryRun: false
        )
        _ = try DemoFixtures.updateAutomation(
            id: "Additional link", addScenes: [scene.name], removeScenes: [], dryRun: false
        )
        let newName = "Renamed \(scene.name)"
        _ = try await DemoFixtures.renameScene(id: scene.id, newName: newName, dryRun: true)
        XCTAssertEqual(DemoFixtures.automations[0].sceneName, primaryTarget)
        XCTAssertTrue(DemoFixtures.automations[0].extraSceneNames.contains(primaryTarget))
        XCTAssertTrue(DemoFixtures.automations[1].extraSceneNames.contains(scene.name))

        _ = try await DemoFixtures.renameScene(id: scene.id, newName: newName, dryRun: false)
        XCTAssertEqual(DemoFixtures.automations[0].sceneName, newName)
        XCTAssertEqual(Set(DemoFixtures.automations[0].attachedSceneNames), Set([otherScene.name, newName]))
        XCTAssertEqual(DemoFixtures.automations[1].sceneName, otherScene.name)
        XCTAssertEqual(Set(DemoFixtures.automations[1].attachedSceneNames), Set([otherScene.name, newName]))
    }

    func testDemoRenameKeepsTheIDAndAppliesTheRules() async throws {
        DemoFixtures.resetState()
        defer { DemoFixtures.resetState() }
        guard let scene = DemoFixtures.scenes.first else { return XCTFail("demo has no scenes") }
        let newName = "Renamed \(scene.name)"

        let preview = try await DemoFixtures.renameScene(id: scene.name, newName: newName, dryRun: true)
        XCTAssertEqual(preview["dry_run"] as? Bool, true)
        XCTAssertEqual(preview["id"] as? String, scene.id)
        XCTAssertEqual(DemoFixtures.scenes.first?.name, scene.name, "a dry run changes nothing")

        let result = try await DemoFixtures.renameScene(id: scene.id, newName: newName, dryRun: false)
        XCTAssertEqual(result["new_name"] as? String, newName)
        XCTAssertEqual(result["id"] as? String, scene.id)
        XCTAssertEqual(DemoFixtures.scenes.first(where: { $0.id == scene.id })?.name, newName)

        do {
            _ = try await DemoFixtures.renameScene(id: scene.id, newName: newName, dryRun: false)
            XCTFail("same name should be refused")
        } catch {}
        do {
            _ = try await DemoFixtures.renameScene(id: "no such scene", newName: "X", dryRun: true)
            XCTFail("unknown scene should be refused")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Scene not found"))
        }
    }
}
