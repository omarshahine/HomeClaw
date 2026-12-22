import XCTest
@testable import HomeClaw

@MainActor
final class HomeSelectionWriteTests: XCTestCase {
    func testSocketHomeResolutionRejectsDuplicateNamesButAcceptsEachID() throws {
        let homes = [
            (id: "HOME-A", name: "Main"),
            (id: "HOME-B", name: "Main"),
        ]

        func resolve(_ selector: String) throws -> String {
            let matches = HomeKitManager.selectHomes(
                homes, requested: selector, preferred: nil,
                id: { $0.id }, name: { $0.name }, isPrimary: { _ in false }
            )
            return try HomeKitManager.requireUniqueSocketHome(selector, matchingIDs: matches.map { $0.id })
        }

        XCTAssertThrowsError(try resolve("main")) { error in
            guard case HomeKitManager.ControlError.invalidArgument(let message) = error else {
                return XCTFail("Expected duplicate-name rejection, got \(error)")
            }
            XCTAssertEqual(message, "Home 'main' matches multiple homes. Use a home UUID.")
        }
        XCTAssertEqual(try resolve("home-a"), "HOME-A")
        XCTAssertEqual(try resolve("home-b"), "HOME-B")
    }

    func testExplicitSelectorCannotRedirectSceneWrite() async throws {
        struct Home {
            var id: String
            var name: String
            var sceneID: String
            var isPrimary: Bool
        }

        let main = Home(id: "HOME-A", name: "Main", sceneID: "scene-a", isPrimary: true)
        let annex = Home(id: "HOME-B", name: "Annex", sceneID: "scene-b", isPrimary: false)
        var writes: [String] = []

        func rename(in homes: [Home], requested: String?, preferred: String? = nil) async throws {
            let selected = HomeKitManager.selectHomes(
                homes, requested: requested, preferred: preferred,
                id: \.id, name: \.name, isPrimary: \.isPrimary
            )
            guard let home = selected.first else {
                throw HomeKitManager.ControlError.homeNotFound(requested ?? "default")
            }
            _ = try await SceneRename.rename(
                "Evening", to: "Night", among: [home.sceneID], name: { _ in "Evening" },
                id: { $0 }, hidden: { _ in false }, homeName: home.name, dryRun: false
            ) { writes.append($0) }
        }

        for homes in [[main], [main, annex]] {
            for selector in ["Unknown", "", " \t"] {
                do {
                    try await rename(in: homes, requested: selector, preferred: main.id)
                    XCTFail("Invalid explicit home accepted")
                } catch HomeKitManager.ControlError.homeNotFound(let rejected) {
                    XCTAssertEqual(rejected, selector)
                    if selector != "Unknown" {
                        XCTAssertEqual(HomeKitManager.ControlError.homeNotFound(rejected).localizedDescription,
                                       "Home selector must not be blank")
                    }
                }
            }
        }
        XCTAssertEqual(writes, [])

        try await rename(in: [main, annex], requested: "annex", preferred: main.id)
        try await rename(in: [main, annex], requested: "home-b")
        try await rename(in: [main, annex], requested: nil, preferred: annex.id)
        try await rename(in: [annex, main], requested: nil, preferred: "Stale")
        XCTAssertEqual(writes, ["scene-b", "scene-b", "scene-b", "scene-a"])
    }
}
