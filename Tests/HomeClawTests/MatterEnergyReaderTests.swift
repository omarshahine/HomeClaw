import HomeKit
import Matter
import XCTest
@testable import HomeClaw

@MainActor
final class MatterEnergyReaderTests: XCTestCase {
    typealias Reader = MatterEnergyReader

    /// Build a Matter framework response so tests exercise its typed decoder.
    private func row(_ cluster: Reader.Cluster, _ attribute: Int, _ data: [String: Any], endpoint: Int = 1) -> [String: Any] {
        [
            MTRAttributePathKey: MTRAttributePath(endpointID: NSNumber(value: endpoint),
                                                  clusterID: NSNumber(value: cluster.rawValue),
                                                  attributeID: NSNumber(value: attribute)),
            MTRDataKey: data,
        ]
    }

    private func integer(_ number: Int) -> [String: Any] {
        [MTRTypeKey: MTRSignedIntegerValueType, MTRValueKey: number]
    }

    func testSnapshotSeparatesSwitchFromLoadAndConvertsMatterUnits() async throws {
        let snapshot = try await Reader.collect { cluster, complete in
            let rows: [[String: Any]]
            switch cluster {
            case .onOff:
                rows = [row(cluster, 0, [MTRTypeKey: MTRBooleanValueType, MTRValueKey: true])]
            case .electricalPower:
                rows = [row(cluster, 4, integer(118_500)), row(cluster, 5, integer(11_250)),
                        row(cluster, 8, integer(1_302_500)), row(cluster, 8, integer(0), endpoint: 2),
                        row(cluster, 8, integer(-250), endpoint: 3)]
            case .electricalEnergy:
                rows = [row(cluster, 1, [MTRTypeKey: MTRStructureValueType,
                                         MTRValueKey: [[MTRContextTagKey: 0, MTRDataKey: integer(12_345_678)]]])]
            }
            complete(Reader.decode(cluster, values: rows, error: nil))
        }
        XCTAssertNil(snapshot["warnings"])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(snapshot))
        let time = try XCTUnwrap(snapshot["observed_at"] as? String)
        XCTAssertTrue(time.hasSuffix("Z"))
        XCTAssertNoThrow(try Date(time, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        let endpoints = try XCTUnwrap(snapshot["endpoints"] as? [[String: Any]])
        XCTAssertEqual(endpoints.compactMap { $0["endpoint"] as? UInt16 }, [1, 2, 3])
        let first = try XCTUnwrap(endpoints.first)
        XCTAssertEqual(first["on"] as? Bool, true)
        XCTAssertEqual(first["voltage_v"] as? Double, 118.5)
        XCTAssertEqual(first["active_current_a"] as? Double, 11.25)
        XCTAssertEqual(first["cumulative_energy_kwh"] as? Double, 12.345678)
        XCTAssertEqual(endpoints.compactMap { $0["active_power_w"] as? Double }, [1302.5, 0, -0.25])
    }

    func testNullPowerIsNeverZero() async {
        do {
            _ = try await Reader.collect { cluster, complete in
                let rows = cluster == .electricalPower
                    ? [row(cluster, 4, integer(120_000)), row(cluster, 8, [MTRTypeKey: MTRNullValueType])] : []
                complete(Reader.decode(cluster, values: rows, error: nil))
            }
            XCTFail("Missing watts must fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("active_power_w"))
        }
    }

    func testSwitchAndMeterCanUseDifferentEndpoints() async throws {
        let snapshot = try await Reader.collect { cluster, complete in
            let rows: [[String: Any]]
            switch cluster {
            case .onOff:
                rows = [row(cluster, 0, [MTRTypeKey: MTRBooleanValueType, MTRValueKey: true])]
            case .electricalPower:
                rows = [row(cluster, 8, integer(0), endpoint: 2)]
            case .electricalEnergy:
                rows = []
            }
            complete(Reader.decode(cluster, values: rows, error: nil))
        }
        let data = try XCTUnwrap(SafeJSON.data(withJSONObject: snapshot))
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let endpoints = try XCTUnwrap(response["endpoints"] as? [[String: Any]])
        XCTAssertEqual(endpoints.compactMap { $0["endpoint"] as? Int }, [1, 2])
        XCTAssertEqual(endpoints.first?["on"] as? Bool, true)
        XCTAssertNil(endpoints.first?["active_power_w"])
        XCTAssertEqual(endpoints.last?["active_power_w"] as? Int, 0)
        XCTAssertNil(endpoints.last?["on"])
    }

    func testOptionalFailureAndTimeoutKeepRealZero() async throws {
        let snapshot = try await Reader.collect(timeout: .milliseconds(50)) { cluster, complete in
            switch cluster {
            case .onOff: break
            case .electricalEnergy:
                complete(Reader.decode(cluster, values: [], error: Reader.ReadError(message: "Unsupported")))
            case .electricalPower:
                complete(Reader.decode(cluster, values: [row(cluster, 8, integer(0))], error: nil))
            }
        }
        let warnings = try XCTUnwrap(snapshot["warnings"] as? [String])
        XCTAssertTrue(warnings.contains("onOff: timed out"))
        XCTAssertTrue(warnings.contains("electricalEnergy: Unsupported"))
        let endpoints = try XCTUnwrap(snapshot["endpoints"] as? [[String: Any]])
        XCTAssertEqual(endpoints.first?["active_power_w"] as? Double, 0)
        XCTAssertNil(endpoints.first?["on"])
    }

    func testPowerTimeoutFails() async {
        do {
            _ = try await Reader.collect(timeout: .milliseconds(20)) { _, _ in }
            XCTFail("No live power response")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("electricalPower: timed out"))
        }
    }

    func testOnlyStandaloneNodesStartARead() async throws {
        func plug(_ node: UInt64?) -> Reader.Target { Reader.Target(id: UUID(), node: node) }
        let standalone = plug(1)
        let sharedA = plug(2)
        let sharedB = plug(2)
        var bridged = plug(3)
        bridged.isBridged = true
        var bridge = plug(4)
        bridge.category = HMAccessoryCategoryTypeBridge
        var bridgeWithChildren = plug(5)
        bridgeWithChildren.bridgedIDs = [bridged.id]
        let notMatter = plug(nil)
        let zeroNode = plug(0)
        let home = [standalone, sharedA, sharedB, bridged, bridge, bridgeWithChildren, notMatter, zeroNode]

        var started: [UInt64] = []
        let snapshot = try await Reader.read(standalone.id, among: { home }) { started.append($0); return ["node": $0] }
        XCTAssertEqual(started, [1])
        XCTAssertEqual(snapshot["node"] as? UInt64, 1)

        let standaloneOnly = "Energy readings require a standalone Matter node."
        let matterOnly = "Energy readings require a Matter accessory."
        for (label, target, message) in [
            ("shared node, first", sharedA, standaloneOnly), ("shared node, second", sharedB, standaloneOnly),
            ("bridged accessory", bridged, standaloneOnly), ("bridge category", bridge, standaloneOnly),
            ("bridge with children", bridgeWithChildren, standaloneOnly),
            ("not Matter", notMatter, matterOnly), ("zero node", zeroNode, matterOnly),
        ] {
            started = []
            do {
                _ = try await Reader.read(target.id, among: { home }) { started.append($0); return [:] }
                XCTFail("\(label) must be rejected")
            } catch {
                XCTAssertEqual(error.localizedDescription, message, label)
            }
            XCTAssertEqual(started, [], "\(label) must not start a read")
        }
    }

    func testNodeThatStopsBeingStandaloneDuringTheReadReturnsNothing() async throws {
        let plug = Reader.Target(id: UUID(), node: 1)
        let other = Reader.Target(id: UUID(), node: 2)
        var bridged = plug
        bridged.isBridged = true
        var bridge = plug
        bridge.bridgedIDs = [other.id]
        for (label, after) in [
            ("second accessory on the node", [plug, Reader.Target(id: UUID(), node: 1)]),
            ("now bridged", [bridged]), ("now a bridge", [bridge]),
            ("other node", [Reader.Target(id: plug.id, node: 3)]), ("removed", [other]), ("home removed", []),
        ] {
            var accessories = [plug, other]
            var reads = 0
            do {
                _ = try await Reader.read(plug.id, among: { accessories }) { _ in
                    reads += 1
                    accessories = after
                    return [:]
                }
                XCTFail("\(label) must return no reading")
            } catch {
                XCTAssertTrue(error is Reader.ReadError, label)
            }
            XCTAssertEqual(reads, 1, label)
        }

        // An unrelated change does not lose the reading.
        var accessories = [plug]
        let snapshot = try await Reader.read(plug.id, among: { accessories }) { _ in
            accessories.append(other)
            return ["ok": true]
        }
        XCTAssertEqual(snapshot["ok"] as? Bool, true)
    }

    func testEnergyHomeSelectorMustMatchOneHomeInBothTransports() async throws {
        for http in [false, true] {
            func call(_ args: String, _ meter: FakeMeter) async throws -> [String: Any] {
                let data = await ToolHandlers.call(
                    name: "homekit_accessories", arguments: Data(args.utf8), energy: meter, isHTTP: http)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            let meter = FakeMeter()
            let ambiguous = try await call(
                #"{"action":"get_energy","accessory_id":"Desk Plug","home_id":"Cabin"}"#, meter)
            XCTAssertEqual(ambiguous["error"] as? String, "Invalid argument: Home 'Cabin' matches multiple homes. Use a home UUID.")
            XCTAssertEqual(meter.homes, [], "An ambiguous home must not start a read")

            let unique = try await call(#"{"action":"get_energy","accessory_id":"Desk Plug","home_id":"Main"}"#, meter)
            XCTAssertNil(unique["error"])
            _ = try await call(#"{"action":"get_energy","accessory_id":"Desk Plug"}"#, meter)
            XCTAssertEqual(meter.homes, ["MAIN-ID", nil])
        }
    }

    func testEveryTransportRefusesTheSameEnergyInput() async throws {
        // Socket arguments (nil if the input has another meaning there) and MCP arguments.
        let refused: [(String, String?, String)] = [
            ("no accessory", #"{}"#, #"{}"#),
            ("empty accessory", #"{"id":""}"#, #"{"accessory_id":""}"#),
            ("blank accessory", #"{"id":" "}"#, #"{"accessory_id":" "}"#),
            ("accessory type", #"{"id":1}"#, #"{"accessory_id":1}"#),
            ("blank home", #"{"id":"Plug","home_id":" "}"#, #"{"accessory_id":"Plug","home_id":" "}"#),
            ("home type", #"{"id":"Plug","home_id":1}"#, #"{"accessory_id":"Plug","home_id":1}"#),
            ("ambiguous home", #"{"id":"Plug","home_id":"Cabin"}"#, #"{"accessory_id":"Plug","home_id":"Cabin"}"#),
            // The socket resolves "home" as an alias. MCP has only home_id.
            ("home key", nil, #"{"accessory_id":"Plug","home":"Main"}"#),
            ("both home keys", nil, #"{"accessory_id":"Plug","home":"Main","home_id":"Main"}"#),
            ("no live read", #"{"id":"Plug","no_refresh":true}"#, #"{"accessory_id":"Plug","no_refresh":true}"#),
            ("no_refresh type", #"{"id":"Plug","no_refresh":"x"}"#, #"{"accessory_id":"Plug","no_refresh":"x"}"#),
            ("socket refresh off", #"{"id":"Plug","refresh":"false"}"#, #"{"accessory_id":"Plug","no_refresh":true}"#),
            ("dry_run type", #"{"id":"Plug","dry_run":"x"}"#, #"{"accessory_id":"Plug","dry_run":"x"}"#),
        ]
        for (label, socket, mcp) in refused {
            for (transport, answer, homes) in try await energyAnswers(socket: socket, mcp: mcp) {
                XCTAssertNotNil(answer["error"], "\(transport): \(label)")
                XCTAssertEqual(homes, [], "\(transport): \(label) must not start a read")
            }
        }
        let accepted: [(String, String, String, String?)] = [
            ("default home", #"{"id":"Plug"}"#, #"{"accessory_id":"Plug"}"#, nil),
            ("named home", #"{"id":"Plug","home":"Main"}"#, #"{"accessory_id":"Plug","home_id":"Main"}"#, "MAIN-ID"),
            ("live read", #"{"id":"Plug","no_refresh":false,"dry_run":true}"#,
             #"{"accessory_id":"Plug","no_refresh":false,"dry_run":true}"#, nil),
        ]
        for (label, socket, mcp, home) in accepted {
            for (transport, answer, homes) in try await energyAnswers(socket: socket, mcp: mcp) {
                XCTAssertNil(answer["error"], "\(transport): \(label)")
                XCTAssertEqual(homes, [home], "\(transport): \(label)")
            }
        }
        for (transport, answer, _) in try await energyAnswers(
            socket: #"{"id":"Broken"}"#, mcp: #"{"accessory_id":"Broken"}"#) {
            XCTAssertEqual(answer["error"] as? String, "No power", transport)
        }
    }

    /// Send one request over each transport, each with its own meter.
    private func energyAnswers(socket: String?, mcp: String) async throws -> [(String, [String: Any], [String?])] {
        func object(_ data: Data) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        func overSocket(_ command: String, _ args: [String: Any], _ meter: FakeMeter) async throws -> [String: Any] {
            let request = try JSONSerialization.data(withJSONObject: ["command": command, "args": args])
            return try object(Data(await SocketServer.shared.processRequest(
                request, registry: EnergyRegistry(meter: meter), homeRouting: meter, energy: meter).utf8))
        }
        var arguments = try object(Data(mcp.utf8))
        arguments["action"] = "get_energy"
        var answers: [(String, [String: Any], [String?])] = []
        if let socket {
            let meter = FakeMeter()
            answers.append(("socket", try await overSocket("get_energy", object(Data(socket.utf8)), meter), meter.homes))
        }
        let stdio = FakeMeter(), http = FakeMeter()
        let relayed = try await overSocket("mcp_call", ["name": "homekit_accessories", "arguments": arguments], stdio)
        answers.append(("stdio", relayed, stdio.homes))
        let data = await ToolHandlers.call(
            name: "homekit_accessories", arguments: try JSONSerialization.data(withJSONObject: arguments),
            energy: http, isHTTP: true)
        answers.append(("http", try object(data), http.homes))
        return answers
    }

    func testEnergyRequiresLiveTargetInBothTransports() async throws {
        for http in [false, true] {
            for (args, message) in [
                (#"{"action":"get_energy"}"#, "accessory_id is required"),
                (#"{"action":"get_energy","accessory_id":"Plug","no_refresh":true}"#, "requires a live read"),
            ] {
                let data = await ToolHandlers.call(name: "homekit_accessories", arguments: Data(args.utf8), isHTTP: http)
                let result = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertTrue(try XCTUnwrap(result["error"] as? String).contains(message))
            }
        }
    }
}

@MainActor
private final class FakeMeter: MCPEnergyReading, SocketHomeRouting {
    private(set) var homes: [String?] = []

    func resolveSocketHome(_ selector: String) async throws -> String {
        try HomeKitManager.requireUniqueSocketHome(
            selector, matchingIDs: selector == "Cabin" ? ["CABIN-1", "CABIN-2"] : ["MAIN-ID"])
    }

    func getEnergy(id: String, homeID: String?) async throws -> [String: Any] {
        homes.append(homeID)
        if id == "Broken" { throw MatterEnergyReader.ReadError(message: "No power") }
        return ["id": id]
    }

    func triggerScene(id: String, homeID: String?, fromMenu: Bool) async throws -> [String: Any] { [:] }
    func deleteScene(name: String, homeName: String?, dryRun: Bool) async throws -> [String: Any] { [:] }
}

private struct EnergyRegistry: MCPToolRegistry {
    let meter: FakeMeter
    var toolsJSON: Data { ToolHandlers.allToolsJSON }
    func call(name: String, arguments: Data) async -> Data {
        await ToolHandlers.call(name: name, arguments: arguments, energy: meter)
    }
}
