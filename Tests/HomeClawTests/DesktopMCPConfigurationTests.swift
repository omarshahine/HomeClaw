import XCTest
@testable import HomeClaw

final class DesktopMCPConfigurationTests: XCTestCase {
    private let cli = "/Custom Apps/HomeClaw.app/Contents/MacOS/homeclaw-cli"
    private let script = "/Custom Apps/HomeClaw.app/Contents/Resources/mcp-server.js"

    private func fixture() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("claude_desktop_config.json")
    }

    private func migrate(_ url: URL) throws -> Bool {
        try DesktopMCPConfiguration.update(at: url, cli: cli, migrationOnly: true) { $0 == self.cli }
    }

    func testMigratesOnlyRecognizedEntryAndBacksUpOnce() throws {
        for key in ["homeclaw", "homekit-bridge"] {
            let url = try fixture()
            let original: [String: Any] = ["command": key == "homeclaw" ? "node" : "/opt/homebrew/bin/node",
                                            "args": [script], "env": ["EXAMPLE": "kept"]]
            let input: [String: Any] = ["theme": "dark", "mcpServers": [key: original, "other": original]]
            let bytes = try JSONSerialization.data(withJSONObject: input)
            try bytes.write(to: url)
            XCTAssertTrue(try migrate(url))
            let updated = try Data(contentsOf: url)
            var expected = original
            expected["command"] = cli
            expected["args"] = ["mcp"]
            XCTAssertEqual(try JSONSerialization.jsonObject(with: updated) as? NSDictionary,
                           ["theme": "dark", "mcpServers": [key: expected, "other": original]] as NSDictionary)
            XCTAssertFalse(try migrate(url))
            XCTAssertEqual(try Data(contentsOf: url), updated)
            let backups = try FileManager.default.contentsOfDirectory(
                at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil).filter { $0.pathExtension == "bak" }
            XCTAssertEqual(backups.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), bytes)
        }
    }

    func testReinstallAfterMigrationReusesLegacyKeyAndOptions() throws {
        let url = try fixture()
        var entry: [String: Any] = ["command": "node", "args": [script], "env": ["EXAMPLE": "kept"]]
        let input = ["mcpServers": ["homekit-bridge": entry]]
        try JSONSerialization.data(withJSONObject: input).write(to: url)
        XCTAssertTrue(try migrate(url))
        entry["command"] = cli
        entry["args"] = ["mcp"]
        for _ in 0..<2 {
            try DesktopMCPConfiguration.update(at: url, cli: cli, migrationOnly: false) { _ in true }
            let config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
            XCTAssertEqual(config, ["mcpServers": ["homekit-bridge": entry]] as NSDictionary)
        }
    }

    func testRepairOfStalePrimaryConsolidatesOwnedLegacyEntry() throws {
        let url = try fixture()
        let stale = ["command": "/old/homeclaw-cli", "args": ["mcp"]] as [String: Any]
        let current = ["command": cli, "args": ["mcp"]] as [String: Any]
        let input = ["mcpServers": ["homeclaw": stale, "homekit-bridge": current]]
        try JSONSerialization.data(withJSONObject: input).write(to: url)
        XCTAssertFalse(try migrate(url))
        try DesktopMCPConfiguration.update(at: url, cli: cli, migrationOnly: false) { _ in true }
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        XCTAssertEqual(config, ["mcpServers": ["homeclaw": current]] as NSDictionary)
    }

    func testConsolidatesOnlySameBundleDuplicates() throws {
        let url = try fixture()
        let current: [String: Any] = ["command": cli, "args": ["mcp"]]
        let node: [String: Any] = ["command": "node", "args": [script]]
        for legacy in [node, current] {
            let input = ["mcpServers": ["homeclaw": current, "homekit-bridge": legacy]]
            try JSONSerialization.data(withJSONObject: input).write(to: url)
            XCTAssertTrue(try migrate(url))
            XCTAssertFalse(try migrate(url))
            let config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
            XCTAssertEqual(config, ["mcpServers": ["homeclaw": current]] as NSDictionary)
        }
    }

    func testSkipsMissingCustomAndAlreadyNativeConfigurations() throws {
        let url = try fixture()
        XCTAssertFalse(try migrate(url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        for (command, args) in [("node", ["/custom/mcp-server.js"]), ("node", [script, "--extra"]),
                                ("wrapper", [script]), (cli, ["mcp"])] {
            let entry: [String: Any] = ["command": command, "args": args]
            let bytes = try JSONSerialization.data(withJSONObject: ["mcpServers": ["homeclaw": entry]])
            try bytes.write(to: url)
            XCTAssertFalse(try migrate(url))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testMalformedOrLinkedConfigAndMissingCLIStayUntouched() throws {
        let url = try fixture()
        for text in ["{", "[]", #"{"mcpServers":false}"#] {
            let bytes = Data(text.utf8)
            try bytes.write(to: url)
            XCTAssertThrowsError(try migrate(url))
            XCTAssertThrowsError(try DesktopMCPConfiguration.update(at: url, cli: cli, migrationOnly: false) { _ in true })
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        let linked = url.appendingPathExtension("link")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: url)
        XCTAssertThrowsError(try migrate(linked))
        XCTAssertThrowsError(try DesktopMCPConfiguration.update(at: url, cli: cli, migrationOnly: true) { _ in false })
    }

    func testMigrationNeverRepointsAnotherInstallationOrUnrelatedLegacyEntry() throws {
        let url = try fixture()
        let installed = "/Applications/HomeClaw.app/Contents/Resources/mcp-server.js"
        for key in ["homeclaw", "homekit-bridge"] {
            let entry: [String: Any] = ["command": "node", "args": [installed]]
            let bytes = try JSONSerialization.data(withJSONObject: ["mcpServers": [key: entry]])
            try bytes.write(to: url)
            XCTAssertFalse(try migrate(url))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        let legacy: [String: Any] = ["command": "node", "args": ["/custom/bridge.js"]]
        let current: [String: Any] = ["command": "node", "args": [script]]
        let servers = ["homeclaw": current, "homekit-bridge": legacy]
        try JSONSerialization.data(withJSONObject: ["mcpServers": servers]).write(to: url)
        XCTAssertTrue(try migrate(url))
        let updated = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: NSDictionary]]
        XCTAssertEqual(updated?["mcpServers"]?["homekit-bridge"], legacy as NSDictionary)
    }

    func testRenamedBundleMigratesOnlyItsOwnLauncher() throws {
        let url = try fixture()
        let bundle = "/Custom Apps/HomeClaw Development.app"
        let renamedCLI = bundle + "/Contents/MacOS/homeclaw-cli"
        let own = ["command": "node", "args": [bundle + "/Contents/Resources/mcp-server.js"]] as [String: Any]
        let other = ["command": "node", "args": [script]] as [String: Any]
        let original = ["mcpServers": ["homeclaw": own, "homekit-bridge": other]]
        try JSONSerialization.data(withJSONObject: original).write(to: url)

        XCTAssertTrue(try DesktopMCPConfiguration.update(at: url, cli: renamedCLI, migrationOnly: true) {
            $0 == renamedCLI
        })
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        let migrated = ["command": renamedCLI, "args": ["mcp"]] as [String: Any]
        XCTAssertEqual(config, ["mcpServers": ["homeclaw": migrated, "homekit-bridge": other]] as NSDictionary)
    }

    func testCopyableConfigurationUsesBundledSwiftCLI() throws {
        let path = #"/App "Copies"/HomeClaw.app/Contents/MacOS/homeclaw-cli"#
        let json = try DesktopMCPConfiguration.configurationJSON(cli: path)
        let config = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary
        XCTAssertEqual(config, ["mcpServers": ["homeclaw": ["command": path, "args": ["mcp"]]]] as NSDictionary)
    }

    func testBareCLIUsesConfiguredPath() {
        let entry: [String: Any] = ["command": "homeclaw-cli", "args": ["mcp"],
                                    "env": ["PATH": "/usr/bin:/Custom Apps/bin"]]
        XCTAssertTrue(DesktopMCPConfiguration.isUsable(entry) { $0 == "/Custom Apps/bin/homeclaw-cli" })
        XCTAssertFalse(DesktopMCPConfiguration.isUsable(entry) { $0 == "homeclaw-cli" })
    }
}
