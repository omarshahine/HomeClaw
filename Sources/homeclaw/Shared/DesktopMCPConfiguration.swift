import Foundation

enum DesktopMCPConfiguration {
    static let configPath = AppConfig.realHomeDirectory
        + "/Library/Application Support/Claude/claude_desktop_config.json"
    static let cliPath = Bundle.main.bundlePath + "/Contents/MacOS/homeclaw-cli"
    static let serverName = "homeclaw"
    static let legacyName = "homekit-bridge"
    @MainActor static private(set) var migratedAtLaunch = false

    static func configurationJSON(cli: String) throws -> String {
        let entry: [String: Any] = ["command": cli, "args": ["mcp"]]
        let data = try JSONSerialization.data(
            withJSONObject: ["mcpServers": [serverName: entry]],
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    @MainActor static func migrateAtLaunch() {
        do {
            migratedAtLaunch = try update(at: URL(fileURLWithPath: configPath), cli: cliPath, migrationOnly: true)
        } catch {
            AppLogger.app.error("Could not update Claude Desktop. Check Settings > Integrations.")
        }
    }

    static func isUsable(
        _ entry: [String: Any]?,
        isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
    ) -> Bool {
        guard let command = entry?["command"] as? String,
              entry?["args"] as? [String] == ["mcp"] else { return false }
        if command == "homeclaw-cli" {
            let path = (entry?["env"] as? [String: Any])?["PATH"] as? String
                ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
            return path.split(separator: ":").contains { directory in
                directory.hasPrefix("/") && isExecutable("\(directory)/homeclaw-cli")
            }
        }
        return command.hasSuffix("/homeclaw-cli") && isExecutable(command)
    }

    private static func isBundledNodeEntry(_ entry: [String: Any], cli: String) -> Bool {
        guard let command = entry["command"] as? String,
              command == "node" || command.hasSuffix("/node"),
              let args = entry["args"] as? [String], args.count == 1 else { return false }
        let suffix = "/Contents/MacOS/homeclaw-cli"
        guard cli.hasPrefix("/"), cli.hasSuffix(suffix) else { return false }
        let bundlePath = cli.dropLast(suffix.count)
        guard bundlePath.hasSuffix(".app") else { return false }
        return args[0] == bundlePath + "/Contents/Resources/mcp-server.js"
    }

    /// Automatic updates keep the original server key and any custom options.
    /// Explicit installation can also create a missing entry.
    @discardableResult
    static func update(
        at url: URL, cli: String, migrationOnly: Bool,
        isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)
    ) throws -> Bool {
        let files = FileManager.default
        guard isExecutable(cli) else { throw CocoaError(.fileNoSuchFile) }
        let original: Data?
        do {
            let attributes = try files.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            original = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            if migrationOnly { return false }
            original = nil
        }
        var config: [String: Any] = [:]
        if let original {
            guard let object = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            config = object
        }
        if let value = config["mcpServers"], !(value is [String: Any]) {
            throw CocoaError(.fileReadCorruptFile)
        }
        var servers = config["mcpServers"] as? [String: Any] ?? [:]
        // Reinstall must reuse the key selected by migration. Only consolidate
        // duplicates that are provably owned by this copy of the app.
        func belongsToBundle(_ value: Any?) -> Bool {
            guard let entry = value as? [String: Any] else { return false }
            return isBundledNodeEntry(entry, cli: cli)
                || (entry["command"] as? String == cli && entry["args"] as? [String] == ["mcp"])
        }
        let ownsLegacy = belongsToBundle(servers[legacyName])
        let key = servers[serverName] == nil && ownsLegacy ? legacyName : serverName
        // Explicit reinstall replaces the primary command with this CLI.
        let duplicate = key == serverName && ownsLegacy
            && (!migrationOnly || belongsToBundle(servers[serverName]))
        var entry = servers[key] as? [String: Any] ?? [:]
        if migrationOnly && !duplicate && !isBundledNodeEntry(entry, cli: cli) { return false }
        if duplicate { servers.removeValue(forKey: legacyName) }
        entry["command"] = cli
        entry["args"] = ["mcp"]
        servers[key] = entry
        config["mcpServers"] = servers
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys])
        if let original {
            let backup = url.appendingPathExtension("homeclaw-\(UUID().uuidString).bak")
            try files.copyItem(at: url, to: backup)
            guard try Data(contentsOf: backup) == original, try Data(contentsOf: url) == original else {
                throw CocoaError(.fileWriteUnknown)
            }
            try data.write(to: url, options: .atomic)
        } else {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .withoutOverwriting)
        }
        return true
    }
}
