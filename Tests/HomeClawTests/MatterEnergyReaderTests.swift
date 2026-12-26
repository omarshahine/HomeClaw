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
private final class FakeMeter: MCPEnergyReading {
    private(set) var homes: [String?] = []

    func resolveSocketHome(_ selector: String) async throws -> String {
        try HomeKitManager.requireUniqueSocketHome(
            selector, matchingIDs: selector == "Cabin" ? ["CABIN-1", "CABIN-2"] : ["MAIN-ID"])
    }

    func getEnergy(id: String, homeID: String?) async throws -> [String: Any] {
        homes.append(homeID)
        return ["id": id]
    }
}
