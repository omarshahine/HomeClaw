import XCTest
@testable import HomeClaw

@MainActor
final class ConfigSafetyTests: XCTestCase {
    private var directory: URL!
    private var configFile: URL { directory.appendingPathComponent("config.json") }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("homeclaw-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    private func codes(_ config: HomeClawConfig) -> [String] { config.warnings.compactMap { $0["code"] } }

    private func backups() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("config.unreadable-") }
    }

    func testEmptyAllowListIsReportedOnlyInAllowlistMode() {
        let config = HomeClawConfig(directory: directory)
        XCTAssertEqual(config.filterMode, "all")
        XCTAssertEqual(codes(config), [])
        config.filterMode = "allowlist"
        XCTAssertEqual(codes(config), ["empty_allow_list"])
        XCTAssertEqual((config.toDict()["config_warnings"] as? [[String: String]])?.count, 1)
        config.setAllowedAccessories(["ID-1"])
        XCTAssertEqual(codes(config), [])
        config.setAllowedAccessories([])
        XCTAssertEqual(codes(config), ["empty_allow_list"])
        config.filterMode = "all"
        XCTAssertEqual(codes(config), [])
    }

    func testPartlyStaleAllowListIsNotReportedAsEmpty() {
        let config = HomeClawConfig(directory: directory)
        config.updateLiveReferences([
            LiveReference(kind: .home, id: "H", details: .init(home: "Home A", name: "Home A")),
            LiveReference(kind: .accessory, id: "ID-1", details: .init(home: "Home A", name: "Lamp")),
        ])
        config.filterMode = "allowlist"
        config.setAllowedAccessories(["ID-1", "GONE"])
        XCTAssertEqual(codes(config), [])
    }

    func testUnreadableConfigIsKeptAndExposesNothing() throws {
        for contents in ["{ not json", "", #"{"configVersion": "two"}"#] {
            try backups().forEach { try FileManager.default.removeItem(at: $0) }
            let original = Data(contents.utf8)
            try original.write(to: configFile)

            let config = HomeClawConfig(directory: directory)
            XCTAssertEqual(try backups().map { try Data(contentsOf: $0) }, [original])
            XCTAssertEqual(config.filterMode, "allowlist")
            XCTAssertNil(config.allowedIDs)
            XCTAssertEqual(codes(config), ["config_unreadable", "empty_allow_list"])

            // The new settings work, and the message stays after a restart while the copy exists.
            config.filterMode = "all"
            let restarted = HomeClawConfig(directory: directory)
            XCTAssertEqual(restarted.filterMode, "all")
            XCTAssertEqual(codes(restarted), ["config_unreadable"])
            XCTAssertEqual(try backups().count, 1)
            try backups().forEach { try FileManager.default.removeItem(at: $0) }
            XCTAssertEqual(codes(HomeClawConfig(directory: directory)), [])
        }
    }

    func testUnreadableConfigIsNotOverwrittenWhenItCannotBeCopied() throws {
        let original = Data("{ not json".utf8)
        try original.write(to: configFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let config = HomeClawConfig(directory: directory)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        config.filterMode = "all"
        XCTAssertEqual(try Data(contentsOf: configFile), original)
        XCTAssertEqual(try backups(), [])
        XCTAssertEqual(codes(config), ["config_unreadable"])
        XCTAssertFalse(config.warnings.contains { $0["message"]?.contains("exposes no") == true }, "Mode all exposes everything")
    }

    func testFolderThatCannotBeOpenedIsNotAMissingConfig() throws {
        let original = Data(#"{"configVersion": 2, "accessoryFilterMode": "allowlist", "allowedAccessoryIDs": ["ID-1"]}"#.utf8)
        try original.write(to: configFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        let config = HomeClawConfig(directory: directory)
        XCTAssertEqual(config.filterMode, "allowlist")
        XCTAssertNil(config.allowedIDs)
        XCTAssertEqual(codes(config), ["config_unreadable", "empty_allow_list"])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        config.temperatureUnit = "C"
        XCTAssertEqual(try Data(contentsOf: configFile), original, "The old allow list must survive")
        XCTAssertEqual(HomeClawConfig(directory: directory).allowedIDs, ["ID-1"])
    }

    func testMissingConfigFolderStartsWithDefaults() {
        let config = HomeClawConfig(directory: directory.appendingPathComponent("new"))
        XCTAssertEqual(config.filterMode, "all")
        XCTAssertEqual(codes(config), [])
        config.temperatureUnit = "C"
        XCTAssertEqual(HomeClawConfig(directory: directory.appendingPathComponent("new")).temperatureUnit, "C")
    }

    func testMissingConfigStartsWithDefaults() throws {
        let config = HomeClawConfig(directory: directory)
        XCTAssertEqual(config.filterMode, "all")
        XCTAssertEqual(codes(config), [])
        XCTAssertEqual(try backups(), [])
    }
}
