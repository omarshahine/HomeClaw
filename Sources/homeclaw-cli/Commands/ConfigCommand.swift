import ArgumentParser
import Foundation

struct Config: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "View or update HomeClaw configuration"
    )

    @Option(name: .long, help: "Set active home by name or UUID")
    var defaultHome: String?

    @Flag(name: .long, help: "Reset default home to primary home")
    var clear = false

    @Option(name: .long, help: "Set filter mode: 'all' or 'allowlist'")
    var filterMode: String?

    @Option(name: .long, help: "Set allowed accessory IDs (comma-separated UUIDs)")
    var allowAccessories: String?

    @Option(name: .long, help: "Set webhook base URL (e.g. http://127.0.0.1:18789)")
    var webhookURL: String?

    @Option(name: .long, help: "Set webhook bearer token")
    var webhookToken: String?

    @Option(name: .long, help: "Enable or disable webhook (true/false)")
    var webhookEnabled: String?

    @Flag(name: .long, help: "Send a test event to the configured webhook URL")
    var webhookTest = false

    @Flag(name: .long, help: "Reset the webhook circuit breaker without toggling")
    var webhookReset = false

    @Flag(name: .long, help: "Show all accessories with their allowed status")
    var listDevices = false

    @Flag(name: .long, help: "Output raw JSON")
    var json = false

    func run() throws {
        // List devices mode
        if listDevices {
            try showDeviceList()
            return
        }

        // Webhook test
        if webhookTest {
            try runWebhookTest()
            return
        }

        // Webhook circuit breaker reset
        if webhookReset {
            let response = try SocketClient.send(command: "webhook_reset")
            guard response.success else {
                throw CommandFailure(response.error ?? "Unknown error")
            }
            if shouldOutputJSON(json) {
                printJSON(response.data?.value)
            } else {
                print("Circuit breaker reset to closed.")
            }
            return
        }

        if clear {
            // Find the primary home and set it as default
            let homesResponse = try SocketClient.send(command: "list_homes")
            var primaryID: String?
            if let homesList = homesResponse.data?.value as? [[String: Any]] {
                if let primary = homesList.first(where: { $0["is_primary"] as? Bool == true }) {
                    primaryID = primary["id"] as? String
                } else if let first = homesList.first {
                    primaryID = first["id"] as? String
                }
            }
            guard let homeID = primaryID else {
                throw CommandFailure("No homes available")
            }
            let response = try SocketClient.send(
                command: "set_config",
                args: ["default_home_id": homeID]
            )
            guard response.success else {
                throw CommandFailure(response.error ?? "Unknown error")
            }
            if shouldOutputJSON(json) {
                printJSON(response.data?.value)
            } else {
                print("Active home reset to primary home.")
            }
            return
        }

        // Apply webhook settings
        if webhookURL != nil || webhookToken != nil || webhookEnabled != nil {
            var args: [String: String] = [:]
            if var url = webhookURL {
                // Validate and auto-fix URLs with path suffixes that HomeClaw appends automatically
                let suffixes = ["/hooks/wake", "/hooks/agent", "/hooks/homeclaw", "/hooks"]
                for suffix in suffixes where url.hasSuffix(suffix) {
                    let stripped = String(url.dropLast(suffix.count))
                    print("\u{26A0}\u{FE0F}  URL should be the base gateway URL (e.g. http://127.0.0.1:18789)")
                    print("   HomeClaw appends \(suffix) automatically.")
                    print("   Stripping path suffix: \(url) \u{2192} \(stripped)")
                    url = stripped
                    break
                }
                args["url"] = url
            }
            if let token = webhookToken { args["token"] = token }
            if let enabled = webhookEnabled {
                guard enabled == "true" || enabled == "false" else {
                    throw ValidationError("--webhook-enabled must be 'true' or 'false'")
                }
                args["enabled"] = enabled
            }
            let response = try SocketClient.send(command: "set_webhook", args: args)
            guard response.success else {
                throw CommandFailure(response.error ?? "Unknown error")
            }
            if shouldOutputJSON(json) {
                printJSON(response.data?.value)
            } else {
                print("Webhook configuration updated.")
                if let data = response.data?.value as? [String: Any],
                   let wh = data["webhook"] as? [String: Any]
                {
                    let enabled = wh["enabled"] as? Bool ?? false
                    let url = wh["url"] as? String ?? ""
                    print("  Enabled: \(enabled)")
                    print("  URL:     \(url)")
                }
            }
            return
        }

        // Apply settings if any options provided
        if defaultHome != nil || filterMode != nil || allowAccessories != nil {
            var args: [String: Any] = [:]

            if let home = defaultHome {
                args["default_home_id"] = home
            }
            if let mode = filterMode {
                guard mode == "all" || mode == "allowlist" else {
                    throw ValidationError("Filter mode must be 'all' or 'allowlist'")
                }
                args["accessory_filter_mode"] = mode
            }
            if let ids = allowAccessories {
                args["allowed_accessory_ids"] = ids.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            }

            let response = try SocketClient.sendAny(command: "set_config", args: args)
            guard response.success else {
                throw CommandFailure(response.error ?? "Unknown error")
            }
            if shouldOutputJSON(json) {
                printJSON(response.data?.value)
            } else {
                print("Configuration updated.")
                if let data = response.data?.value as? [String: Any] {
                    printConfigSummary(data)
                }
            }
            return
        }

        // Show current config
        let response = try SocketClient.send(command: "get_config")
        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let data = response.data?.value as? [String: Any] else {
            print("Could not parse config.")
            return
        }

        let config = data["config"] as? [String: Any] ?? [:]
        let defaultID = config["default_home_id"] as? String
        let mode = config["accessory_filter_mode"] as? String ?? "all"

        print("HomeClaw Configuration")
        print("  Config file:   ~/Library/Application Support/HomeClaw/config.json")

        // Resolve active home name from available homes
        let homes = data["available_homes"] as? [[String: Any]] ?? []
        let activeHome = homes.first(where: { ($0["is_selected"] as? Bool) == true })
        let activeName = activeHome?["name"] as? String
        if let activeName {
            print("  Active home:   \(activeName)")
        } else if let defaultID {
            print("  Active home:   \(defaultID)")
        } else {
            print("  Active home:   (primary home)")
        }
        print("  Filter mode:   \(mode)")
        print("  Accessories:   \(Self.accessorySummary(data))")
        configurationWarningLines(config).forEach { print($0) }

        // Webhook status
        if let webhook = config["webhook"] as? [String: Any] {
            let whEnabled = webhook["enabled"] as? Bool ?? false
            let whURL = webhook["url"] as? String ?? ""
            if whEnabled && !whURL.isEmpty {
                print("  Webhook:       enabled")
                print("    URL:         \(whURL)")
                let endpoint = webhook["webhook_endpoint"] as? String ?? "/hooks/homeclaw"
                print("    Endpoint:    \(whURL)\(endpoint)")
            } else {
                print("  Webhook:       \(whEnabled ? "enabled" : "disabled")")
            }
        }

        if !homes.isEmpty {
            print("\nAvailable homes:")
            for home in homes {
                let name = home["name"] as? String ?? "Unknown"
                let id = home["id"] as? String ?? "?"
                let accessories = home["accessory_count"] as? Int ?? 0
                let isSelected = home["is_selected"] as? Bool ?? false
                let marker = isSelected ? " *" : ""
                print("  \(name) (\(accessories) accessories) [\(id)]\(marker)")
            }
        }
    }

    static func accessorySummary(_ data: [String: Any]) -> String {
        if data["homekit_ready"] as? Bool == false {
            return "HomeKit discovery pending"
        }
        let totalCount = data["total_accessories"] as? Int ?? 0
        let filteredCount = data["filtered_accessories"] as? Int ?? 0
        return "\(filteredCount) of \(totalCount) exposed"
    }

    private func showDeviceList() throws {
        // Get all accessories (unfiltered)
        let allResponse = try SocketClient.send(command: "list_all_accessories")
        guard allResponse.success else {
            throw CommandFailure(allResponse.error ?? "Unknown error")
        }

        // Get current config for allowed IDs
        let configResponse = try SocketClient.send(command: "get_config")
        var mode = "all"
        var allowedIDs: [String] = []
        var warnings: [String] = []
        if let configData = configResponse.data?.value as? [String: Any],
           let config = configData["config"] as? [String: Any]
        {
            mode = config["accessory_filter_mode"] as? String ?? "all"
            if let ids = config["allowed_accessory_ids"] as? [String] {
                allowedIDs = ids
            }
            warnings = configurationWarningLines(config)
        }

        if shouldOutputJSON(json) {
            printJSON(allResponse.data?.value)
            return
        }

        guard let accessories = allResponse.data?.value as? [[String: Any]] else {
            print("No accessories found.")
            return
        }

        print("All Accessories (filter mode: \(mode))")
        print("")

        // Group by room
        var grouped: [String: [[String: Any]]] = [:]
        for acc in accessories {
            let room = acc["room"] as? String ?? "No Room"
            grouped[room, default: []].append(acc)
        }

        var allowedCount = 0
        for room in grouped.keys.sorted() {
            print("  \(room):")
            for acc in grouped[room]! {
                let id = acc["id"] as? String ?? "?"
                let name = acc["name"] as? String ?? "Unknown"
                let category = acc["category"] as? String ?? ""
                let isAllowed = mode == "all" || allowedIDs.contains(id)
                let marker = isAllowed ? "\u{2611}" : "\u{2610}"
                if isAllowed { allowedCount += 1 }
                print("    \(marker) \(name)  (\(category))  [\(id)]")
            }
        }
        print("\n\(allowedCount) of \(accessories.count) accessories exposed")
        warnings.forEach { print($0) }
    }

    private func runWebhookTest() throws {
        let response = try SocketClient.send(command: "webhook_test")
        guard response.success else {
            throw CommandFailure(response.error ?? "Unknown error")
        }

        if shouldOutputJSON(json) {
            printJSON(response.data?.value)
            return
        }

        guard let data = response.data?.value as? [String: Any] else {
            print("Could not parse test result.")
            return
        }

        let url = data["url"] as? String ?? "?"
        let status = data["status"] as? Int ?? 0
        let ok = data["ok"] as? Bool ?? false
        let body = data["body"] as? String ?? ""
        let error = data["error"] as? String

        print("Testing webhook \u{2192} \(url)")
        if ok {
            print("  Status: \(status) OK")
            if !body.isEmpty { print("  Body:   \(body)") }
            print("  \u{2705} Webhook is working")
        } else if let error {
            print("  \u{274C} Connection failed: \(error)")
            if url.contains("/hooks/hooks/") {
                print("  Hint: URL appears to have a doubled path. Check --webhook-url value.")
            }
        } else {
            print("  Status: \(status)")
            if !body.isEmpty { print("  Body:   \(body)") }
            print("  \u{274C} Webhook delivery failed \u{2014} check the URL")
            if url.contains("/hooks/hooks/") {
                print("  Hint: URL appears to have a doubled path. Check --webhook-url value.")
            }
        }
    }

    private func printConfigSummary(_ config: [String: Any]) {
        let mode = config["accessory_filter_mode"] as? String ?? "all"
        print("  Filter mode: \(mode)")
        if let ids = config["allowed_accessory_ids"] as? [String] {
            print("  Allowed accessories: \(ids.count)")
        }
        configurationWarningLines(config).forEach { print($0) }
    }
}
