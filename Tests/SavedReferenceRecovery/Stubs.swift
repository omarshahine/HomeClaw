import Foundation

// In-memory API-shaped doubles only. This executable does not import HomeKit.
let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("homeclaw-recovery-\(UUID().uuidString)")
let HMCharacteristicPropertyReadable = "fixture.readable"
let HMServiceTypeAccessoryInformation = "fixture.information"

/// `value` is what HomeKit holds. `deviceValue` is what the accessory answers, or nil if it does not.
final class HMCharacteristic: @unchecked Sendable {
    let uniqueIdentifier = UUID()
    let characteristicType: String
    let properties = [HMCharacteristicPropertyReadable]
    var value: Any?
    var deviceValue: Any?
    var isNotificationEnabled = false
    var reads = 0
    /// Tells HomeClaw about a value, as the delegate of the accessory.
    var notify: () -> Void = {}
    /// Runs when a read starts.
    var onRead: () -> Void = {}

    init(_ type: String, _ deviceValue: Any?) { characteristicType = type; self.deviceValue = deviceValue }

    /// HomeKit also reports a value that was read to the delegate, before it completes the read.
    func readValue(_ completion: @escaping @Sendable (Error?) -> Void) {
        reads += 1
        onRead()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.005) { [self] in
            guard deviceValue != nil else { return completion(CocoaError(.fileReadUnknown)) }
            value = deviceValue
            notify()
            completion(nil)
        }
    }
    func enableNotification(_ enable: Bool) async throws { isNotificationEnabled = enable }
}
final class HMService: @unchecked Sendable {
    let uniqueIdentifier = UUID()
    let name = "Service"
    let serviceType: String
    let characteristics: [HMCharacteristic]
    init(_ type: String, _ characteristics: [HMCharacteristic]) { serviceType = type; self.characteristics = characteristics }
}
struct HMRoom { let name: String }
final class HMAccessory: @unchecked Sendable {
    let uniqueIdentifier = UUID()
    let name: String
    let room: HMRoom? = HMRoom(name: "Room 1")
    let manufacturer: String? = "Maker"
    let model: String? = "Model 1"
    let matterNodeID: UInt64? = nil
    let services: [HMService]
    var isReachable = true
    var id: String { uniqueIdentifier.uuidString }

    /// `second` is the serial number of a second information service.
    init(_ name: String, serial: String?, second: String? = nil, _ values: [(String, Any?)]) {
        self.name = name
        services = [serial, second].enumerated().filter { $0.offset == 0 || $0.element != nil }
            .map { HMService(HMServiceTypeAccessoryInformation, [HMCharacteristic("serial_number", $0.element)]) }
            + values.map { HMService("fixture.sensor", [HMCharacteristic($0.0, $0.1)]) }
    }
    func value(_ name: String) -> HMCharacteristic { services.flatMap(\.characteristics).first { $0.characteristicType == name }! }
}
struct HMActionSet { let uniqueIdentifier = UUID(); let name: String }
final class HMHome {
    let uniqueIdentifier = UUID()
    let name = "Home A"
    var accessories: [HMAccessory]
    init(_ accessories: [HMAccessory]) { self.accessories = accessories }
}
extension HomeKitManager {
    func allActionSets(in home: HMHome) -> [(actionSet: HMActionSet, hidden: Bool)] { [] }
}
enum AccessoryModel {
    static func serialNumberCharacteristics(of accessory: HMAccessory) -> [HMCharacteristic] {
        accessory.services.flatMap(\.characteristics).filter { $0.characteristicType == "serial_number" }
    }
    static func serialNumber(of accessory: HMAccessory) -> String? {
        serialNumberCharacteristics(of: accessory).lazy.compactMap { $0.value as? String }.first { !$0.isEmpty }
    }
    static func isInterestingState(_ name: String) -> Bool { name != "serial_number" }
    static func matterNodeIDString(_ id: UInt64?) -> String? { nil }
}
enum CharacteristicMapper {
    static func isWebhookRelevant(_ name: String) -> Bool { false }
    static func name(for type: String) -> String { type }
    static func serviceCategory(for type: String) -> String { type }
    static func formatValue(_ value: Any?, for type: String) -> String { value.map { "\($0)" } ?? "--" }
}
enum AppConfig { static let bundleID = "fixture"; static let realHomeDirectory = fixtureDirectory.path }
enum UIRegressionEnvironment { static let enabled = true; static let configDirectory: URL? = fixtureDirectory }
@MainActor final class GitHubStarPrompt {
    enum Use { case webhookDelivery(httpStatus: Int, isTest: Bool) }
    static let shared = GitHubStarPrompt()
    func record(_ use: Use) {}
}

/// Receives the webhooks, so nothing leaves this process.
final class WebhookReceiver: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var count = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        DispatchQueue.main.async { Self.count += 1 }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
extension Notification.Name { static let webhookCircuitStateDidChange = Notification.Name("fixture") }
