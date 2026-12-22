import XCTest
@testable import HomeClaw

@MainActor
final class MCPSocketRelayTests: XCTestCase {
    private func request(
        _ command: String, _ args: [String: Any] = [:],
        registry: any MCPToolRegistry = HomeClawMCPToolRegistry.shared,
        control: (any MCPAccessoryControl)? = nil, homeRouting: (any SocketHomeRouting)? = nil
    ) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["command": command, "args": args])
        let line = await SocketServer.shared.processRequest(data, registry: registry, control: control, homeRouting: homeRouting)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }

    func testListReturnsAllCanonicalDescriptors() async throws {
        let reply = try await request("mcp_tools")
        let tools = try XCTUnwrap(reply["data"] as? NSArray)
        XCTAssertEqual(reply["success"] as? Bool, true)
        XCTAssertEqual(tools.count, 10)
        XCTAssertEqual(tools, try JSONSerialization.jsonObject(with: ToolHandlers.allToolsJSON) as? NSArray)
    }

    func testDiscoveryAdvertisesBooleanAccessoryPreview() async throws {
        let reply = try await request("mcp_tools")
        let tools = try XCTUnwrap(reply["data"] as? [[String: Any]])
        let accessories = try XCTUnwrap(tools.first { $0["name"] as? String == "homekit_accessories" })
        let schema = try XCTUnwrap(accessories["inputSchema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        let preview = try XCTUnwrap(properties["dry_run"] as? [String: Any])
        XCTAssertEqual(preview["type"] as? String, "boolean")
    }

    func testRelayVersionIsOptInAndListsTheSameTools() async throws {
        let plain = try await request("mcp_tools")
        let versioned = try await request("mcp_tools", ["include_relay_version": true])
        let payload = try XCTUnwrap(versioned["data"] as? [String: Any])
        XCTAssertEqual(payload["relay_version"] as? Int, 1)
        XCTAssertEqual(payload["tools"] as? NSArray, plain["data"] as? NSArray)
    }

    func testStatusWithoutArgumentsMatchesDirectCall() async throws {
        let reply = try await request("mcp_call", ["name": "homekit_status"])
        let direct = await ToolHandlers.call(name: "homekit_status", arguments: Data("{}".utf8))
        XCTAssertEqual(reply["success"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(reply["data"] as? NSDictionary), try JSONSerialization.jsonObject(with: direct) as? NSDictionary)
    }

    func testStatusMatchesSocketAndHTTPKeepsLocalDetailsPrivate() async throws {
        let direct = try await request("status")
        let relay = try await request("mcp_call", ["name": "homekit_status"])
        let status = try XCTUnwrap(relay["data"] as? NSDictionary)
        XCTAssertEqual(status, direct["data"] as? NSDictionary)
        let cache = try XCTUnwrap(status["cache"] as? NSDictionary)
        XCTAssertNotNil(cache["cached_accessories"])
        XCTAssertNotNil(cache["is_stale"])
        let http = await HomeClawMCPToolRegistry.http.call(name: "homekit_status", arguments: Data("{}".utf8))
        let limited = try XCTUnwrap(JSONSerialization.jsonObject(with: http) as? NSDictionary)
        XCTAssertEqual(status["homes"] as? Int, HomeKitManager.shared.homeCount)
        XCTAssertEqual(status["homes"] as? Int, limited["homes"] as? Int)
        XCTAssertNil(limited["webhook"])
        XCTAssertNil(limited["cache"])
    }

    func testConfigGetMatchesSocketSummaryBeforeHomeKitIsReady() async throws {
        XCTAssertFalse(HomeKitManager.shared.isReady)
        func summary(_ command: String, _ args: [String: Any] = [:]) async throws -> NSDictionary {
            let completed = expectation(description: command + " returned without waiting for HomeKit")
            let data = try JSONSerialization.data(withJSONObject: ["command": command, "args": args])
            let task = Task { @MainActor in
                defer { completed.fulfill() }
                return await SocketServer.shared.processRequest(data)
            }
            let result = await XCTWaiter.fulfillment(of: [completed], timeout: 2)
            XCTAssertEqual(result, .completed)
            guard result == .completed else {
                task.cancel()
                throw CancellationError()
            }
            let response = Data((await task.value).utf8)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? NSDictionary)
            XCTAssertEqual(reply["success"] as? Bool, true)
            return try XCTUnwrap(reply["data"] as? NSDictionary)
        }
        let direct = try await summary("get_config")
        let implicit = try await summary("mcp_call", ["name": "homekit_config"])
        let explicit = try await summary("mcp_call", ["name": "homekit_config", "arguments": ["action": "get"]])
        XCTAssertEqual(implicit, direct)
        XCTAssertEqual(explicit, direct)
        XCTAssertNotNil(implicit["config"] as? NSDictionary)
        XCTAssertEqual(implicit["homekit_ready"] as? Bool, false)
        XCTAssertEqual(implicit["available_homes"] as? NSArray, [])
        XCTAssertEqual(implicit["total_accessories"] as? Int, 0)
        XCTAssertNotNil(implicit["filtered_accessories"] as? Int)
    }

    func testWebhookStatusProjectsSocketCircuitFields() async throws {
        let breaker = WebhookCircuitBreaker.shared
        breaker.manualReset()
        defer { breaker.manualReset() }
        for _ in 0..<WebhookCircuitBreaker.failureThreshold { breaker.recordFailure() }
        let relay = try await request("mcp_call", ["name": "homekit_webhook"])
        let webhook = try XCTUnwrap(relay["data"] as? NSDictionary)
        XCTAssertEqual(webhook["circuit_state"] as? String, "softOpen")
        XCTAssertNotNil(webhook["url_configured"] as? Bool)
        XCTAssertEqual(webhook["soft_trip_count"] as? Int, 1)
        XCTAssertGreaterThan(try XCTUnwrap(webhook["remaining_seconds"] as? Int), 0)
        XCTAssertNil(webhook["token"])
    }

    func testSetupAutomaticallyProbesAndKeepsSetupOnFailure() async throws {
        let setup = ["webhook": ["enabled": true]]
        var attempts = 0
        let reply = await ToolHandlers.setupResult(setup) {
            attempts += 1
            return ["ok": true, "status": 200]
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(reply["setup"] as? NSDictionary, setup as NSDictionary)
        XCTAssertEqual((reply["test"] as? NSDictionary)?["status"] as? Int, 200)
        let failed = await ToolHandlers.setupResult(setup) { throw URLError(.timedOut) }
        XCTAssertEqual(failed["setup"] as? NSDictionary, setup as NSDictionary)
        XCTAssertNotNil((failed["test"] as? NSDictionary)?["error"])
    }

    func testEventDefaultMatchesNodeSocketAndExplicitLimitsWin() {
        XCTAssertEqual(ToolHandlers.eventLimit([:]), 100)
        XCTAssertEqual(ToolHandlers.eventLimit(["limit": 7]), 7)
        XCTAssertEqual(ToolHandlers.eventLimit(["limit": "8"]), 8)
    }

    func testEventHistoryKeepsExplicitLargeLocalLimits() {
        let args = ["limit": 1500]
        XCTAssertTrue(ToolHandlers.validateArguments(args, tool: "homekit_events"))
        XCTAssertEqual(ToolHandlers.eventLimit(args), ToolHandlers.eventLimit(["limit": "1500"]))
        XCTAssertEqual(ToolHandlers.eventLimit(args), 1500)
        XCTAssertFalse(ToolHandlers.validateArguments(args, tool: "homekit_events", isHTTP: true))
        XCTAssertFalse(ToolHandlers.validateArguments(["limit": 0], tool: "homekit_events"))
    }

    func testLocalEventLimitAcceptsLegacyPositiveIntegerStringsOnly() {
        for value in ["8", "1500"] {
            let args = ["limit": value]
            XCTAssertTrue(ToolHandlers.validateArguments(args, tool: "homekit_events"))
            XCTAssertFalse(ToolHandlers.validateArguments(args, tool: "homekit_events", isHTTP: true))
            XCTAssertEqual(ToolHandlers.eventLimit(args), Int(value))
        }
        for value in ["0", "-1", "1.5", "all", ""] {
            XCTAssertFalse(ToolHandlers.validateArguments(["limit": value], tool: "homekit_events"), value)
        }
    }

    func testAutomationDryRunMatchesLegacyStringAndBooleanForms() {
        let tool = "homekit_automations"
        for action in ["create", "create_time", "create_presence", "delete", "add_condition", "edit"] {
            for (value, preview) in [(true, true), (false, false), ("true", true), ("false", false)] as [(Any, Bool)] {
                let args: [String: Any] = ["action": action, "dry_run": value]
                XCTAssertTrue(ToolHandlers.validateArguments(args, tool: tool))
                XCTAssertEqual(ToolHandlers.dryRunValue(args, tool: tool), preview)
            }
            for invalid in ["TRUE", "yes", "1", 1, 0, NSNull()] as [Any] {
                XCTAssertFalse(ToolHandlers.validateArguments(["action": action, "dry_run": invalid], tool: tool))
            }
        }
        for action in ["append_event", "retarget_event", "edit_threshold", "migrate_actions"] {
            XCTAssertFalse(ToolHandlers.validateArguments(["action": action, "dry_run": "false"], tool: tool))
        }
        XCTAssertFalse(ToolHandlers.validateArguments(["dry_run": "true"], tool: "homekit_accessories"))
    }

    func testEmptyAccessoryAllowlistUpdatePreservesStoredIDs() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = HomeClawConfig(directory: directory)
        let allowedID = UUID().uuidString
        _ = try await ToolHandlers.setConfig([
            "accessory_filter_mode": "allowlist", "allowed_accessory_ids": [allowedID],
        ], config: config)

        let reply = try await ToolHandlers.setConfig(["allowed_accessory_ids": [String]()], config: config)
        XCTAssertEqual(reply["accessory_filter_mode"] as? String, "allowlist")
        XCTAssertEqual(reply["allowed_accessory_ids"] as? [String], [allowedID])
        let reloaded = HomeClawConfig(directory: directory)
        XCTAssertEqual(reloaded.filterMode, "allowlist")
        XCTAssertEqual(reloaded.allowedIDs, [allowedID])
    }

    func testAccessoryFilterModeOnlyAppliesValidNonemptyValues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = HomeClawConfig(directory: directory)
        let allowedID = UUID().uuidString
        let initial = try await ToolHandlers.setConfig([
            "accessory_filter_mode": "allowlist", "allowed_accessory_ids": [allowedID],
        ], config: config)
        XCTAssertEqual(initial["accessory_filter_mode"] as? String, "allowlist")

        let empty = try await ToolHandlers.setConfig(["accessory_filter_mode": ""], config: config)
        XCTAssertEqual(empty["accessory_filter_mode"] as? String, "allowlist")

        do {
            _ = try await ToolHandlers.setConfig([
                "accessory_filter_mode": "unsupported", "allowed_accessory_ids": [UUID().uuidString],
            ], config: config)
            XCTFail("Expected an invalid filter mode to be rejected")
        } catch HomeKitManager.ControlError.invalidArgument(let message) {
            XCTAssertTrue(message.contains("accessory_filter_mode"))
        }
        let reloaded = HomeClawConfig(directory: directory)
        XCTAssertEqual(reloaded.filterMode, "allowlist")
        XCTAssertEqual(reloaded.allowedIDs, [allowedID])

        let all = try await ToolHandlers.setConfig(["accessory_filter_mode": "all"], config: config)
        XCTAssertEqual(all["accessory_filter_mode"] as? String, "all")
    }

    func testAutomationEditClearDurationMatchesLegacyBooleanForms() {
        let tool = "homekit_automations"
        for (value, shouldClear) in [(true, true), (false, false), ("true", true), ("false", false)] as [(Any, Bool)] {
            let args: [String: Any] = ["action": "edit", "clear_duration": value]
            XCTAssertTrue(ToolHandlers.validateArguments(args, tool: tool))
            XCTAssertEqual(ToolHandlers.clearDurationValue(args, tool: tool), shouldClear)
        }
        for invalid in ["TRUE", "yes", "1", 1, 0, NSNull()] as [Any] {
            XCTAssertFalse(ToolHandlers.validateArguments(["action": "edit", "clear_duration": invalid], tool: tool))
        }
        XCTAssertFalse(ToolHandlers.validateArguments(["action": "create_time", "clear_duration": "true"], tool: tool))
        XCTAssertFalse(ToolHandlers.validateArguments(["action": "edit", "clear_duration": "true"], tool: "homekit_manage"))
    }

    func testMCPFlagsRequireJSONBooleans() async throws {
        for (flag, tool) in [
            ("verify", "homekit_accessories"), ("no_refresh", "homekit_accessories"),
            ("enabled", "homekit_webhook"), ("allow_mixed", "homekit_manage"),
            ("clear_duration", "homekit_automations"),
        ] {
            for number in [0, 1] {
                let reply = try await request("mcp_call", ["name": tool, "arguments": [flag: number]])
                XCTAssertEqual(reply["error"] as? String, "Invalid arguments", "\(flag): \(number)")
            }
            for boolean in [true, false] {
                XCTAssertTrue(ToolHandlers.validateArguments([flag: boolean], tool: tool), flag)
            }
        }
    }

    func testInvalidCallsFailClosed() async throws {
        let unknown = try await request("mcp_call", ["name": "unknown"])
        XCTAssertEqual(unknown["success"] as? Bool, false)
        XCTAssertEqual(unknown["error"] as? String, "Unknown tool: unknown")
        let malformed = try await request("mcp_call", ["name": "homekit_status", "arguments": []])
        XCTAssertEqual(malformed["success"] as? Bool, false)
        let invalid = try await request("mcp_call", ["name": "homekit_accessories", "arguments": ["dry_run": "yes"]])
        XCTAssertEqual(invalid["error"] as? String, "Invalid arguments")
    }

    func testUnexpectedEnvelopeKeysNeverReachWriteHandler() async throws {
        let control = ["action": "control", "accessory_id": "fixture", "characteristic": "power", "value": "on"]
        let misplaced: [String: Any] = [
            "dry_run": true, "home_id": DemoFixtures.homeID, "home": DemoFixtures.homeID, "unknown": NSNull(),
        ]
        for (key, value) in misplaced {
            let args: [String: Any] = ["name": "homekit_accessories", "arguments": control, key: value]
            let reply = try await request("mcp_call", args, registry: UnexpectedCallRegistry())
            XCTAssertEqual(reply["success"] as? Bool, false, key)
            XCTAssertTrue(try XCTUnwrap(reply["error"] as? String).contains("args.arguments"), key)
        }
    }

    func testRawControlRejectsNonStringHomeSelectorsBeforeDispatch() async throws {
        let control = RecordingControl()
        let invalidSelectors: [Any] = [NSNull(), 12]

        for key in ["home_id", "home"] {
            for invalid in invalidSelectors {
                let response = try await request("control", [
                    "id": "fixture", "characteristic": "power", "value": "on", key: invalid,
                ], control: control)
                XCTAssertEqual(response["success"] as? Bool, false)
                XCTAssertEqual(response["error"] as? String, "'\(key)' must be a home UUID or name")
            }
        }
        XCTAssertEqual(control.previews, 0)
        XCTAssertEqual(control.writes, 0)
    }

    func testRawHomeScopedWritesDispatchOnlyWithTheResolvedSelector() async throws {
        let commandArgs: [(String, [String: String])] = [
            ("control", ["id": "fixture", "characteristic": "power", "value": "on"]),
            ("trigger_scene", ["id": "fixture"]),
            ("delete_scene", ["name": "fixture"]),
        ]

        for (command, args) in commandArgs {
            let recorder = RecordingControl()
            for invalid in [
                ["home": ""], ["home_id": " \t"], ["home": "Annex", "home_id": "Main"],
            ] {
                let response = try await request(command, args.merging(invalid) { _, new in new },
                                                 control: recorder, homeRouting: recorder)
                XCTAssertEqual(response["success"] as? Bool, false, command)
                let message = try XCTUnwrap(response["error"] as? String)
                XCTAssertTrue(message.contains(invalid.count == 2 ? "same home" : "must not be blank"), message)
                XCTAssertTrue(recorder.homeScopes.isEmpty, command)
            }

            for selectors: [String: String] in [
                ["home": "Annex"], ["home_id": "Annex"], ["home": "Annex", "home_id": "ANNEX-ID"], [:],
            ] {
                let response = try await request(command, args.merging(selectors) { _, new in new },
                                                 control: recorder, homeRouting: recorder)
                XCTAssertEqual(response["success"] as? Bool, true, "\(command) \(selectors)")
            }
            XCTAssertEqual(recorder.homeScopes, ["ANNEX-ID", "ANNEX-ID", "ANNEX-ID", nil], command)
        }
    }

    func testRawSceneTriggerRejectsDryRunWithoutExecuting() async throws {
        let recorder = RecordingControl()

        for preview: Any in [true, "TrUe"] {
            let reply = try await request("trigger_scene", [
                "id": "fixture", "home": "Annex", "dry_run": preview,
            ], homeRouting: recorder)
            XCTAssertEqual(reply["success"] as? Bool, false)
            XCTAssertEqual(reply["error"] as? String, "Command 'trigger_scene' does not support dry_run")
            XCTAssertTrue(recorder.homeScopes.isEmpty)
        }

        for apply: Any? in [nil, false, "FaLsE"] {
            var args: [String: Any] = ["id": "fixture", "home": "Annex"]
            args["dry_run"] = apply
            let reply = try await request("trigger_scene", args, homeRouting: recorder)
            XCTAssertEqual(reply["success"] as? Bool, true)
        }
        XCTAssertEqual(recorder.homeScopes, ["ANNEX-ID", "ANNEX-ID", "ANNEX-ID"])
    }

    func testRawCacheRefreshRejectsDryRun() async throws {
        let reply = try await request("refresh_cache", ["dry_run": true])
        XCTAssertEqual(reply["success"] as? Bool, false)
        XCTAssertEqual(reply["error"] as? String, "Command 'refresh_cache' does not support dry_run")
    }

    func testMCPRejectsUnsupportedWritePreviewsBeforeDispatch() async throws {
        // If the guard regresses, missing IDs and invalid configuration keep
        // these requests from invoking HomeKit writes or changing settings.
        let requests: [(String, [String: Any])] = [
            ("homekit_scenes", ["action": "trigger"]),
            ("homekit_automations", ["action": "enable"]),
            ("homekit_automations", ["action": "disable"]),
            ("homekit_config", ["action": "set", "accessory_filter_mode": "invalid"]),
            ("homekit_webhook", ["action": "setup", "url": ""]),
        ]
        for (tool, args) in requests {
            var arguments = args
            arguments["dry_run"] = true
            let reply = try await request("mcp_call", ["name": tool, "arguments": arguments])
            XCTAssertEqual(reply["success"] as? Bool, false, tool)
            XCTAssertEqual(reply["error"] as? String, "This tool action does not support dry_run", tool)
        }
    }

    func testRawControlValidatesDryRunBeforeDispatch() async throws {
        let args = ["id": "fixture", "characteristic": "power", "value": "on"]
        let control = RecordingControl()

        for invalid: Any in ["yes", "", 0, 1, NSNull(), [], [:]] {
            var requestArgs: [String: Any] = args
            requestArgs["dry_run"] = invalid
            let response = try await request("control", requestArgs, control: control)
            XCTAssertEqual(response["success"] as? Bool, false)
            XCTAssertEqual(response["error"] as? String, "'dry_run' must be a boolean")
        }
        let misplaced = try JSONSerialization.data(withJSONObject: [
            "command": "control", "args": args, "dry_run": true,
        ])
        let line = await SocketServer.shared.processRequest(misplaced, control: control)
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(reply["success"] as? Bool, false)
        XCTAssertEqual(reply["error"] as? String, "Put 'dry_run' in args.")
        XCTAssertEqual(control.previews, 0)
        XCTAssertEqual(control.writes, 0)

        for preview: Any in [true, "TrUe"] {
            var requestArgs: [String: Any] = args
            requestArgs["dry_run"] = preview
            let response = try await request("control", requestArgs, control: control)
            XCTAssertEqual(response["success"] as? Bool, true)
        }
        XCTAssertEqual(control.previews, 2)
        XCTAssertEqual(control.writes, 0)

        for apply: Any? in [nil, false, "FaLsE"] {
            var requestArgs: [String: Any] = args
            requestArgs["dry_run"] = apply
            let response = try await request("control", requestArgs, control: control)
            XCTAssertEqual(response["success"] as? Bool, true)
        }
        XCTAssertEqual(control.writes, 3)
    }

    func testMisplacedRootDryRunNeverReachesRegistry() async throws {
        let data = Data(#"{"command":"mcp_call","dry_run":true,"args":{"name":"homekit_status"}}"#.utf8)
        let line = await SocketServer.shared.processRequest(data, registry: UnexpectedCallRegistry())
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(reply["success"] as? Bool, false)
    }

    func testMalformedNestedHomeSelectorsNeverReachRegistry() async throws {
        let selectors: [[String: Any]] = [
            ["home": DemoFixtures.homeID], ["home": "other", "home_id": DemoFixtures.homeID],
            ["home_id": "  "], ["home_id": NSNull()], ["home_id": 1],
        ]
        for selector in selectors {
            let args: [String: Any] = ["name": "homekit_status", "arguments": selector]
            let reply = try await request("mcp_call", args, registry: UnexpectedCallRegistry())
            XCTAssertEqual(reply["success"] as? Bool, false)
            XCTAssertTrue(try XCTUnwrap(reply["error"] as? String).contains("args.arguments.home_id"))
        }
    }

    func testMCPControlRejectsBlankHomeWithoutChangingOmittedScope() async throws {
        let arguments: [String: Any] = [
            "action": "control", "accessory_id": "fixture", "characteristic": "power",
            "value": "1", "dry_run": true,
        ]
        let implicit = try await request("mcp_call", ["name": "homekit_accessories", "arguments": arguments],
                                         registry: FixtureRegistry())
        XCTAssertEqual(implicit["success"] as? Bool, true)
        XCTAssertNil((implicit["data"] as? [String: Any])?["home_id"])

        for blank in ["", " \t"] {
            var explicit = arguments
            explicit["home_id"] = blank
            let response = try await request("mcp_call", ["name": "homekit_accessories", "arguments": explicit],
                                             registry: UnexpectedCallRegistry())
            XCTAssertEqual(response["success"] as? Bool, false)
            XCTAssertEqual(response["error"] as? String, "args.arguments.home_id must be a non-empty string")
        }
    }

    func testManageRejectsEmptyRequiredNames() async throws {
        let actions = [
            ("create_room", "name"), ("create_zone", "name"), ("create_group", "name"),
            ("rename", "new_name"), ("rename_room", "new_name"), ("rename_group", "new_name"),
            ("rename_scene", "new_name"),
        ]
        for (action, field) in actions {
            let arguments: [String: Any] = [
                "action": action, field: "", "id": "fixture", "group": "fixture",
                "members": ["fixture"], "dry_run": true,
            ]
            let reply = try await request("mcp_call", ["name": "homekit_manage", "arguments": arguments])
            XCTAssertEqual(reply["success"] as? Bool, false, action)
            XCTAssertTrue(try XCTUnwrap(reply["error"] as? String).contains(field), action)
        }
    }

    func testControlRejectsEmptyValue() async throws {
        let arguments: [String: Any] = [
            "action": "control", "accessory_id": "fixture", "characteristic": "power",
            "value": "", "dry_run": true,
        ]
        let reply = try await request("mcp_call", ["name": "homekit_accessories", "arguments": arguments],
                                      registry: FixtureRegistry())
        XCTAssertEqual(reply["success"] as? Bool, false)
        XCTAssertTrue(try XCTUnwrap(reply["error"] as? String).contains("and value are required"))
    }

    func testNestedUnknownHomeCannotFallBackToPrimary() async throws {
        let data = Data(#"{"command":"mcp_call","args":{"name":"homekit_status","arguments":{"home_id":"unknown"}}}"#.utf8)
        // No HomeKit manager starts in the test host. Cancel its readiness wait
        // so home resolution checks the host's empty home list immediately.
        let task = Task { @MainActor in await SocketServer.shared.processRequest(data) }
        task.cancel()
        let line = await task.value
        let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(reply["success"] as? Bool, false)
        XCTAssertEqual(reply["error"] as? String, "Home not found: unknown")
    }

    private func control(_ property: String) async throws -> [String: Any] {
        let arguments: [String: Any] = [
            "action": "control", "accessory_id": "fixture", "characteristic": property,
            "value": "1", "dry_run": true, "verify": false, "service_index": 2,
        ]
        return try await request("mcp_call", ["name": "homekit_accessories", "arguments": arguments],
                                 registry: FixtureRegistry())
    }

    func testControlDryRunPreservesSelectorsAndFlags() async throws {
        let reply = try await control("power")
        XCTAssertEqual(reply["success"] as? Bool, true)
        let result = try XCTUnwrap(reply["data"] as? [String: Any])
        XCTAssertEqual(result["dry_run"] as? Bool, true)
        XCTAssertEqual(result["verify"] as? Bool, false)
        XCTAssertEqual(result["service_index"] as? Int, 2)
    }

    func testSecurityStatesRefusedEvenWhenReportedWritable() async throws {
        for property in ["security_system_current_state", "security_system_target_state"] {
            let reply = try await control(property)
            XCTAssertEqual(reply["success"] as? Bool, false)
            XCTAssertEqual(reply["error"] as? String, "Characteristic not writable: \(property)")
        }
    }

    func testPresenceCreationRejectsNonStringScopeLikeSocket() async throws {
        for users in [["current"], 42] as [Any] {
            let arguments: [String: Any] = [
                "action": "create_presence", "name": "Test automation", "presence_event": "arrives",
                "presence_users": users, "dry_run": true,
            ]
            let relay = try await request("mcp_call", ["name": "homekit_automations", "arguments": arguments])
            let direct = try await request("create_presence_automation", arguments)
            XCTAssertEqual(relay["success"] as? Bool, false)
            XCTAssertEqual(relay["error"] as? String, "'presence_users' must be a string: 'home' or 'current'")
            XCTAssertEqual(relay["error"] as? String, direct["error"] as? String)
        }
    }

    func testMigrationUsesSocketValidation() async throws {
        let arguments: [String: Any] = [
            "action": "migrate_actions", "old_accessory": "source", "new_accessories": [" "],
        ]
        let relay = try await request("mcp_call", ["name": "homekit_automations", "arguments": arguments])
        let direct = try await request("migrate_automation_actions", arguments)
        XCTAssertEqual(relay["success"] as? Bool, false)
        XCTAssertEqual(try XCTUnwrap(relay["error"] as? String), direct["error"] as? String)
    }

    func testMigrationRejectsConflictingFlagsBeforeDispatch() async throws {
        for apply in [true, "true"] as [Any] {
            let arguments: [String: Any] = [
                "action": "migrate_actions", "old_accessory": "source", "new_accessories": ["replacement"],
                "apply": apply, "dry_run": true,
            ]
            let relay = try await request("mcp_call", ["name": "homekit_automations", "arguments": arguments])
            let direct = try await request("migrate_automation_actions", arguments)
            for reply in [relay, direct] {
                XCTAssertEqual(reply["success"] as? Bool, false)
                XCTAssertEqual(reply["error"] as? String, "apply and dry_run cannot both be true")
            }
        }
    }

    func testDefaultHomeSelectionResolvesNameAndUUID() async {
        let primary = UUID().uuidString
        let secondary = UUID().uuidString
        let homes = [
            ["id": primary, "name": "Primary"],
            ["id": secondary, "name": "Secondary"],
        ]
        let byName = await HomeKitManager.resolvedDefaultHomeID("secondary") { homes }
        let byID = await HomeKitManager.resolvedDefaultHomeID(secondary) { homes }
        let unknown = await HomeKitManager.resolvedDefaultHomeID("unlisted") { homes }
        XCTAssertEqual(byName, secondary)
        XCTAssertEqual(byID, secondary)
        XCTAssertEqual(unknown, "unlisted")
        for clear in ["", "None"] {
            let result = await HomeKitManager.resolvedDefaultHomeID(clear) {
                XCTFail("Clearing the selection must not wait for HomeKit")
                return []
            }
            XCTAssertNil(result)
        }
    }

    func testDemoControlPreviewDoesNotMutateState() async throws {
        let id = try XCTUnwrap(DemoFixtures.accessories.first { DemoFixtures.accessoryState[$0.id]?["brightness"] != nil }?.id)
        let before = DemoFixtures.accessoryState
        let reply = try await request("mcp_call", ["name": "homekit_accessories", "arguments": [
            "action": "control", "accessory_id": id, "characteristic": "power", "value": "off", "dry_run": true,
        ]], registry: FixtureRegistry(useDemoState: true))
        XCTAssertEqual(reply["success"] as? Bool, true)
        let result = try XCTUnwrap(reply["data"] as? [String: Any])
        XCTAssertEqual(result["dry_run"] as? Bool, true)
        XCTAssertEqual(result["parsed_value"] as? String, "false")
        XCTAssertEqual(result["current_value"] as? String, before[id]?["power_state"])
        XCTAssertEqual(DemoFixtures.accessoryState, before)
    }

    func testDirectPreviewControlForcesDryRunEvenWithFalseFlag() async throws {
        let id = try XCTUnwrap(DemoFixtures.accessories.first { DemoFixtures.accessoryState[$0.id]?["brightness"] != nil }?.id)
        let before = DemoFixtures.accessoryState
        defer { DemoFixtures.accessoryState = before }
        let value = before[id]?["power_state"] == "On" ? "off" : "on"
        let reply = try await request("preview_control", [
            "id": id, "characteristic": "power", "value": value, "dry_run": false,
        ], control: FixtureRegistry(useDemoState: true))
        XCTAssertEqual(reply["success"] as? Bool, true)
        let result = try XCTUnwrap(reply["data"] as? [String: Any])
        XCTAssertEqual(result["dry_run"] as? Bool, true)
        XCTAssertEqual(DemoFixtures.accessoryState, before)
    }

    func testDemoPreviewAndWriteRejectInvalidControlsWithoutMutation() throws {
        let before = DemoFixtures.accessoryState
        defer { DemoFixtures.accessoryState = before }
        let light = try XCTUnwrap(before.first { $0.value["brightness"] != nil }?.key)
        let lock = try XCTUnwrap(before.first { $0.value["lock_current_state"] != nil }?.key)
        func writable(_ id: String, _ name: String) throws -> Bool? {
            let detail = try XCTUnwrap(DemoFixtures.accessoryDetail(id: id, refresh: false))
            let services = try XCTUnwrap(detail["services"] as? [[String: Any]])
            let characteristics = try XCTUnwrap(services.first?["characteristics"] as? [[String: Any]])
            return characteristics.first { $0["name"] as? String == name }?["writable"] as? Bool
        }
        XCTAssertEqual(try writable(light, "brightness"), true)
        XCTAssertEqual(try writable(lock, "lock_current_state"), false)
        let preview = try DemoFixtures.control(id: light, characteristic: "brightness", value: "50", dryRun: true)
        XCTAssertEqual(preview?["valid"] as? Bool, true)
        XCTAssertEqual(DemoFixtures.accessoryState, before)
        let thermostat = try XCTUnwrap(before.first { $0.value["target_heating_cooling_state"] != nil }?.key)
        for (id, property, value) in [(light, "missing", "1"), (light, "brightness", "preview"),
                                      (light, "power", "invalid"), (lock, "lock_current_state", "locked"),
                                      (lock, "lock_target_state", "7"), (thermostat, "target_heating_cooling", "9")] {
            for dryRun in [true, false] {
                XCTAssertThrowsError(try DemoFixtures.control(id: id, characteristic: property, value: value, dryRun: dryRun))
                XCTAssertEqual(DemoFixtures.accessoryState, before)
            }
        }
    }

    func testDemoPreviewAndWriteRejectMismatchedServiceSelectors() throws {
        let lock = try XCTUnwrap(DemoFixtures.accessories.first { $0.category == "lock" })
        let before = DemoFixtures.accessoryState
        defer { DemoFixtures.accessoryState = before }
        for (id, index) in [("missing", nil as Int?), (lock.serviceID, 2), (lock.serviceID, 1)] {
            for dryRun in [true, false] {
                XCTAssertThrowsError(try DemoFixtures.control(
                    id: lock.id, characteristic: "lock_target_state", value: "unlocked",
                    serviceID: id, serviceIndex: index, dryRun: dryRun
                )) { error in
                    guard case HomeKitManager.ControlError.serviceNotFound = error else {
                        return XCTFail("Expected a service mismatch")
                    }
                }
                XCTAssertEqual(DemoFixtures.accessoryState, before)
            }
        }
    }

    func testDemoWriteUpdatesTheSameCharacteristicAsPreview() throws {
        let before = DemoFixtures.accessoryState
        defer { DemoFixtures.accessoryState = before }
        let id = try XCTUnwrap(before.first { $0.value["power_state"] != nil }?.key)
        let value = before[id]?["power_state"] == "On" ? "Off" : "On"
        let result = try XCTUnwrap(DemoFixtures.control(id: id, characteristic: "power", value: value))
        XCTAssertEqual((result["state"] as? [String: String])?["power_state"], value)
        let preview = try XCTUnwrap(DemoFixtures.control(id: id, characteristic: "power", value: value, dryRun: true))
        XCTAssertEqual(preview["current_value"] as? String, value)
    }

    func testDemoPreviewMatchesAdvertisedServiceNameAndType() throws {
        let light = try XCTUnwrap(DemoFixtures.accessories.first { DemoFixtures.accessoryState[$0.id]?["brightness"] != nil })
        let detail = try XCTUnwrap(DemoFixtures.accessoryDetail(id: light.id))
        let service = try XCTUnwrap((detail["services"] as? [[String: Any]])?.first)
        let name = try XCTUnwrap(service["name"] as? String)
        let type = try XCTUnwrap(service["type"] as? String)
        func preview(_ type: String, _ name: String) throws -> [String: Any]? {
            try DemoFixtures.control(
                id: light.id, characteristic: "brightness", value: "50",
                serviceType: type, serviceName: name, serviceID: light.serviceID, dryRun: true)
        }
        XCTAssertNotNil(try preview(type, name))
        XCTAssertThrowsError(try preview(type, "missing"))
        XCTAssertThrowsError(try preview("missing", name))
    }

    func testDemoPreviewAndWriteServicesCanBeUsedForLockRead() throws {
        let lock = try XCTUnwrap(DemoFixtures.accessories.first { $0.category == "lock" })
        let before = DemoFixtures.accessoryState
        defer { DemoFixtures.accessoryState = before }
        for dryRun in [true, false] {
            let result = try XCTUnwrap(DemoFixtures.control(
                id: lock.id, characteristic: "lock_target_state", value: "unlocked",
                serviceID: lock.serviceID, dryRun: dryRun))
            let service = try XCTUnwrap(result["service"] as? [String: String])
            XCTAssertEqual(service["id"], lock.serviceID)
            if dryRun { XCTAssertEqual(result["parsed_value"] as? String, "0") }
            let read = try DemoFixtures.getLockState(
                id: XCTUnwrap(UUID(uuidString: lock.id)), homeID: XCTUnwrap(UUID(uuidString: DemoFixtures.homeID)),
                serviceID: XCTUnwrap(UUID(uuidString: service["id"] ?? "")))
            XCTAssertNotNil(read)
        }
    }

    func testWebhookSetupPreservesFiltersAndEndpoint() throws {
        let existing = HomeClawConfig.WebhookConfig(
            enabled: true, url: "https://example.invalid", token: "fixture",
            events: ["scene_triggered"], webhookEndpoint: "/custom")
        let update = try ToolHandlers.webhookSetup(["token": "replacement"], existing: existing)
        XCTAssertEqual(update.events, existing.events)
        XCTAssertEqual(update.webhookEndpoint, existing.webhookEndpoint)
        XCTAssertEqual(update.url, existing.url)
        XCTAssertEqual(update.token, "replacement")
        XCTAssertThrowsError(try ToolHandlers.webhookSetup(["url": "https://other.invalid"], existing: existing))
    }

    func testEmptyWebhookTokenPreservesStoredCredential() throws {
        let existing = HomeClawConfig.WebhookConfig(
            enabled: true, url: "https://example.invalid", token: "fixture", events: nil, webhookEndpoint: nil)
        let updated = try ToolHandlers.webhookSetup(["token": ""], existing: existing)
        XCTAssertEqual(updated.token, existing.token)
        XCTAssertThrowsError(try ToolHandlers.webhookSetup(
            ["url": "https://example.invalid", "token": ""], existing: nil))
        XCTAssertThrowsError(try ToolHandlers.webhookSetup(
            ["url": "https://other.invalid", "token": ""], existing: existing))
    }

    func testMalformedWebhookUpdatesCannotReplaceSavedCredentials() {
        var saved = HomeClawConfig.WebhookConfig(
            enabled: true, url: "https://example.invalid", token: "fixture", events: nil, webhookEndpoint: nil)
        for invalid in [NSNull(), 42] as [Any] {
            for key in ["url", "token"] {
                var update: [String: Any] = ["token": "replacement"]
                update[key] = invalid
                XCTAssertThrowsError(saved = try ToolHandlers.webhookSetup(update, existing: saved)) { error in
                    XCTAssertTrue(error.localizedDescription.contains("\(key) must be a string"))
                }
                XCTAssertEqual(saved.url, "https://example.invalid")
                XCTAssertEqual(saved.token, "fixture")
            }
        }
    }

    func testUnconfiguredWebhookCannotReportDelivery() async {
        do {
            _ = try await SocketServer.testWebhook(nil)
            XCTFail("Expected an unconfigured webhook to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Webhook URL is not configured")
        }
    }

    func testWriteFailureRetainsMachineReadableCode() async throws {
        let reply = try await control("brightness")
        XCTAssertEqual(reply["success"] as? Bool, false)
        XCTAssertEqual(reply["error_code"] as? String, "write_failed")
        XCTAssertEqual(reply["error"] as? String, "Write failed: fixture failure")
    }
}

private struct UnexpectedCallRegistry: MCPToolRegistry {
    let toolsJSON = Data("[]".utf8)

    func call(name: String, arguments: Data) async -> Data {
        XCTFail("Invalid relay request reached the registry")
        return Data("{}".utf8)
    }
}

// Exercise the real handler and write guard with synthetic characteristic metadata.
private struct FixtureRegistry: MCPToolRegistry, MCPAccessoryControl {
    var useDemoState = false
    nonisolated var toolsJSON: Data { ToolHandlers.allToolsJSON }

    func call(name: String, arguments: Data) async -> Data {
        await ToolHandlers.call(name: name, arguments: arguments, control: self)
    }

    func controlAccessory(
        id: String, characteristic: String, value: String, homeID: String?,
        serviceType: String?, serviceName: String?, serviceID: String?, serviceIndex: Int?,
        dryRun: Bool, verify: Bool
    ) async throws -> [String: Any] {
        let type = try XCTUnwrap(CharacteristicMapper.characteristicType(forName: characteristic))
        try HomeKitManager.validateControlWrite(type: type, property: characteristic, writable: true)
        if useDemoState {
            return try XCTUnwrap(DemoFixtures.control(id: id, characteristic: characteristic, value: value, dryRun: dryRun))
        }
        if characteristic == "brightness" { throw AccessoryWriteFailure.failed("fixture failure") }
        var result: [String: Any] = ["dry_run": dryRun, "verify": verify, "service_index": serviceIndex ?? -1]
        if let homeID { result["home_id"] = homeID }
        return result
    }
}

@MainActor
private final class RecordingControl: MCPAccessoryControl, SocketHomeRouting {
    private(set) var previews = 0
    private(set) var writes = 0

    private(set) var homeScopes: [String?] = []

    func resolveSocketHome(_ selector: String) async throws -> String {
        switch selector {
        case "Annex", "ANNEX-ID": return "ANNEX-ID"
        case "Main": return "MAIN-ID"
        default: throw HomeKitManager.ControlError.homeNotFound(selector)
        }
    }

    func triggerScene(id: String, homeID: String?, fromMenu: Bool) async throws -> [String: Any] {
        homeScopes.append(homeID)
        return [:]
    }

    func deleteScene(name: String, homeName: String?, dryRun: Bool) async throws -> [String: Any] {
        homeScopes.append(homeName)
        return [:]
    }

    func controlAccessory(
        id: String, characteristic: String, value: String, homeID: String?,
        serviceType: String?, serviceName: String?, serviceID: String?, serviceIndex: Int?,
        dryRun: Bool, verify: Bool
    ) async throws -> [String: Any] {
        homeScopes.append(homeID)
        if dryRun {
            previews += 1
        } else {
            writes += 1
        }
        return ["dry_run": dryRun]
    }
}
