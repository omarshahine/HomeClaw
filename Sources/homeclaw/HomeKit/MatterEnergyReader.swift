import HomeKit
import Matter

/// Live reads for a single, unbridged Matter accessory on the Apple Home fabric.
/// A plug's meter may be on a different endpoint from its on/off switch.
enum MatterEnergyReader {
    enum Cluster: UInt32, CaseIterable, Sendable {
        case onOff = 0x06
        case electricalPower = 0x90
        case electricalEnergy = 0x91

        var attribute: NSNumber? {
            switch self {
            case .onOff: 0
            case .electricalPower: nil // Voltage, active current and active power in one read.
            case .electricalEnergy: 1 // CumulativeEnergyImported
            }
        }
    }

    struct ReadError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    fileprivate struct Sample: Sendable {
        let endpoint: UInt16
        let key: String
        let value: NSNumber
    }

    struct Report: Sendable {
        fileprivate var samples: [Sample] = []
        var warnings: [String] = []
    }

    /// The HomeKit facts that decide whether a node may be read.
    struct Target: Sendable {
        let id: UUID
        let node: UInt64?
        var isBridged = false
        var category = HMAccessoryCategoryTypeOutlet
        var bridgedIDs: [UUID]?
    }

    @MainActor
    static func read(
        home: HMHome, accessory: HMAccessory, currentHome: @MainActor () -> HMHome?
    ) async throws -> [String: Any] {
        try await read(accessory.uniqueIdentifier, among: { currentHome()?.accessories.map(Target.init) ?? [] }) { node in
            let controller = MTRDeviceController.sharedController(
                withID: home.matterControllerID as NSString, xpcConnect: home.matterControllerXPCConnectBlock)
            let device = MTRBaseDevice(nodeID: NSNumber(value: node), controller: controller)
            defer { withExtendedLifetime(device) {} }
            return try await collect { cluster, complete in
                device.readAttributes(withEndpointID: nil, clusterID: NSNumber(value: cluster.rawValue),
                                      attributeID: cluster.attribute, params: nil, queue: .main) { values, error in
                    complete(decode(cluster, values: values ?? [], error: error))
                }
            }
        }
    }

    /// Check the node against the current accessories before and after the read.
    /// HomeKit can add an accessory to the node while the read is in progress.
    @MainActor
    static func read(
        _ id: UUID, among accessories: @MainActor () -> [Target],
        start: @MainActor (UInt64) async throws -> [String: Any]
    ) async throws -> [String: Any] {
        let node = try standaloneNode(of: id, among: accessories())
        let snapshot = try await start(node)
        guard try standaloneNode(of: id, among: accessories()) == node else {
            throw ReadError(message: "The accessory changed during the energy reading. Try again.")
        }
        return snapshot
    }

    /// Only query standalone nodes. A wildcard endpoint read on a bridge could
    /// include a different, filter-hidden accessory's consumption.
    private static func standaloneNode(of id: UUID, among accessories: [Target]) throws -> UInt64 {
        guard let target = accessories.first(where: { $0.id == id }), let node = target.node, node != 0 else {
            throw ReadError(message: "Energy readings require a Matter accessory.")
        }
        guard !target.isBridged, target.category != HMAccessoryCategoryTypeBridge,
              target.bridgedIDs?.isEmpty != false,
              !accessories.contains(where: { $0.id != target.id && $0.node == node })
        else { throw ReadError(message: "Energy readings require a standalone Matter node.") }
        return node
    }

    /// Keep only the metering attributes. Matter decodes scalar values in mW,
    /// mV and mA, and the imported energy structure carries mWh.
    static func decode(_ cluster: Cluster, values: [[String: Any]], error: Error?) -> Report {
        if let error { return Report(warnings: ["\(cluster): \(error.localizedDescription)"]) }
        var report = Report()
        for row in values {
            guard let path = row[MTRAttributePathKey] as? MTRAttributePath,
                  path.cluster.uint32Value == cluster.rawValue else { continue }
            let key: String
            switch (cluster, path.attribute.uint32Value) {
            case (.onOff, 0): key = "on"
            case (.electricalPower, 4): key = "voltage_v"
            case (.electricalPower, 5): key = "active_current_a"
            case (.electricalPower, 8): key = "active_power_w"
            case (.electricalEnergy, 1): key = "cumulative_energy_kwh"
            default: continue
            }
            do {
                let attribute = try MTRAttributeReport(responseValue: row)
                if let error = attribute.error { throw error }
                let value: NSNumber?
                switch cluster {
                case .onOff:
                    value = (attribute.value as? NSNumber).map { NSNumber(value: $0.boolValue) }
                case .electricalPower:
                    value = (attribute.value as? NSNumber).map { NSNumber(value: $0.doubleValue / 1_000) }
                case .electricalEnergy:
                    let energy = attribute.value as? MTRElectricalEnergyMeasurementClusterEnergyMeasurementStruct
                    value = energy.map { NSNumber(value: $0.energy.doubleValue / 1_000_000) }
                }
                guard let value, value.doubleValue.isFinite else {
                    throw ReadError(message: "No measured value")
                }
                report.samples.append(Sample(endpoint: path.endpoint.uint16Value, key: key, value: value))
            } catch {
                report.warnings.append("Endpoint \(path.endpoint) \(key): \(error.localizedDescription)")
            }
        }
        return report
    }

    /// Bound the entire snapshot, including optional reads. Finishing the stream
    /// makes callbacks arriving after timeout or cancellation harmless.
    @MainActor
    static func collect(
        timeout: Duration = .seconds(6),
        start: (Cluster, @escaping @Sendable (Report) -> Void) -> Void
    ) async throws -> [String: Any] {
        try Task.checkCancellation()
        let (stream, continuation) = AsyncStream<(Cluster, Report, Date)>.makeStream()
        let timer = Task {
            try await Task.sleep(for: timeout)
            continuation.finish()
        }
        defer {
            timer.cancel()
            continuation.finish()
        }
        for cluster in Cluster.allCases {
            start(cluster) { report in continuation.yield((cluster, report, Date())) }
        }
        var pending = Set(Cluster.allCases)
        var endpoints: [UInt16: [String: Any]] = [:]
        var warnings: [String] = []
        var observedAt: Date?
        for await (cluster, report, date) in stream {
            guard pending.remove(cluster) != nil else { continue }
            warnings += report.warnings
            for sample in report.samples {
                if sample.key == "active_power_w" { observedAt = date }
                endpoints[sample.endpoint, default: ["endpoint": sample.endpoint]][sample.key] = sample.value
            }
            if pending.isEmpty { break }
        }
        try Task.checkCancellation()
        for cluster in pending { warnings.append("\(cluster): timed out") }
        guard let observedAt else {
            let reason = warnings.isEmpty ? "No active power reported by this accessory." : warnings.joined(separator: "; ")
            throw ReadError(message: "Matter active power unavailable. \(reason)")
        }
        var result: [String: Any] = [
            "observed_at": observedAt.ISO8601Format(.init(includingFractionalSeconds: true)),
            "endpoints": endpoints.keys.sorted().compactMap { endpoints[$0] },
        ]
        if !warnings.isEmpty { result["warnings"] = warnings.sorted() }
        return result
    }
}

extension MatterEnergyReader.Target {
    @MainActor
    init(_ accessory: HMAccessory) {
        self.init(id: accessory.uniqueIdentifier, node: accessory.matterNodeID, isBridged: accessory.isBridged,
                  category: accessory.category.categoryType,
                  bridgedIDs: accessory.uniqueIdentifiersForBridgedAccessories)
    }
}
