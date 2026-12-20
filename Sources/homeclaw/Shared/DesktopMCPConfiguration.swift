import Foundation

enum DesktopMCPConfiguration {
    static let configPath = AppConfig.realHomeDirectory
        + "/Library/Application Support/Claude/claude_desktop_config.json"
    static let cliPath = Bundle.main.bundlePath + "/Contents/MacOS/homeclaw-cli"
    static let serverName = "homeclaw"
    static let legacyName = "homekit-bridge"
    @MainActor static private(set) var migratedAtLaunch = false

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

    private static func isBundledNodeEntry(_ entry: [String: Any]) -> Bool {
        guard let command = entry["command"] as? String,
              command == "node" || command.hasSuffix("/node"),
              let args = entry["args"] as? [String], args.count == 1 else { return false }
        return args[0].hasPrefix("/") && args[0].hasSuffix("/HomeClaw.app/Contents/Resources/mcp-server.js")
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
        if migrationOnly {
            var changed = false
            for key in [serverName, legacyName] {
                guard var entry = servers[key] as? [String: Any], isBundledNodeEntry(entry) else { continue }
                entry["command"] = cli
                entry["args"] = ["mcp"]
                servers[key] = entry
                changed = true
            }
            guard changed else { return false }
        } else {
            servers.removeValue(forKey: legacyName)
            servers[serverName] = ["command": cli, "args": ["mcp"]]
        }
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
