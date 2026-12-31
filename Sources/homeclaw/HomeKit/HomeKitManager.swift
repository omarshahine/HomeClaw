import HomeKit
import os

// MARK: - Time Condition

/// A before/after time predicate gating an automation trigger.
///
/// The moment itself is a `TimeSpec` — either a wall-clock `HH:MM` or a sun event
/// (`sunrise`/`sunset`, optionally offset by ±N minutes) — so `--time-after` /
/// `--time-before` accept exactly the same vocabulary as the `--time` trigger event.
///
/// Composes via:
/// - `HMEventTrigger.predicateForEvaluatingTrigger(occurringBefore/After:)` with an
///   `HMSignificantTimeEvent` for sun events
/// - the `DateComponents` overloads of the same factories for clock times
struct TimeCondition {
    enum Relation { case after, before }
    enum Event { case sunrise, sunset }

    let relation: Relation
    let spec: TimeSpec

    /// Reject offsets larger than 24h — almost certainly a typo (the user probably meant a
    /// `--days` filter). Smaller-than-24h but suspicious offsets (>720m / 12h) are allowed
    /// to keep the parser permissive; the CLI flag layer surfaces them in `--help`.
    static let maxOffsetMinutes = 1440

    /// Canonical echo form (`06:30`, `sunset`, `sunrise+15`) — what the create
    /// response reports back and what `AccessoryModel` renders on read-back.
    var canonicalString: String { spec.canonicalString }

    func predicate() -> NSPredicate? {
        switch spec {
        case .significantTime(let event, let offsetMinutes):
            var offset: DateComponents? = nil
            if offsetMinutes != 0 {
                var dc = DateComponents()
                dc.minute = offsetMinutes
                offset = dc
            }
            // The non-deprecated predicate APIs take an HMSignificantTimeEvent (which carries
            // the offset) rather than a significant-event string + separate offset. Both are
            // available on macCatalyst 14.0+.
            let sigEvent = event == .sunrise ? HMSignificantEvent.sunrise : HMSignificantEvent.sunset
            let significantEvent = HMSignificantTimeEvent(significantEvent: sigEvent, offset: offset)
            switch relation {
            case .after:
                return HMEventTrigger.predicateForEvaluatingTriggerOccurring(afterSignificantEvent: significantEvent)
            case .before:
                return HMEventTrigger.predicateForEvaluatingTriggerOccurring(beforeSignificantEvent: significantEvent)
            }
        case .calendar(let hour, let minute):
            // Clock-time conditions use the `...DateWithComponents:` sibling factories.
            // This is the same predicate shape the Home app writes for its "Time is
            // between X and Y" conditions, which `AccessoryModel.extractConditions`
            // already decodes on read-back.
            var dc = DateComponents()
            dc.hour = hour
            dc.minute = minute
            switch relation {
            case .after:
                return HMEventTrigger.predicateForEvaluatingTrigger(occurringAfter: dc)
            case .before:
                return HMEventTrigger.predicateForEvaluatingTrigger(occurringBefore: dc)
            }
        }
    }

    /// Only one explicit clock pair can wrap across midnight. Multiple or
    /// solar bounds retain their existing independent AND semantics.
    private static func overnightPair(_ conditions: [TimeCondition]) -> (TimeCondition, TimeCondition)? {
        guard conditions.count == 2,
              let after = conditions.first(where: { $0.relation == .after }),
              let before = conditions.first(where: { $0.relation == .before }),
              case .calendar(let afterHour, let afterMinute) = after.spec,
              case .calendar(let beforeHour, let beforeMinute) = before.spec,
              afterHour * 60 + afterMinute > beforeHour * 60 + beforeMinute else { return nil }
        return (after, before)
    }

    static func predicates(_ conditions: [TimeCondition]) -> [NSPredicate] {
        guard let (after, before) = overnightPair(conditions),
              let lower = after.predicate(), let upper = before.predicate()
        else { return conditions.compactMap { $0.predicate() } }
        return [NSCompoundPredicate(orPredicateWithSubpredicates: [lower, upper])]
    }

    static func overnightSummary(_ conditions: [TimeCondition]) -> [String: Any]? {
        guard let (after, before) = overnightPair(conditions) else { return nil }
        return ["type": "time_window", "time_after": after.canonicalString, "time_before": before.canonicalString,
                "operator": "or", "crosses_midnight": true,
                "summary": "overnight \(after.canonicalString)–\(before.canonicalString)"]
    }

    /// Parse a time-condition spec. Returns nil for malformed input; the caller
    /// maps that to its own validation-error shape.
    /// Accepts everything `TimeSpec.parse` accepts: `06:30`, `sunrise`, `sunset`,
    /// `sunrise+15`, `sunset-30`. Rejects bare offsets, `noon`/`midnight`,
    /// non-zero-padded clock times (`6:30`), and missing offset magnitudes (`sunset+`).
    static func parse(_ raw: String, relation: Relation) -> TimeCondition? {
        guard let spec = try? TimeSpec.parse(raw) else { return nil }
        return TimeCondition(relation: relation, spec: spec)
    }
}

// MARK: - Time Spec (trigger event)

/// The TIME-OF-DAY trigger event a `create-time` automation fires on.
///
/// Distinct from `TimeCondition` (which is a *predicate* gating any trigger):
/// a `TimeSpec` becomes the trigger's `HMEvent` itself — either an
/// `HMCalendarEvent` (HH:MM clock fire) or an `HMSignificantTimeEvent`
/// (sunrise/sunset, optionally offset by ±N minutes).
///
/// Accepted string forms (case-insensitive, whitespace-trimmed):
/// - `HH:MM`         — clock time (00:00 ... 23:59), zero-padded
/// - `sunrise`       — at sunrise
/// - `sunset`        — at sunset
/// - `sunrise+N`     — N minutes after sunrise
/// - `sunset-N`      — N minutes before sunset
/// - `sunrise-N`, `sunset+N` — same idea, signed offset
///
/// Offsets larger than ±1440 minutes (24h) are rejected (mirrors `TimeCondition`).
enum TimeSpec: Equatable {
    case calendar(hour: Int, minute: Int)
    case significantTime(event: TimeCondition.Event, offsetMinutes: Int)

    /// Largest offset accepted for sun-event variants. Larger values are
    /// almost certainly typos (the user probably meant `--days`).
    static let maxOffsetMinutes = TimeCondition.maxOffsetMinutes

    /// Parsing errors. The caller maps these to its preferred error type
    /// (CLI: `ValidationError`; socket/manager: `ControlError.invalidArgument`).
    enum ParseError: Error, Equatable {
        case empty
        case unknownFormat(String)
        case badHour(String)
        case badMinute(String)
        case badOffsetSign(String)
        case missingOffset(String)
        case badOffset(String)
        case offsetOutOfRange(Int)

        var message: String {
            switch self {
            case .empty:
                return "time value is empty. Use 'HH:MM', 'sunrise', 'sunset', or '<sun-event>±<minutes>'."
            case .unknownFormat(let raw):
                return "Invalid time '\(raw)'. Use 'HH:MM' (e.g. '06:30'), 'sunrise', 'sunset', or '<sun-event>±<minutes>' (e.g. 'sunset-30')."
            case .badHour(let raw):
                return "Invalid time '\(raw)'. Hour must be 0-23."
            case .badMinute(let raw):
                return "Invalid time '\(raw)'. Minute must be 0-59 and exactly two digits."
            case .badOffsetSign(let raw):
                return "Invalid time '\(raw)'. Offset must start with '+' or '-' (e.g. 'sunset-30')."
            case .missingOffset(let raw):
                return "Invalid time '\(raw)'. Missing offset minutes after the sign."
            case .badOffset(let raw):
                return "Invalid time '\(raw)'. Offset must be a non-negative integer number of minutes."
            case .offsetOutOfRange(let n):
                return "Invalid time offset \(n) minutes. Offsets larger than \(maxOffsetMinutes) minutes (24h) are rejected — that's almost certainly a typo; use --days for weekday gating."
            }
        }
    }

    /// Strict parser for time-spec strings. Manager-side source of truth for
    /// `create-time` automations. Accepts: `HH:MM` (24-hour, range 00:00-23:59,
    /// both components two digits exactly), `sunrise`/`sunset`, `sunrise+N`,
    /// `sunrise-N`, `sunset+N`, `sunset-N` where |N| <= 1440 (24h).
    ///
    /// The CLI-side mirror is `CreateAutomation.validateTimeOfDaySpec(...)` in
    /// `Sources/homeclaw-cli/Commands/AutomationsCommand.swift`. Both parsers
    /// implement identical rules so the CLI fails fast with friendly error
    /// messages, the SocketServer re-validates via this function (defense-in-
    /// depth), and the manager has the canonical truth at HomeKit-mutation time.
    /// If you change rules here, update `validateTimeOfDaySpec` to match. The
    /// CLI parser's unit tests in `Tests/homeclaw-cliTests/CreateTimeTests.swift`
    /// cover the shared rule set; a direct unit test for this function would
    /// require a new SPM test target that depends on the Catalyst module.
    ///
    /// Strict format checks: HH:MM must be exactly two digits each (`12:3` and
    /// `12:345` are rejected, matching the user expectation that a time-of-day
    /// automation can't silently re-interpret `12:5` as `12:50`).
    static func parse(_ raw: String) throws -> TimeSpec {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw ParseError.empty }
        let lower = trimmed.lowercased()

        // HH:MM
        if lower.contains(":") {
            let parts = lower.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw ParseError.unknownFormat(raw) }
            let hourStr = String(parts[0])
            let minStr = String(parts[1])
            // Reject ambiguous widths — `12:3` and `12:345` are both errors.
            guard hourStr.count == 2, minStr.count == 2 else {
                if hourStr.count != 2 { throw ParseError.badHour(raw) }
                throw ParseError.badMinute(raw)
            }
            guard let hour = Int(hourStr), (0...23).contains(hour) else { throw ParseError.badHour(raw) }
            guard let minute = Int(minStr), (0...59).contains(minute) else { throw ParseError.badMinute(raw) }
            return .calendar(hour: hour, minute: minute)
        }

        // sunrise / sunset (with optional ±N offset)
        let event: TimeCondition.Event
        var rest: String
        if lower.hasPrefix("sunrise") {
            event = .sunrise
            rest = String(lower.dropFirst("sunrise".count))
        } else if lower.hasPrefix("sunset") {
            event = .sunset
            rest = String(lower.dropFirst("sunset".count))
        } else {
            throw ParseError.unknownFormat(raw)
        }

        // Tolerate whitespace anywhere in the offset (`sunset -30`, `sunset- 30`,
        // `sunset - 30`). The pre-#81 condition parser trimmed the leading side, and
        // the MCP layer forwards raw strings without format validation, so callers
        // (including LLMs writing `"sunset -30"`) could and did rely on it. Stripping
        // all whitespace here is a superset of both pre-#81 parsers, so unifying the
        // grammar can't reject anything either surface used to accept.
        rest = rest.filter { !$0.isWhitespace }
        if rest.isEmpty { return .significantTime(event: event, offsetMinutes: 0) }

        guard let sign = rest.first, sign == "+" || sign == "-" else { throw ParseError.badOffsetSign(raw) }
        let numStr = String(rest.dropFirst())
        guard !numStr.isEmpty else { throw ParseError.missingOffset(raw) }
        guard let magnitude = Int(numStr), magnitude >= 0 else { throw ParseError.badOffset(raw) }
        if magnitude > maxOffsetMinutes { throw ParseError.offsetOutOfRange(magnitude) }
        let signed = sign == "+" ? magnitude : -magnitude
        return .significantTime(event: event, offsetMinutes: signed)
    }

    /// Construct the HMEvent the trigger fires on.
    func makeEvent() -> HMEvent {
        switch self {
        case .calendar(let hour, let minute):
            var dc = DateComponents()
            dc.hour = hour
            dc.minute = minute
            return HMCalendarEvent(fire: dc)
        case .significantTime(let event, let offsetMinutes):
            let sigEvent = event == .sunrise ? HMSignificantEvent.sunrise : HMSignificantEvent.sunset
            var offset: DateComponents? = nil
            if offsetMinutes != 0 {
                var dc = DateComponents()
                dc.minute = offsetMinutes
                offset = dc
            }
            return HMSignificantTimeEvent(significantEvent: sigEvent, offset: offset)
        }
    }

    /// Canonical echo form (matches what `AccessoryModel.automationSummary`
    /// renders on read-back). Used in the create-time result dict so the
    /// CLI/MCP caller sees the parsed spec, not the raw input.
    var canonicalString: String {
        switch self {
        case .calendar(let hour, let minute):
            return String(format: "%02d:%02d", hour, minute)
        case .significantTime(let event, let offsetMinutes):
            let label = event == .sunrise ? "sunrise" : "sunset"
            if offsetMinutes == 0 { return label }
            return offsetMinutes > 0 ? "\(label)+\(offsetMinutes)" : "\(label)\(offsetMinutes)"
        }
    }
}

// MARK: - Resolved Condition (predicate composition input)

/// A `--condition` row resolved against a real HomeKit accessory + characteristic.
/// Shared by `createAutomation` (button/characteristic triggers) and
/// `createTimeAutomation` (HH:MM / sunrise/sunset triggers) so both call sites
/// build identically-shaped predicates via the shared `buildCombinedPredicate` helper.
fileprivate struct ResolvedCondition {
    let accessory: HMAccessory
    let characteristic: HMCharacteristic
    let property: String
    let value: NSCopying & NSObjectProtocol
    let rawValue: String
    /// Comparison the condition applies. Defaults to equality everywhere the row
    /// does not name an operator, so existing `accessory:property:value` rows keep
    /// producing the exact predicate they always have.
    let comparison: ConditionComparison
}

/// The event a characteristic/button automation fires on. `equality` is the historic
/// `HMCharacteristicEvent` (exact value match — button presses, and the boolean/state
/// sensors HomeClaw has always supported). `threshold` is the ordered
/// `HMCharacteristicThresholdRangeEvent` a numeric sensor needs in order to fire at all.
fileprivate enum TriggerEventSpec {
    case equality(NSCopying)
    case threshold(HMNumberRange)
}

/// Central HomeKit interface. Must run on @MainActor because HMHomeManager
/// requires main-thread delegate callbacks.
@MainActor
final class HomeKitManager: NSObject, Observable {
    static let shared = HomeKitManager()

    /// True when the app should bypass HomeKit and serve `DemoFixtures` data.
    /// Used by App Store screenshot capture so we never leak real home data.
    /// Gate: `--ui-test-demo` launch arg or `HOMECLAW_DEMO=1` env var.
    /// Evaluated once at first read and cached — `ProcessInfo` results don't
    /// change for the lifetime of the process.
    static let isDemoMode: Bool = {
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--ui-test-demo") { return true }
        return ProcessInfo.processInfo.environment["HOMECLAW_DEMO"] == "1"
    }()

    private var homeManager: HMHomeManager?
    private var homesReady = false
    private var pendingContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]

    private let cache = CharacteristicCache.shared
    private var isWarmingCache = false
    /// Last-known reachability per accessory, used to drop no-op delegate callbacks.
    private let reachability = ReachabilityTracker()
    private var menuPushTask: Task<Void, Never>?
    private var hydrationRetryTask: Task<Void, Never>?
    private var savedReferenceTask: Task<Void, Never>?
    private let serialNumberReader = SerialNumberReader()
    /// Accessories that the allow list or a trigger uses again and whose first read has not started.
    private var recoveredAccessoryIDs: Set<String> = []
    /// Accessories that were read and subscribed to, or are now, since the last full read started.
    private var readAccessoryIDs: Set<String> = []
    private var isWarmingRecovered = false
    /// Characteristics of the recovered accessory that is read now whose first read is not complete.
    private var unreadCharacteristicIDs: Set<UUID> = []
    /// Characteristics whose value did not load after a recovery and is still unknown.
    private var missingFirstValues: Set<UUID> = []

    private(set) var homes: [HMHome] = []

    override private init() {
        super.init()
    }

    /// Create the HMHomeManager and begin HomeKit discovery.
    /// Call this after the first scene is connected so macOS can host
    /// the TCC consent dialog. On macOS 26.4+, creating HMHomeManager
    /// before a window exists causes a TCC privacy violation crash.
    func start() {
        guard homeManager == nil else { return }

        if Self.isDemoMode {
            AppLogger.homekit.info("Demo mode enabled — serving DemoFixtures, skipping HMHomeManager")
            homesReady = true
            for continuation in pendingContinuations.values { continuation.resume() }
            pendingContinuations.removeAll()
            NotificationCenter.default.post(
                name: .homeKitStatusDidChange,
                object: nil,
                userInfo: ["ready": true, "homeNames": [DemoFixtures.homeName]]
            )
            scheduleMenuDataPush()
            return
        }

        let manager = HMHomeManager()
        manager.delegate = self
        homeManager = manager
        AppLogger.homekit.info("HMHomeManager created, waiting for homes...")

        // HomeKit does not report every rename or room move. Keep the saved details
        // current so they still match if the ids change at the next restart.
        savedReferenceTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(300))
                refreshSavedReferences()
            }
        }
    }

    // MARK: - Saved References

    /// Updates the ids saved in the configuration from the current HomeKit objects. Then reads the
    /// serial numbers it still needs from the accessories, and updates the ids again.
    func refreshSavedReferences() {
        guard !Self.isDemoMode else { return }
        updateSavedReferences()
        let wanted = HomeClawConfig.shared.accessoriesNeedingSerial()
        guard !wanted.isEmpty else { return }
        let accessories = Dictionary(
            homes.flatMap(\.accessories).map { ($0.uniqueIdentifier.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        let items = wanted.compactMap { id -> SerialNumberReader.Item? in
            guard let accessory = accessories[id], accessory.isReachable else { return nil }
            return SerialNumberReader.Item(id: accessory.uniqueIdentifier) { [self] in
                // `serialNumber(of:)` uses the first one that has a value, so that one must have answered.
                for characteristic in AccessoryModel.serialNumberCharacteristics(of: accessory) {
                    let succeeded = await readValueWithTimeout(characteristic).succeeded
                    if (characteristic.value as? String)?.isEmpty == false { return succeeded }
                }
                return false
            }
        }
        Task { await serialNumberReader.read(items) { updateSavedReferences() } }
    }

    private func updateSavedReferences() {
        let config = HomeClawConfig.shared
        let defaultHomeID = config.defaultHomeID
        let recovered = config.updateLiveReferences(homes.flatMap { home in
            [LiveReference(kind: .home, id: home.uniqueIdentifier.uuidString,
                           details: SavedReferenceDetails(home: home.name, name: home.name))]
                + home.accessories.map { accessory in
                    LiveReference(
                        kind: .accessory, id: accessory.uniqueIdentifier.uuidString,
                        details: SavedReferenceDetails(
                            home: home.name, name: accessory.name, room: accessory.room?.name,
                            manufacturer: accessory.manufacturer, model: accessory.model,
                            serial: AccessoryModel.serialNumber(of: accessory),
                            homeID: home.uniqueIdentifier.uuidString),
                        serialIsRead: serialNumberReader.readIDs.contains(accessory.uniqueIdentifier))
                }
                + allActionSets(in: home).map { entry in
                    LiveReference(kind: .scene, id: entry.actionSet.uniqueIdentifier.uuidString,
                                  details: SavedReferenceDetails(home: home.name, name: entry.actionSet.name))
                }
        })
        if !recovered.isEmpty || config.defaultHomeID != defaultHomeID { scheduleMenuDataPush() }
        guard !recovered.isEmpty else { return }
        // In mode `all` the full read can have read it before its trigger recovered.
        recoveredAccessoryIDs.formUnion(recovered.subtracting(readAccessoryIDs))
        Task { await warmRecoveredAccessories() }
    }

    /// Reads and subscribes to accessories that recovered after `warmCache` listed the
    /// exposed ones. Without this they send no updates, so their triggers do not fire.
    private func warmRecoveredAccessories() async {
        guard !isWarmingRecovered else { return }
        isWarmingRecovered = true
        defer { isWarmingRecovered = false }
        // An unreachable one stays in the list until it becomes reachable.
        while let accessory = nextRecoveredAccessory() {
            let id = accessory.uniqueIdentifier.uuidString
            unreadCharacteristicIDs = Set(accessory.services.flatMap(\.characteristics).map(\.uniqueIdentifier))
            defer { unreadCharacteristicIDs = [] }
            // From here on, only `unreadCharacteristicIDs` tells what is a first value.
            recoveredAccessoryIDs.remove(id)
            readAccessoryIDs.insert(id)
            await warm(accessory) { characteristic, name, value in
                // From here on, an update of this one is a change, also while the others are read.
                unreadCharacteristicIDs.remove(characteristic.uniqueIdentifier)
                guard let value else {
                    // A button has no value between two presses, so its next update is a press.
                    if name != "input_event" { missingFirstValues.insert(characteristic.uniqueIdentifier) }
                    return
                }
                cache.mergeValues(for: id, state: [name: value])
            }
        }
        cache.setDeviceHash(exposedDeviceHash)
        scheduleMenuDataPush()
    }

    private func nextRecoveredAccessory() -> HMAccessory? {
        let exposed = filterAccessories(homes.flatMap(\.accessories))
        recoveredAccessoryIDs.formIntersection(exposed.map(\.uniqueIdentifier.uuidString))
        return exposed.first { $0.isReachable && recoveredAccessoryIDs.contains($0.uniqueIdentifier.uuidString) }
    }

    private var exposedDeviceHash: String {
        CharacteristicCache.computeDeviceHash(
            accessoryIDs: filterAccessories(homes.flatMap(\.accessories)).map(\.uniqueIdentifier.uuidString))
    }

    /// Whether an update only tells the first value of a recovered accessory, and so is not a change.
    private func isFirstValue(_ characteristicID: UUID, of accessoryID: String, previous: String?) -> Bool {
        // `previous` can be from another service of the same kind, so it does not count for a missing value.
        let wasMissing = missingFirstValues.remove(characteristicID) != nil
        return wasMissing || unreadCharacteristicIDs.contains(characteristicID)
            || (previous == nil && recoveredAccessoryIDs.contains(accessoryID))
    }

    // MARK: - Readiness

    /// Waits until HomeKit has delivered the initial set of homes, or until the
    /// calling task is cancelled (so an abandoned caller does not stay parked
    /// here forever). Callers that care must check `isReady` afterwards.
    func waitForReady() async {
        if homesReady { return }
        if homeManager == nil {
            AppLogger.homekit.warning("waitForReady() called before start() — HomeKit not yet initialised")
        }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if homesReady || Task.isCancelled { continuation.resume(); return }
                pendingContinuations[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in self.cancelReadinessWait(id) }
        }
    }

    private func cancelReadinessWait(_ id: UUID) {
        pendingContinuations.removeValue(forKey: id)?.resume()
    }

    var isReady: Bool { homesReady }

    /// Accessories that the current filter exposes, across all homes.
    var exposedAccessoryCount: Int {
        if Self.isDemoMode {
            let config = HomeClawConfig.shared
            return config.filterMode == "allowlist" ? config.allowedIDs?.count ?? 0 : totalAccessoryCount
        }
        return filterAccessories(homes.flatMap(\.accessories)).count
    }

    var totalAccessoryCount: Int {
        if Self.isDemoMode { return DemoFixtures.demoAccessoryCount }
        return homes.reduce(0) { $0 + $1.accessories.count }
    }

    /// Home count exposed to views. In demo mode the `homes` array is empty
    /// (HMHome objects can't be synthesized), so views must read this rather
    /// than `homes.count` directly. Routes through `DemoFixtures` to stay in
    /// sync with `listHomes()` if the fixture set ever grows past one home.
    var homeCount: Int {
        if Self.isDemoMode { return DemoFixtures.demoHomeCount }
        return homes.count
    }

    // MARK: - Homes

    func listHomes() async -> [[String: Any]] {
        await waitForReady()
        return currentHomeSummaries()
    }

    func currentHomeSummaries() -> [[String: Any]] {
        if Self.isDemoMode { return DemoFixtures.homeSummaries() }
        let activeHomes = filteredHomes(homeID: nil)
        let activeID = activeHomes.first?.uniqueIdentifier
        return homes.map { home in
            var dict = AccessoryModel.homeSummary(home)
            dict["is_selected"] = (home.uniqueIdentifier == activeID)
            return dict
        }
    }

    /// Both configuration transports store the UUID used by the Settings picker.
    /// Keep set_config's fallback for selectors absent from the current snapshot.
    static func resolvedDefaultHomeID(
        _ selector: String, listHomes: @MainActor () async -> [[String: Any]] = { await HomeKitManager.shared.listHomes() }
    ) async -> String? {
        guard !selector.isEmpty, selector.lowercased() != "none" else { return nil }
        let homes = await listHomes()
        let match = homes.first {
            ($0["id"] as? String) == selector
                || ($0["name"] as? String)?.localizedCaseInsensitiveCompare(selector) == .orderedSame
        }
        return match?["id"] as? String ?? selector
    }

    // MARK: - Rooms

    func listRooms(homeID: String? = nil) async -> [[String: Any]] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.roomSummaries() }
        let targetHomes = filteredHomes(homeID: homeID)
        let bridgeMetadata = BridgeMetadata(homes: targetHomes, isAccessoryVisible: isAccessoryAllowed, isReachable: reportedReachability)
        var result: [[String: Any]] = []
        for home in targetHomes {
            for room in home.rooms {
                let filtered = filterAccessories(room.accessories)
                var dict = AccessoryModel.roomSummary(room)
                dict["accessory_count"] = filtered.count
                dict["accessories"] = filtered.map { accessory in
                    let id = accessory.uniqueIdentifier.uuidString
                    return AccessoryModel.accessorySummary(
                        accessory,
                        cachedState: cache.cachedState(for: id),
                        bridge: bridgeMetadata.bridgeSummary(for: accessory),
                        bridgedAccessoryIDs: bridgeMetadata.bridgedAccessoryIDs(for: accessory),
                        reachable: reportedReachability(of: accessory)
                    )
                }
                result.append(dict)
            }
        }
        if cache.isStale { Task { await warmCache() } }
        return result
    }

    // MARK: - Accessories

    func listAccessories(homeID: String? = nil, room: String? = nil) async -> [[String: Any]] {
        await waitForReady()
        if Self.isDemoMode {
            let all = DemoFixtures.accessorySummaries()
            guard let room else { return all }
            return all.filter { ($0["room"] as? String)?.localizedCaseInsensitiveCompare(room) == .orderedSame }
        }
        let targetHomes = filteredHomes(homeID: homeID)
        var accessories: [HMAccessory] = []

        for home in targetHomes {
            if let roomName = room {
                let matchingRooms = home.rooms.filter {
                    $0.name.localizedCaseInsensitiveCompare(roomName) == .orderedSame
                }
                accessories.append(contentsOf: matchingRooms.flatMap(\.accessories))
            } else {
                accessories.append(contentsOf: home.accessories)
            }
        }

        let filtered = filterAccessories(accessories)

        // Pre-compute enrichment data (scoped to target homes)
        let allFiltered = targetHomes.flatMap { filterAccessories($0.accessories) }
        let displayNames = DeviceMap.computeDisplayNames(for: allFiltered)
        let roomZones = buildRoomZoneLookup(for: targetHomes)
        let bridgeMetadata = BridgeMetadata(homes: targetHomes, isAccessoryVisible: isAccessoryAllowed, isReachable: reportedReachability)

        let result = filtered.map { accessory in
            let id = accessory.uniqueIdentifier
            let semanticType = DeviceMap.inferSemanticType(for: accessory)
            let zone: String? = accessory.room.flatMap { roomZones[$0.uniqueIdentifier] }
            return AccessoryModel.accessorySummary(
                accessory,
                cachedState: cache.cachedState(for: id.uuidString),
                zone: zone,
                displayName: displayNames[id],
                semanticType: semanticType.rawValue,
                bridge: bridgeMetadata.bridgeSummary(for: accessory),
                bridgedAccessoryIDs: bridgeMetadata.bridgedAccessoryIDs(for: accessory),
                reachable: reportedReachability(of: accessory)
            )
        }
        if cache.isStale { Task { await warmCache() } }
        return result
    }

    /// - Parameter refresh: when `true` (default) live-reads supported
    ///   readable characteristics before serializing. Unmapped vendor UUIDs
    ///   retain their last-known values. Pass `false` to skip all live reads
    ///   and return last-known + static values only. Static metadata (serial
    ///   number, model, firmware, manufacturer) never needs a live read, so a
    ///   non-refreshing get is instant — the right choice for whole-home metadata
    ///   sweeps that otherwise trigger the per-call ballooning in issue #66.
    func getAccessory(id: String, homeID: String? = nil, refresh: Bool = true) async throws -> [String: Any]? {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.accessoryDetail(id: id, refresh: refresh) }
        guard let accessory = try findAccessory(id: id, homeID: homeID) else { return nil }
        guard isAccessoryAllowed(accessory) else { return nil }
        let readReport: AccessoryReadReport?
        if refresh {
            let report = await readSupportedValues(for: accessory)
            readReport = report
            updateCacheFromAccessory(accessory, readReport: report)
        } else {
            readReport = nil
        }
        let bridgeMetadata = BridgeMetadata(
            homes: findHome(for: accessory).map { [$0] } ?? filteredHomes(homeID: homeID),
            isAccessoryVisible: isAccessoryAllowed,
            isReachable: reportedReachability
        )
        var detail = AccessoryModel.accessoryDetail(
            accessory,
            bridge: bridgeMetadata.bridgeSummary(for: accessory),
            bridgedAccessoryIDs: bridgeMetadata.bridgedAccessoryIDs(for: accessory),
            readReport: readReport,
            reachable: reportedReachability(of: accessory)
        )
        if let readReport {
            detail = readReport.applyingFreshness(to: detail)
        } else {
            // Signal that dynamic characteristic values were NOT live-read this
            // call. Without a refresh, never-read characteristics serialize as
            // null/last-known, so callers must not mistake a stale/unread value
            // for a fresh one. Static metadata (serial/model/firmware) is always
            // accurate.
            detail = AccessoryReadReport.applyingNoRefresh(to: detail)
        }
        return detail
    }

    /// Read the requested meter independently of the HomeKit characteristic sweep.
    func getEnergy(id: String, homeID: String?) async throws -> [String: Any] {
        await waitForReady()
        guard !Self.isDemoMode else {
            throw ControlError.invalidArgument("Live energy readings are unavailable in demo mode")
        }
        guard let accessory = try findAccessory(id: id, homeID: homeID), isAccessoryAllowed(accessory),
              let home = findHome(for: accessory) else { throw ControlError.accessoryNotFound(id) }
        guard reportedReachability(of: accessory) else { throw ControlError.accessoryUnreachable(id) }
        var snapshot = try await MatterEnergyReader.read(home: home, accessory: accessory) {
            homes.first { $0.uniqueIdentifier == home.uniqueIdentifier }
        }
        // Recheck visibility after the asynchronous device read.
        guard isAccessoryAllowed(accessory), findHome(for: accessory)?.uniqueIdentifier == home.uniqueIdentifier
        else { throw ControlError.accessoryNotFound(id) }
        snapshot["id"] = accessory.uniqueIdentifier.uuidString
        snapshot["name"] = accessory.name
        snapshot["home_id"] = home.uniqueIdentifier.uuidString
        return snapshot
    }

    /// Read only the bolt state of an explicitly identified, exposed lock.
    func getLockState(id: String, homeID: String, serviceID: String) async throws -> [String: Any]? {
        await waitForReady()
        guard let homeUUID = UUID(uuidString: homeID),
              let accessoryUUID = UUID(uuidString: id),
              let serviceUUID = UUID(uuidString: serviceID) else {
            throw ControlError.invalidArgument("id, home_id and service_id must be UUIDs")
        }
        if Self.isDemoMode {
            return try DemoFixtures.getLockState(id: accessoryUUID, homeID: homeUUID, serviceID: serviceUUID)
        }
        let home = try LockStateRead.unique(homes.filter { $0.uniqueIdentifier == homeUUID }, kind: "home")
        guard let accessory = home.accessories.first(where: { $0.uniqueIdentifier == accessoryUUID }),
              isAccessoryAllowed(accessory) else { return nil }
        let service = try LockStateRead.service(
            in: accessory.services, id: serviceUUID, identifier: { $0.uniqueIdentifier },
            isLock: { $0.serviceType == HMServiceTypeLockMechanism }
        )
        let current = try LockStateRead.unique(service.characteristics.filter {
            $0.characteristicType == HMCharacteristicTypeCurrentLockMechanismState
                && $0.properties.contains(HMCharacteristicPropertyReadable)
        }, kind: "current lock state")
        let attestation = await readDirectValue(
            current, accessory: accessory, allowRecovery: true, timeout: LockStateRead.timeout
        )
        var report = AccessoryReadReport()
        report.record(characteristicID: current.uniqueIdentifier, attestation: attestation)
        // Permission can change while the HomeKit read is suspended.
        guard isAccessoryAllowed(accessory), homes.contains(where: { $0.uniqueIdentifier == homeUUID }) else { return nil }
        if attestation.succeeded { updateCacheFromAccessory(accessory, readReport: report) }
        let detail = AccessoryModel.accessoryDetail(
            accessory, readReport: report, reachable: reportedReachability(of: accessory)
        )
        var payload = try LockStateRead.payload(detail: detail, serviceID: service.uniqueIdentifier.uuidString, report: report)
        payload["home_id"] = home.uniqueIdentifier.uuidString
        return payload
    }

    // MARK: - Control

    enum ControlError: Error, LocalizedError {
        case accessoryNotFound(String)
        case accessoryUnreachable(String)
        case characteristicNotFound(String)
        case characteristicNotWritable(String)
        case invalidValue(String)
        case writeFailed(String)
        case ambiguousCharacteristic(String, String)
        case homeNotFound(String)
        case roomNotFound(String)
        case zoneNotFound(String)
        case triggerNotFound(String)
        /// Name matched more than one automation. Payload: the query and a
        /// pre-rendered candidate list (one "name (UUID)" per line).
        case ambiguousTrigger(String, String)
        /// Name matched more than one visible accessory. Payload: the query and a
        /// pre-rendered candidate list (one "name (room, UUID)" per line).
        case ambiguousAccessory(String, String)
        /// Operation needs an HMEventTrigger but the resolved automation is some
        /// other HMTrigger subclass (e.g. a timer automation from the Home app).
        case unsupportedTriggerType(String)
        case sceneNotFound(String)
        /// Name matched more than one scene. Payload: the query and a
        /// pre-rendered candidate list (one "name (UUID)" per line).
        case ambiguousScene(String, String)
        case sceneUnavailableFromMenu(String)
        case serviceNotFound(String)
        /// Service selectors matched more than one service. Payload: pre-rendered detail.
        case ambiguousService(String)
        case invalidArgument(String)

        var errorDescription: String? {
            switch self {
            case .accessoryNotFound(let id): "Accessory not found: \(id)"
            case .accessoryUnreachable(let name): "HomeKit reports the accessory offline: \(name)"
            case .characteristicNotFound(let name): "Characteristic not found: \(name)"
            case .characteristicNotWritable(let name): "Characteristic not writable: \(name)"
            case .invalidValue(let detail): "Invalid value: \(detail)"
            case .writeFailed(let detail): "Write failed: \(detail)"
            case .ambiguousCharacteristic(let name, let options):
                """
                Ambiguous: '\(name)' exists on multiple services. \
                Pass service_name, service_index, or service_id to pick one \
                (service_type is identical across channels on multi-gang accessories):
                \(options)
                """
            case .homeNotFound(let id):
                id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Home selector must not be blank"
                    : "Home not found: \(id)"
            case .roomNotFound(let id): "Room not found: \(id)"
            case .zoneNotFound(let id): "Zone not found: \(id)"
            case .triggerNotFound(let id): "Automation not found: \(id)"
            case .ambiguousTrigger(let name, let options):
                """
                Ambiguous: '\(name)' matches multiple automations. \
                Pass the automation UUID instead:
                \(options)
                """
            case .ambiguousAccessory(let name, let options):
                """
                Ambiguous: '\(name)' matches multiple accessories. \
                Pass the accessory UUID instead:
                \(options)
                """
            case .unsupportedTriggerType(let detail): detail
            case .sceneNotFound(let id): "Scene not found: \(id)"
            case .ambiguousScene(let name, let options):
                """
                Ambiguous: '\(name)' matches multiple scenes. \
                Pass the scene UUID instead:
                \(options)
                """
            case .sceneUnavailableFromMenu(let reason): "Scene unavailable from menu: \(reason)"
            case .serviceNotFound(let detail): "Service not found: \(detail)"
            case .ambiguousService(let detail): "Ambiguous: \(detail)"
            case .invalidArgument(let detail): "Invalid argument: \(detail)"
            }
        }
    }

    func controlAccessory(
        id: String,
        characteristic: String,
        value: String,
        homeID: String? = nil,
        serviceType: String? = nil,
        serviceName: String? = nil,
        serviceID: String? = nil,
        serviceIndex: Int? = nil,
        dryRun: Bool = false,
        verify: Bool = true
    ) async throws -> [String: Any] {
        await waitForReady()

        if Self.isDemoMode {
            let type = CharacteristicMapper.characteristicType(forName: characteristic.lowercased()) ?? characteristic.uppercased()
            try Self.validateControlWrite(type: type, property: characteristic, writable: true)
            guard var result = try DemoFixtures.control(
                id: id, characteristic: characteristic, value: value,
                serviceType: serviceType, serviceName: serviceName,
                serviceID: serviceID, serviceIndex: serviceIndex, dryRun: dryRun
            ) else {
                throw ControlError.accessoryNotFound(id)
            }
            if dryRun { return result }
            // Demo writes always land, but honor `verify` so an explicitly unverified
            // write doesn't come back claiming it was confirmed by a readback.
            if verify {
                result["verified"] = true
            } else {
                result["verification_skipped"] = "disabled"
            }
            scheduleMenuDataPush()
            return result
        }

        guard let accessory = try findAccessory(id: id, homeID: homeID, forWrite: true) else {
            throw ControlError.accessoryNotFound(id)
        }
        guard isAccessoryAllowed(accessory) else {
            throw ControlError.accessoryNotFound(id)
        }
        guard accessory.isReachable else {
            throw ControlError.accessoryUnreachable(accessory.name)
        }

        // Find the characteristic by human-readable name or UUID
        let hmCharacteristic: HMCharacteristic
        let targetService: ServiceDescriptor
        switch findCharacteristic(
            named: characteristic,
            on: accessory,
            serviceType: serviceType,
            serviceName: serviceName,
            serviceID: serviceID,
            serviceIndex: serviceIndex
        ) {
        case .found(let c, _, let service):
            hmCharacteristic = c
            targetService = service
        case .notFound:
            throw ControlError.characteristicNotFound(characteristic)
        case .ambiguous(let services):
            let options = services.map(\.selectorHint).joined(separator: "\n")
            throw ControlError.ambiguousCharacteristic(characteristic, options)
        case .noServiceMatched(let services):
            let options = services.map(\.selectorHint).joined(separator: "\n")
            throw ControlError.serviceNotFound(
                """
                No service on '\(accessory.name)' matches the given selectors. \
                '\(characteristic)' is on:
                \(options)
                """
            )
        }

        // Check writability via properties
        try Self.validateControlWrite(
            type: hmCharacteristic.characteristicType,
            property: characteristic,
            writable: hmCharacteristic.properties.contains(HMCharacteristicPropertyWritable)
        )

        // Parse value
        guard let parsedValue = CharacteristicMapper.parseValue(value, for: hmCharacteristic) else {
            throw ControlError.invalidValue("Cannot parse '\(value)' for \(characteristic)")
        }

        // Dry run: validate without writing
        if dryRun {
            let currentValue = hmCharacteristic.value.map { CharacteristicMapper.formatValue($0, for: hmCharacteristic.characteristicType) } ?? "unknown"
            var result: [String: Any] = [
                "dry_run": true,
                "valid": true,
                "name": accessory.name,
                "id": accessory.uniqueIdentifier.uuidString,
                "characteristic": characteristic,
                "current_value": currentValue,
                "new_value": value,
                "parsed_value": "\(parsedValue)",
                "service": targetService.dictionary,
            ]
            if let home = findHome(for: accessory) {
                result["home"] = home.name
            }
            return result
        }

        // Write
        do {
            try await hmCharacteristic.writeValue(parsedValue)
            let home = findHome(for: accessory)
            AppLogger.homekit.info(
                "[\(home?.name ?? "?")] Set \(accessory.name).\(targetService.name).\(characteristic) = \(value)"
            )
            HomeEventLogger.shared.logAccessoryControlled(
                accessoryID: accessory.uniqueIdentifier.uuidString,
                accessoryName: accessory.name,
                characteristic: characteristic,
                value: value,
                homeName: home?.name,
                homeID: home?.uniqueIdentifier.uuidString
            )
        } catch {
            throw AccessoryWriteFailure.failed("\(error.localizedDescription)")
        }

        // Confirm only the written characteristic. An unrelated serial refresh
        // can delay this read until after the client's request times out.
        let isReadable = hmCharacteristic.properties.contains(HMCharacteristicPropertyReadable)
        let verification = verify && isReadable
            ? await confirmWrite(of: parsedValue, on: hmCharacteristic, bridged: accessory.isBridged)
            : nil

        // A HomeKit write callback is not proof that the device changed.
        // Keep the command failed when requested readback cannot confirm it.
        if case .unconfirmed(let lastRead) = verification {
            let target = "\(accessory.name).\(targetService.name).\(characteristic)"
            let detail = lastRead.map {
                "\(target) last read \($0), not the requested \(value)"
            } ?? "\(target) did not return a fresh value"
            throw AccessoryWriteFailure.unconfirmed(detail)
        }

        let bridgeMetadata = BridgeMetadata(
            homes: findHome(for: accessory).map { [$0] } ?? filteredHomes(homeID: homeID),
            isAccessoryVisible: isAccessoryAllowed,
            isReachable: reportedReachability
        )
        var result = AccessoryModel.accessorySummary(
            accessory,
            bridge: bridgeMetadata.bridgeSummary(for: accessory),
            bridgedAccessoryIDs: bridgeMetadata.bridgedAccessoryIDs(for: accessory),
            reachable: reportedReachability(of: accessory)
        )

        // The summary's flat `state` map keys on characteristic name, so on a multi-gang
        // accessory every channel collapses into one entry and the caller can't tell
        // which channel was written. Report the targeted service and its post-write
        // readback explicitly.
        result["characteristic"] = characteristic
        result["service"] = targetService.dictionary
        let confirmedValue: String?
        if case .confirmed(let observedValue) = verification {
            confirmedValue = observedValue
            missingFirstValues.remove(hmCharacteristic.uniqueIdentifier)
            let name = CharacteristicMapper.name(for: hmCharacteristic.characteristicType)
            // The cache is keyed by name, so do not assign one channel's fresh
            // value to a flattened entry shared by more than one channel.
            if AccessoryModel.isInterestingState(name),
               accessory.services.lazy.flatMap(\.characteristics).filter({
                   CharacteristicMapper.name(for: $0.characteristicType) == name
               }).prefix(2).count == 1 {
                cache.mergeValues(for: accessory.uniqueIdentifier.uuidString, state: [name: observedValue])
                cache.save()
            }
        } else {
            confirmedValue = nil
        }
        result.merge(AccessoryWriteVerification.successFields(
            confirmedValue: confirmedValue,
            verificationRequested: verify,
            lastKnownValue: hmCharacteristic.value.map {
                CharacteristicMapper.formatValue($0, for: hmCharacteristic.characteristicType)
            }
        )) { _, current in current }
        return result
    }

    private func confirmWrite(
        of parsedValue: Any, on characteristic: HMCharacteristic, bridged: Bool
    ) async -> AccessoryWriteVerification.Outcome {
        let step = characteristic.metadata?.stepValue?.doubleValue
        let start = ContinuousClock.now
        return await AccessoryWriteVerification.confirm(
            bridged: bridged,
            elapsed: { start.duration(to: ContinuousClock.now) },
            sleep: { try await Task.sleep(for: $0) },
            read: { timeout in
                let read = await self.readValueWithTimeout(characteristic, timeout: timeout)
                return AccessoryWriteVerification.observe(
                    succeeded: read.succeeded, value: characteristic.value,
                    matches: { Self.valuesMatch($0, parsedValue, step: step) },
                    format: { CharacteristicMapper.formatValue($0, for: characteristic.characteristicType) }
                )
            }
        )
    }

    /// Compares a post-write readback against the value we asked HomeKit to write.
    ///
    /// Numbers get a tolerance of *half* the characteristic's step: an accessory that
    /// snaps a write to its step grid lands within half a step, while a value that
    /// never changed sits a full step or more away. A full-step tolerance would call
    /// brightness 0 a successful write of brightness 1. Everything else is compared by
    /// string description.
    static func valuesMatch(_ readBack: Any?, _ written: Any, step: Double? = nil) -> Bool {
        guard let readBack else { return false }
        if let a = readBack as? NSNumber, let b = written as? NSNumber {
            // Bools bridge to NSNumber too, and there `1 == true` is exactly what we want.
            let tolerance = max((step ?? 0) / 2, 0.0001)
            return abs(a.doubleValue - b.doubleValue) <= tolerance
        }
        return String(describing: readBack) == String(describing: written)
    }

    // MARK: - Scenes

    /// Returns every action set reachable in a home — both the user-visible ones
    /// in `home.actionSets` and the trigger-owned ones reachable only through
    /// `trigger.actionSets`. Trigger-owned sets are created when the Home app
    /// (or any client using the private `HMActionSetTypeTriggerOwned` selector)
    /// makes a per-button automation action set — they don't show as scene tiles
    /// and `home.actionSets` doesn't enumerate them.
    private func allActionSets(in home: HMHome) -> [(actionSet: HMActionSet, hidden: Bool)] {
        var seen: Set<UUID> = []
        var result: [(HMActionSet, Bool)] = []
        for set in home.actionSets where seen.insert(set.uniqueIdentifier).inserted {
            result.append((set, false))
        }
        for trigger in home.triggers {
            for set in trigger.actionSets where seen.insert(set.uniqueIdentifier).inserted {
                result.append((set, true))
            }
        }
        return result
    }

    func listScenes(homeID: String? = nil) async -> [[String: Any]] {
        await waitForReady()
        if Self.isDemoMode {
            return DemoFixtures.sceneSummaries.map { scene in
                var dict = scene
                dict["home_name"] = DemoFixtures.homeName
                return dict
            }
        }
        let targetHomes = filteredHomes(homeID: homeID)
        return targetHomes.flatMap { home in
            allActionSets(in: home).map { (actionSet, hidden) in
                var dict = AccessoryModel.sceneSummary(actionSet)
                dict["home_name"] = home.name
                if hidden { dict["hidden"] = true }
                return dict
            }
        }
    }

    func triggerScene(id: String, homeID: String? = nil, fromMenu: Bool = false) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let scene = DemoFixtures.sceneSummaries.first(where: {
                ($0["id"] as? String) == id
                    || ($0["name"] as? String)?.localizedCaseInsensitiveCompare(id) == .orderedSame
            }) else {
                throw ControlError.sceneNotFound(id)
            }
            return scene
        }
        let targetHomes = try writeHomes(homeID: homeID)

        // UUID first, then name — across visible + trigger-owned hidden action
        // sets, matching get_scene's lookup (issue #76). Executing a hidden set
        // uses the same public executeActionSet API as visible ones.
        for byUUID in [true, false] {
            for home in targetHomes {
                for (actionSet, _) in allActionSets(in: home) {
                    let matched = byUUID
                        ? actionSet.uniqueIdentifier.uuidString.caseInsensitiveCompare(id) == .orderedSame
                        : actionSet.name.localizedCaseInsensitiveCompare(id) == .orderedSame
                    guard matched else { continue }
                    if fromMenu, let reason = menuSceneDisabledReason(actionSet, in: home) {
                        throw ControlError.sceneUnavailableFromMenu(reason)
                    }
                    try await home.executeActionSet(actionSet)
                    AppLogger.homekit.info("[\(home.name)] Triggered scene: \(actionSet.name)")
                    HomeEventLogger.shared.logSceneTriggered(
                        sceneID: actionSet.uniqueIdentifier.uuidString,
                        sceneName: actionSet.name,
                        homeName: home.name,
                        homeID: home.uniqueIdentifier.uuidString
                    )
                    return AccessoryModel.sceneSummary(actionSet)
                }
            }
        }

        throw ControlError.accessoryNotFound("Scene not found: \(id)")
    }

    func getScene(id: String, homeID: String? = nil) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let detail = DemoFixtures.getScene(id: id) else {
                throw ControlError.accessoryNotFound("Scene not found: \(id)")
            }
            return detail
        }
        let targetHomes = filteredHomes(homeID: homeID)

        // Try by UUID first (across visible + trigger-owned hidden action sets)
        for home in targetHomes {
            for (actionSet, hidden) in allActionSets(in: home)
                where actionSet.uniqueIdentifier.uuidString == id {
                var detail = AccessoryModel.sceneDetail(actionSet)
                detail["home_name"] = home.name
                if hidden { detail["hidden"] = true }
                return detail
            }
        }

        // Try by name
        for home in targetHomes {
            for (actionSet, hidden) in allActionSets(in: home)
                where actionSet.name.localizedCaseInsensitiveCompare(id) == .orderedSame {
                var detail = AccessoryModel.sceneDetail(actionSet)
                detail["home_name"] = home.name
                if hidden { detail["hidden"] = true }
                return detail
            }
        }

        throw ControlError.accessoryNotFound("Scene not found: \(id)")
    }

    // MARK: - Scene Management

    func deleteScene(name: String, homeName: String? = nil, dryRun: Bool = false) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = DemoFixtures.deleteScene(name: name, dryRun: dryRun) else {
                throw ControlError.accessoryNotFound("Scene not found: \(name)")
            }
            return result
        }
        let targetHomes = try writeHomes(homeID: homeName)

        // Accept UUID or name (issue #76: scene commands key uniformly on either).
        // Only visible action sets are deletable — removing trigger-owned hidden
        // sets is gated behind an Apple-only SPI entitlement (docs/PRIVATE_API.md).
        for home in targetHomes {
            if let actionSet = home.actionSets.first(where: {
                $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(name) == .orderedSame
                    || $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) {
                if dryRun {
                    return [
                        "dry_run": true,
                        "valid": true,
                        "name": actionSet.name,
                        "home": home.name,
                        "action_count": actionSet.actions.count,
                    ]
                }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    home.removeActionSet(actionSet) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                AppLogger.homekit.info("[\(home.name)] Deleted scene: \(name)")
                return [
                    "deleted": true,
                    "name": actionSet.name,
                    "home": home.name,
                ]
            }
        }

        throw ControlError.accessoryNotFound("Scene not found: \(name)")
    }

    /// Renames a scene in place with `HMActionSet.updateName`. The scene keeps its
    /// UUID, so automations, Siri and Home app tiles that use it keep working.
    ///
    /// Resolves `id` by UUID, then by case-insensitive name, across visible scenes
    /// and trigger-owned action sets. A name matching several of them is refused
    /// with their UUIDs (#136) rather than renaming whichever HomeKit lists first.
    /// A trigger-owned (hidden) set is refused (#62): it is not a scene in the Home
    /// app, and only Apple's Home app may write it (docs/PRIVATE_API.md).
    func renameScene(
        id: String,
        newName: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            return try await DemoFixtures.renameScene(id: id, newName: newName, dryRun: dryRun)
        }
        let home = try resolveHome(homeID: homeID)
        // Visible and hidden sets alike: lookup, ambiguity and the duplicate-name
        // check all see what `scenes` lists.
        return try await SceneRename.rename(
            id, to: newName, among: allActionSets(in: home),
            name: { $0.actionSet.name },
            id: { $0.actionSet.uniqueIdentifier.uuidString },
            hidden: { $0.hidden },
            homeName: home.name,
            dryRun: dryRun
        ) { entry in
            let actionSet = entry.actionSet
            let oldName = actionSet.name
            do {
                try await homeKitAsync { actionSet.updateName(newName, completionHandler: $0) }
            } catch {
                throw SceneRename.describeError(error, newName: newName)
            }
            AppLogger.homekit.info("[\(home.name)] Renamed scene '\(oldName)' → '\(newName)'")
        }
    }

    func assignRooms(
        homeName: String? = nil,
        assignments: [[String: String]],
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.assignRooms(assignments: assignments, dryRun: dryRun) }
        let home = try resolveHome(homeID: homeName)

        var assigned = 0
        var skipped = 0
        var notFound: [String] = []
        var details: [[String: String]] = []

        for entry in assignments {
            guard let targetRoomName = entry["room"] else {
                skipped += 1
                continue
            }

            // Support UUID-based matching (preferred) or name-based (fallback).
            // UUID avoids ambiguity when multiple accessories share the same name
            // (e.g., fan + light services from a ceiling fan).
            let accessory: HMAccessory?
            let identifier: String
            if let uuidStr = entry["uuid"] {
                accessory = home.accessories.first(where: {
                    $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(uuidStr) == .orderedSame
                })
                identifier = uuidStr
            } else if let accessoryName = entry["accessory"] {
                // A duplicate name is skipped and reported, never resolved to
                // whichever accessory HomeKit enumerates first.
                do {
                    accessory = try findAccessoryByName(accessoryName, room: nil, in: home)
                } catch {
                    skipped += 1
                    details.append([
                        "accessory": accessoryName,
                        "room": targetRoomName,
                        "status": "ambiguous",
                        "error": error.localizedDescription,
                    ])
                    continue
                }
                identifier = accessoryName
            } else {
                skipped += 1
                continue
            }

            guard let accessory else {
                notFound.append(identifier)
                continue
            }

            // Already in the correct room?
            if let currentRoom = accessory.room,
               currentRoom.name.localizedCaseInsensitiveCompare(targetRoomName) == .orderedSame
            {
                skipped += 1
                details.append([
                    "accessory": accessory.name,
                    "room": currentRoom.name,
                    "status": "already_assigned",
                ])
                continue
            }

            if dryRun {
                assigned += 1
                details.append([
                    "accessory": accessory.name,
                    "room": targetRoomName,
                    "status": "would_assign",
                ])
                continue
            }

            // Find or create target room
            let room: HMRoom
            if let existing = findRoom(id: targetRoomName, in: home) {
                room = existing
            } else {
                room = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMRoom, Error>) in
                    home.addRoom(withName: targetRoomName) { newRoom, error in
                        if let error { continuation.resume(throwing: error) }
                        else if let newRoom { continuation.resume(returning: newRoom) }
                        else { continuation.resume(throwing: ControlError.writeFailed("Failed to create room: \(targetRoomName)")) }
                    }
                }
            }

            try await homeKitAsync { home.assignAccessory(accessory, to: room, completionHandler: $0) }

            assigned += 1
            details.append([
                "accessory": accessory.name,
                "room": room.name,
                "status": "assigned",
            ])
        }

        var result: [String: Any] = [
            "home": home.name,
            "assigned": assigned,
            "skipped": skipped,
            "not_found": notFound,
            "details": details,
        ]
        // No "dry_run" echo on real runs — readers default the absent key to false (issue #76).
        if dryRun { result["dry_run"] = true }
        return result
    }

    /// Renames an accessory, or one of its services.
    ///
    /// With no service selector, renames the accessory plus its primary service (the
    /// Home app tile title). With a selector — or when `id` is a service UUID — renames
    /// only that service, which is how a second gang's "Switch 2" tile on a multi-gang
    /// accessory gets its own name. That writes the home's service name, so it works
    /// even where the accessory reports its HAP Name characteristic as read-only.
    func renameAccessory(
        id: String,
        newName: String,
        homeID: String? = nil,
        serviceType: String? = nil,
        serviceName: String? = nil,
        serviceID: String? = nil,
        serviceIndex: Int? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        let hasServiceSelector = serviceType != nil || serviceName != nil || serviceID != nil || serviceIndex != nil
        if Self.isDemoMode {
            if hasServiceSelector {
                throw ControlError.invalidArgument("service-level rename is not available in demo mode")
            }
            guard let result = DemoFixtures.renameAccessory(id: id, newName: newName, dryRun: dryRun) else {
                throw ControlError.accessoryNotFound(id)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        guard let target = try findServiceTarget(id: id, homeID: homeID) else {
            throw ControlError.accessoryNotFound(id)
        }
        let accessory = target.accessory

        if hasServiceSelector || target.service != nil {
            // Service-level rename is new surface, so it honours the device filter like
            // control and set_display_as; the accessory-level path below predates it.
            guard isAccessoryAllowed(accessory) else {
                throw ControlError.accessoryNotFound(id)
            }
            let candidates = (target.service.map { [$0] } ?? accessory.services)
                .filter { Self.isRenamableService(type: $0.serviceType) }
            let service = try selectService(
                on: accessory, from: candidates, purpose: "that can be renamed",
                type: serviceType, name: serviceName, id: serviceID, index: serviceIndex
            )
            let oldServiceName = service.name
            var result: [String: Any] = [
                "accessory": accessory.name,
                "service": ServiceDescriptor(service).dictionary,
                "old_name": oldServiceName,
                "new_name": newName,
                "home": home.name,
            ]
            if dryRun {
                result["dry_run"] = true
                return result
            }
            try await homeKitAsync { service.updateName(newName, completionHandler: $0) }
            AppLogger.homekit.info("[\(home.name)] Renamed service '\(oldServiceName)' on '\(accessory.name)' → '\(newName)'")
            result["services_renamed"] = 1
            result["dry_run"] = false
            return result
        }

        let oldName = accessory.name
        if dryRun {
            return ["old_name": oldName, "new_name": newName, "home": home.name, "dry_run": true] as [String: Any]
        }

        try await homeKitAsync { accessory.updateName(newName, completionHandler: $0) }

        // The Home app tile title reads HMService.name on the primary service,
        // not HMAccessory.name. Rename the primary service if marked; fall back
        // to the first functional service (excluding AccessoryInformation and
        // Battery, which are supporting services). Renaming ONE service
        // preserves distinct per-service names on multi-button accessories
        // ("Button 1", "Button 2") while still keeping the Home app tile title
        // in sync.
        var renamedServices: [String] = []
        let serviceToRename = accessory.services.first(where: { $0.isPrimaryService })
            ?? accessory.services.first(where: {
                $0.serviceType != HMServiceTypeAccessoryInformation
                && $0.serviceType != HMServiceTypeBattery
            })
        if let service = serviceToRename {
            let oldServiceName = service.name
            do {
                try await homeKitAsync { service.updateName(newName, completionHandler: $0) }
                renamedServices.append(oldServiceName)
            } catch {
                AppLogger.homekit.warning("[\(home.name)] Service rename failed for '\(oldServiceName)' (type \(service.serviceType)): \(error.localizedDescription)")
            }
        }

        AppLogger.homekit.info("[\(home.name)] Renamed '\(oldName)' → '\(newName)' (services: \(renamedServices.count))")
        return [
            "old_name": oldName,
            "new_name": newName,
            "home": home.name,
            "services_renamed": renamedServices.count,
            "dry_run": false
        ] as [String: Any]
    }

    /// Sets the Home app's "Display As" for a switch or outlet service: what the
    /// switch controls ("light", "fan") or the service's own type ("switch" /
    /// "outlet", also accepted as "default"). Writes the service's associated
    /// service type in the home, as the Home app does.
    ///
    /// Only switch and outlet services support this, and the accessory's category
    /// is unaffected — HomeKit exposes no public way to change either.
    func setDisplayAs(
        id: String,
        displayAs: String,
        homeID: String? = nil,
        serviceType: String? = nil,
        serviceName: String? = nil,
        serviceID: String? = nil,
        serviceIndex: Int? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            throw ControlError.invalidArgument("display_as is not available in demo mode")
        }
        let home = try resolveHome(homeID: homeID)
        guard let target = try findServiceTarget(id: id, homeID: homeID),
              isAccessoryAllowed(target.accessory)
        else {
            throw ControlError.accessoryNotFound(id)
        }
        let accessory = target.accessory

        let candidates = target.service.map { [$0] }
            ?? accessory.services.filter { AccessoryModel.supportsDisplayAs($0) }
        let service = try selectService(
            on: accessory, from: candidates, purpose: "that supports Display As (switch or outlet)",
            type: serviceType, name: serviceName, id: serviceID, index: serviceIndex
        )
        guard let own = AccessoryModel.ownDisplayAs(serviceType: service.serviceType) else {
            throw ControlError.invalidArgument(
                "Display As only applies to switch and outlet services; '\(service.name)' is \(CharacteristicMapper.serviceCategory(for: service.serviceType) ?? service.serviceType)"
            )
        }
        guard let newType = AccessoryModel.associatedServiceType(forDisplayAs: displayAs, serviceType: service.serviceType) else {
            throw ControlError.invalidArgument(
                "display_as must be light, fan, or \(own) for '\(service.name)' (\(own == "outlet" ? "an" : "a") \(own) can show as itself, a light, or a fan)"
            )
        }

        let newDisplayAs = newType.map(AccessoryModel.displayAsName(forAssociatedType:)) ?? own
        var result: [String: Any] = [
            "accessory": accessory.name,
            "service": ServiceDescriptor(service).dictionary,
            "old_display_as": AccessoryModel.displayAs(of: service) ?? own,
            "new_display_as": newDisplayAs,
            "home": home.name,
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }
        try await homeKitAsync { service.updateAssociatedServiceType(newType, completionHandler: $0) }
        AppLogger.homekit.info("[\(home.name)] Display As for '\(service.name)' on '\(accessory.name)' → \(newDisplayAs)")
        result["dry_run"] = false
        return result
    }

    // MARK: - Service Groups

    // A Home app accessory group ("Group with Other Accessories") is an HMServiceGroup:
    // a named set of services the Home app shows as one tile and Siri controls as one.
    // Members are services, so one gang of a multi-gang accessory can join on its own.

    /// Lists the home's service groups and their members. A group with any member
    /// on an accessory the device filter hides is left out entirely (neither its name
    /// nor its members are shown) and only counted in `hidden_groups`.
    func listServiceGroups(homeID: String? = nil) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { return ["home": DemoFixtures.homeName, "groups": [] as [[String: Any]]] }
        let home = try resolveHome(homeID: homeID)
        let visible = home.serviceGroups.filter { isGroupVisible($0) }
        var result: [String: Any] = [
            "home": home.name,
            "groups": visible.map { serviceGroupDictionary($0) },
        ]
        let hidden = home.serviceGroups.count - visible.count
        if hidden > 0 { result["hidden_groups"] = hidden }
        return result
    }

    /// Creates a service group with `members` (accessory names/UUIDs or service UUIDs).
    /// Members must all be the same kind unless `allowMixed`. If HomeKit rejects a
    /// member, the half-built group is removed again so no partial group is left.
    func createServiceGroup(
        name: String,
        members: [String],
        allowMixed: Bool = false,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { throw ControlError.invalidArgument("groups are not available in demo mode") }
        let home = try resolveHome(homeID: homeID)
        guard !members.isEmpty else { throw ControlError.invalidArgument("a group needs at least one member") }
        try requireAvailableGroupName(name, in: home)
        let services = try resolveGroupMembers(members, homeID: homeID)
        if !allowMixed { try requireSingleKind(services) }

        var result: [String: Any] = [
            "name": name,
            "home": home.name,
            "services": services.map { groupMemberDictionary($0) },
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }

        let group = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMServiceGroup, Error>) in
            home.addServiceGroup(withName: name) { group, error in
                if let error { continuation.resume(throwing: error) }
                else if let group { continuation.resume(returning: group) }
                else { continuation.resume(throwing: ControlError.writeFailed("HomeKit returned no group")) }
            }
        }
        for service in services {
            do {
                try await homeKitAsync { group.addService(service, completionHandler: $0) }
            } catch {
                let rejected = "HomeKit rejected '\(service.name)' on '\(service.accessory?.name ?? "?")' (\(error.localizedDescription))"
                do {
                    try await homeKitAsync { home.removeServiceGroup(group, completionHandler: $0) }
                } catch let rollbackError {
                    AppLogger.homekit.error("[\(home.name)] Rollback of group '\(name)' failed: \(rollbackError.localizedDescription)")
                    throw ControlError.writeFailed(
                        "\(rejected), and removing the half-built group '\(name)' also failed (\(rollbackError.localizedDescription)). Delete it with `groups delete \(group.uniqueIdentifier.uuidString)`"
                    )
                }
                throw ControlError.writeFailed("\(rejected); the new group '\(name)' was removed again")
            }
        }
        AppLogger.homekit.info("[\(home.name)] Created group '\(name)' with \(services.count) service(s)")
        result["id"] = group.uniqueIdentifier.uuidString
        result["dry_run"] = false
        return result
    }

    /// Adds members to a group. Services already in it are skipped and reported.
    func addToServiceGroup(
        groupID: String,
        members: [String],
        allowMixed: Bool = false,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { throw ControlError.invalidArgument("groups are not available in demo mode") }
        let home = try resolveHome(homeID: homeID)
        let group = try findServiceGroup(groupID, in: home)
        guard !members.isEmpty else { throw ControlError.invalidArgument("no members given") }
        let services = try resolveGroupMembers(members, homeID: homeID)
        let existingIDs = Swift.Set(group.services.map(\.uniqueIdentifier))
        let toAdd = services.filter { !existingIDs.contains($0.uniqueIdentifier) }
        if !allowMixed { try requireSingleKind(group.services + toAdd) }

        var result: [String: Any] = [
            "group": group.name,
            "id": group.uniqueIdentifier.uuidString,
            "home": home.name,
            "added": toAdd.map { groupMemberDictionary($0) },
            "already_members": services.filter { existingIDs.contains($0.uniqueIdentifier) }.map { groupMemberDictionary($0) },
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }
        try await applyToGroup(group, services: toAdd, verb: "add") { service, done in
            group.addService(service, completionHandler: done)
        }
        AppLogger.homekit.info("[\(home.name)] Added \(toAdd.count) service(s) to group '\(group.name)'")
        result["dry_run"] = false
        return result
    }

    /// Removes members from a group. Services not in it are skipped and reported.
    func removeFromServiceGroup(
        groupID: String,
        members: [String],
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { throw ControlError.invalidArgument("groups are not available in demo mode") }
        let home = try resolveHome(homeID: homeID)
        let group = try findServiceGroup(groupID, in: home)
        guard !members.isEmpty else { throw ControlError.invalidArgument("no members given") }
        let (toRemove, notMembers) = try resolveMembersToRemove(members, from: group, homeID: homeID)

        var result: [String: Any] = [
            "group": group.name,
            "id": group.uniqueIdentifier.uuidString,
            "home": home.name,
            "removed": toRemove.map { groupMemberDictionary($0) },
            "not_members": notMembers,
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }
        try await applyToGroup(group, services: toRemove, verb: "remove") { service, done in
            group.removeService(service, completionHandler: done)
        }
        AppLogger.homekit.info("[\(home.name)] Removed \(toRemove.count) service(s) from group '\(group.name)'")
        // HomeKit may drop a group whose last member was removed; say so if it did.
        if !home.serviceGroups.contains(where: { $0.uniqueIdentifier == group.uniqueIdentifier }) {
            result["group_deleted"] = true
        }
        result["dry_run"] = false
        return result
    }

    func renameServiceGroup(
        groupID: String,
        newName: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { throw ControlError.invalidArgument("groups are not available in demo mode") }
        let home = try resolveHome(homeID: homeID)
        let group = try findServiceGroup(groupID, in: home)
        try requireAvailableGroupName(newName, in: home, excluding: group)
        let oldName = group.name
        var result: [String: Any] = [
            "old_name": oldName,
            "new_name": newName,
            "id": group.uniqueIdentifier.uuidString,
            "home": home.name,
        ]
        if dryRun {
            result["dry_run"] = true
            return result
        }
        try await homeKitAsync { group.updateName(newName, completionHandler: $0) }
        AppLogger.homekit.info("[\(home.name)] Renamed group '\(oldName)' → '\(newName)'")
        result["dry_run"] = false
        return result
    }

    /// Deletes a group. Its member accessories and services are untouched.
    func removeServiceGroup(
        groupID: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { throw ControlError.invalidArgument("groups are not available in demo mode") }
        let home = try resolveHome(homeID: homeID)
        let group = try findServiceGroup(groupID, in: home)
        var result = serviceGroupDictionary(group)
        result["home"] = home.name
        if dryRun {
            result["dry_run"] = true
            return result
        }
        try await homeKitAsync { home.removeServiceGroup(group, completionHandler: $0) }
        AppLogger.homekit.info("[\(home.name)] Deleted group '\(group.name)'")
        result["dry_run"] = false
        return result
    }

    /// A group is visible when the device filter allows every member's accessory.
    /// Hidden groups are treated as absent by every group operation, so a filtered
    /// client can neither see nor rename, edit, or delete a group reaching past it.
    private func isGroupVisible(_ group: HMServiceGroup) -> Bool {
        group.services.allSatisfy { service in service.accessory.map { isAccessoryAllowed($0) } ?? false }
    }

    /// Finds a visible group by UUID, then by case-insensitive name. Two groups with
    /// the same name is an error listing their UUIDs, never a pick of one of them.
    private func findServiceGroup(_ id: String, in home: HMHome) throws -> HMServiceGroup {
        let visible = home.serviceGroups.filter { isGroupVisible($0) }
        func listing(_ groups: [HMServiceGroup]) -> String {
            groups.map { "  - \($0.name) (\($0.uniqueIdentifier.uuidString))" }.joined(separator: "\n")
        }
        if let group = visible.first(where: { $0.uniqueIdentifier.uuidString.localizedCaseInsensitiveCompare(id) == .orderedSame }) {
            return group
        }
        let named = visible.filter { $0.name.localizedCaseInsensitiveCompare(id) == .orderedSame }
        if named.count == 1 { return named[0] }
        if named.count > 1 {
            throw ControlError.ambiguousService(
                "\(named.count) groups in \(home.name) are named '\(id)'. Pass the group UUID:\n\(listing(named))"
            )
        }
        throw ControlError.invalidArgument(
            visible.isEmpty
                ? "no group '\(id)' in \(home.name), which has no groups"
                : "no group '\(id)' in \(home.name). Groups:\n\(listing(visible))"
        )
    }

    /// Resolves each member to exactly one groupable service. An accessory with
    /// several controllable services is an error listing them, never a guess.
    private func resolveGroupMembers(_ members: [String], homeID: String?) throws -> [HMService] {
        var services: [HMService] = []
        var seen = Swift.Set<UUID>()
        for member in members {
            guard !member.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ControlError.invalidArgument("group members can't be blank")
            }
            guard let target = try findServiceTarget(id: member, homeID: homeID),
                  isAccessoryAllowed(target.accessory)
            else {
                throw ControlError.accessoryNotFound(member)
            }
            let candidates = (target.service.map { [$0] } ?? target.accessory.services)
                .filter { AccessoryModel.groupKind(of: $0) != nil }
            let service = try selectService(
                on: target.accessory, from: candidates,
                purpose: "that can join a group (light, switch, outlet, fan, or window covering)",
                type: nil, name: nil, id: nil, index: nil,
                pickHint: Self.groupMemberPickHint
            )
            if seen.insert(service.uniqueIdentifier).inserted { services.append(service) }
        }
        return services
    }

    /// Resolves members to remove against the group's current members, not against
    /// what could join a group: an accessory with two groupable services, only one
    /// of them in the group, resolves to that one, and a member that wouldn't pass
    /// the add rules (added in the Home app, or with allow_mixed) is still removable
    /// by name. Members with no service in the group come back as `notMembers`.
    private func resolveMembersToRemove(
        _ members: [String], from group: HMServiceGroup, homeID: String?
    ) throws -> (services: [HMService], notMembers: [[String: Any]]) {
        let memberIDs = Swift.Set(group.services.map(\.uniqueIdentifier))
        var services: [HMService] = []
        var notMembers: [[String: Any]] = []
        var seen = Swift.Set<UUID>()
        for member in members {
            guard !member.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ControlError.invalidArgument("group members can't be blank")
            }
            guard let target = try findServiceTarget(id: member, homeID: homeID),
                  isAccessoryAllowed(target.accessory)
            else {
                throw ControlError.accessoryNotFound(member)
            }
            let inGroup = (target.service.map { [$0] } ?? target.accessory.services)
                .filter { memberIDs.contains($0.uniqueIdentifier) }
            if inGroup.isEmpty {
                var entry: [String: Any] = [
                    "member": member,
                    "accessory": target.accessory.name,
                    "accessory_id": target.accessory.uniqueIdentifier.uuidString,
                ]
                if let service = target.service { entry.merge(ServiceDescriptor(service).dictionary) { $1 } }
                notMembers.append(entry)
                continue
            }
            let service = try selectService(
                on: target.accessory, from: inGroup,
                purpose: "in group '\(group.name)'",
                type: nil, name: nil, id: nil, index: nil,
                pickHint: Self.groupMemberPickHint
            )
            if seen.insert(service.uniqueIdentifier).inserted { services.append(service) }
        }
        return (services, notMembers)
    }

    /// Group commands take a service UUID as the member, not the service_* selectors.
    private static let groupMemberPickHint = "Pass one of these service UUIDs (service_id) as the member instead"

    /// Rejects a blank group name, or one that matches another group in the home
    /// (case-insensitively, as lookups by name are). Groups the device filter hides
    /// count as clashes too, but the error never names them.
    private func requireAvailableGroupName(_ name: String, in home: HMHome, excluding current: HMServiceGroup? = nil) throws {
        let others = home.serviceGroups
            .filter { $0.uniqueIdentifier != current?.uniqueIdentifier }
            .map(\.name)
        if let problem = Self.groupNameProblem(name, existingNames: others) {
            throw ControlError.invalidArgument("\(problem) in \(home.name)")
        }
    }

    /// Why `name` can't be used for a group alongside `existingNames`, or nil if it
    /// can. The message repeats only the caller's own name, never an existing one.
    nonisolated static func groupNameProblem(_ name: String, existingNames: [String]) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "a group name can't be blank"
        }
        if existingNames.contains(where: { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
            return "the group name '\(name)' is already taken"
        }
        return nil
    }

    private func requireSingleKind(_ services: [HMService]) throws {
        let kinds = services.compactMap { AccessoryModel.groupKind(of: $0) }
        if let mixed = AccessoryModel.mixedKinds(kinds) {
            throw ControlError.invalidArgument(
                "members are of different kinds (\(mixed.joined(separator: ", "))); the Home app only groups one kind. Pass allow_mixed to group them anyway"
            )
        }
    }

    /// Applies one HomeKit mutation per service, reporting how far it got if HomeKit
    /// rejects one, so a partial change is never reported as nothing or everything.
    private func applyToGroup(
        _ group: HMServiceGroup,
        services: [HMService],
        verb: String,
        _ mutate: @escaping (HMService, @escaping @Sendable (Error?) -> Void) -> Void
    ) async throws {
        for (done, service) in services.enumerated() {
            do {
                try await homeKitAsync { mutate(service, $0) }
            } catch {
                throw ControlError.writeFailed(
                    "HomeKit rejected '\(service.name)' on '\(service.accessory?.name ?? "?")' (\(error.localizedDescription)) after \(done) of \(services.count) \(verb) operation(s) on group '\(group.name)'"
                )
            }
        }
    }

    private func serviceGroupDictionary(_ group: HMServiceGroup) -> [String: Any] {
        [
            "id": group.uniqueIdentifier.uuidString,
            "name": group.name,
            "services": group.services.map { groupMemberDictionary($0) },
        ]
    }

    private func groupMemberDictionary(_ service: HMService) -> [String: Any] {
        var dict = ServiceDescriptor(service).dictionary
        if let accessory = service.accessory {
            dict["accessory"] = accessory.name
            dict["accessory_id"] = accessory.uniqueIdentifier.uuidString
            if let room = accessory.room?.name { dict["room"] = room }
        }
        if let kind = AccessoryModel.groupKind(of: service) { dict["kind"] = kind }
        return dict
    }

    // MARK: - Room Management

    func createRoom(
        name: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.createRoom(name: name, dryRun: dryRun) }
        let home = try resolveHome(homeID: homeID)

        if dryRun {
            return ["dry_run": true, "name": name, "home": home.name] as [String: Any]
        }

        let room = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMRoom, Error>) in
            home.addRoom(withName: name) { room, error in
                if let error { continuation.resume(throwing: error) }
                else if let room { continuation.resume(returning: room) }
                else { continuation.resume(throwing: ControlError.writeFailed("Failed to create room")) }
            }
        }

        AppLogger.homekit.info("[\(home.name)] Created room: \(name)")
        return ["name": room.name, "id": room.uniqueIdentifier.uuidString, "home": home.name, "dry_run": false] as [String: Any]
    }

    func renameRoom(
        roomID: String,
        newName: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = DemoFixtures.renameRoom(id: roomID, newName: newName, dryRun: dryRun) else {
                throw ControlError.roomNotFound(roomID)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        guard let room = findRoom(id: roomID, in: home) else {
            throw ControlError.roomNotFound(roomID)
        }

        let oldName = room.name
        if dryRun {
            return ["dry_run": true, "old_name": oldName, "new_name": newName, "home": home.name] as [String: Any]
        }

        try await homeKitAsync { room.updateName(newName, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] Renamed room '\(oldName)' → '\(newName)'")
        return ["old_name": oldName, "new_name": newName, "id": room.uniqueIdentifier.uuidString, "home": home.name, "dry_run": false] as [String: Any]
    }

    func removeRoom(
        roomID: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = DemoFixtures.removeRoom(id: roomID, dryRun: dryRun) else {
                throw ControlError.roomNotFound(roomID)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        guard let room = findRoom(id: roomID, in: home) else {
            throw ControlError.roomNotFound(roomID)
        }

        let roomName = room.name
        let accessoryCount = room.accessories.count
        if dryRun {
            return ["dry_run": true, "name": roomName, "accessory_count": accessoryCount, "home": home.name] as [String: Any]
        }

        try await homeKitAsync { home.removeRoom(room, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] Removed room: \(roomName) (\(accessoryCount) accessories)")
        return ["name": roomName, "accessory_count": accessoryCount, "home": home.name, "dry_run": false] as [String: Any]
    }

    // MARK: - Accessory Removal

    func removeAccessory(
        id: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = DemoFixtures.removeAccessory(id: id, dryRun: dryRun) else {
                throw ControlError.accessoryNotFound(id)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        guard let accessory = try findAccessory(id: id, homeID: homeID) else {
            throw ControlError.accessoryNotFound(id)
        }

        let accessoryName = accessory.name
        let roomName = accessory.room?.name ?? "Default Room"
        if dryRun {
            return ["dry_run": true, "name": accessoryName, "room": roomName, "home": home.name] as [String: Any]
        }

        try await homeKitAsync { home.removeAccessory(accessory, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] Removed accessory: \(accessoryName) from \(roomName)")
        return ["name": accessoryName, "room": roomName, "home": home.name, "dry_run": false] as [String: Any]
    }

    // MARK: - Zone Management

    func createZone(
        name: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.createZone(name: name, dryRun: dryRun) }
        let home = try resolveHome(homeID: homeID)

        if dryRun {
            return ["dry_run": true, "name": name, "home": home.name] as [String: Any]
        }

        let zone = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMZone, Error>) in
            home.addZone(withName: name) { zone, error in
                if let error { continuation.resume(throwing: error) }
                else if let zone { continuation.resume(returning: zone) }
                else { continuation.resume(throwing: ControlError.writeFailed("Failed to create zone")) }
            }
        }

        AppLogger.homekit.info("[\(home.name)] Created zone: \(name)")
        return ["name": zone.name, "id": zone.uniqueIdentifier.uuidString, "home": home.name, "dry_run": false] as [String: Any]
    }

    func removeZone(
        zoneID: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = DemoFixtures.removeZone(id: zoneID, dryRun: dryRun) else {
                throw ControlError.zoneNotFound(zoneID)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        guard let zone = findZone(id: zoneID, in: home) else {
            throw ControlError.zoneNotFound(zoneID)
        }

        let zoneName = zone.name
        let roomCount = zone.rooms.count
        if dryRun {
            return ["dry_run": true, "name": zoneName, "room_count": roomCount, "home": home.name] as [String: Any]
        }

        try await homeKitAsync { home.removeZone(zone, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] Removed zone: \(zoneName) (\(roomCount) rooms)")
        return ["name": zoneName, "room_count": roomCount, "home": home.name, "dry_run": false] as [String: Any]
    }

    func addRoomToZone(
        roomID: String,
        zoneID: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            switch DemoFixtures.addRoomToZone(roomID: roomID, zoneID: zoneID, dryRun: dryRun) {
            case .ok(let result): return result
            case .roomNotFound: throw ControlError.roomNotFound(roomID)
            case .zoneNotFound: throw ControlError.zoneNotFound(zoneID)
            }
        }
        let home = try resolveHome(homeID: homeID)
        guard let room = findRoom(id: roomID, in: home) else {
            throw ControlError.roomNotFound(roomID)
        }
        guard let zone = findZone(id: zoneID, in: home) else {
            throw ControlError.zoneNotFound(zoneID)
        }

        if dryRun {
            return ["dry_run": true, "room": room.name, "zone": zone.name, "home": home.name] as [String: Any]
        }

        try await homeKitAsync { zone.addRoom(room, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] Added room '\(room.name)' to zone '\(zone.name)'")
        return ["room": room.name, "zone": zone.name, "home": home.name, "dry_run": false] as [String: Any]
    }

    func removeRoomFromZone(
        roomID: String,
        zoneID: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            switch DemoFixtures.removeRoomFromZone(roomID: roomID, zoneID: zoneID, dryRun: dryRun) {
            case .ok(let result): return result
            case .roomNotFound: throw ControlError.roomNotFound(roomID)
            case .zoneNotFound: throw ControlError.zoneNotFound(zoneID)
            }
        }
        let home = try resolveHome(homeID: homeID)
        guard let room = findRoom(id: roomID, in: home) else {
            throw ControlError.roomNotFound(roomID)
        }
        guard let zone = findZone(id: zoneID, in: home) else {
            throw ControlError.zoneNotFound(zoneID)
        }

        if dryRun {
            return ["dry_run": true, "room": room.name, "zone": zone.name, "home": home.name] as [String: Any]
        }

        try await homeKitAsync { zone.removeRoom(room, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] Removed room '\(room.name)' from zone '\(zone.name)'")
        return ["room": room.name, "zone": zone.name, "home": home.name, "dry_run": false] as [String: Any]
    }

    /// Render `TimeCondition`s back into the `HH:MM` / `sunrise±N` / `sunset±N` echo
    /// strings the create-automation response uses, split by relation. Shared by the
    /// real and demo create paths so both responses have the same shape.
    static func timeEchoes(_ timeConditions: [TimeCondition]) -> (after: [String], before: [String]) {
        return (
            timeConditions.filter { $0.relation == .after }.map(\.canonicalString),
            timeConditions.filter { $0.relation == .before }.map(\.canonicalString)
        )
    }

    // MARK: - Demo-mode helpers

    /// Map a numeric press type (0/1/2) to its human label, for demo automations.
    static func demoPressLabel(_ pressType: Int) -> String {
        switch pressType {
        case 1: return "double"
        case 2: return "long"
        default: return "single"
        }
    }

    // MARK: - Automations (HMEventTrigger)

    func listAutomations(homeID: String? = nil) async -> [[String: Any]] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.listAutomations() }
        let targetHomes = filteredHomes(homeID: homeID)
        var results: [[String: Any]] = []
        for home in targetHomes {
            // Iterate all triggers (event, timer, and any other HMTrigger subclass)
            // so HMTimerTrigger automations created via the iOS Home app are visible.
            for trigger in home.triggers {
                results.append(AccessoryModel.triggerSummary(trigger, homeName: home.name, home: home))
            }
        }
        return results
    }

    func getAutomation(id: String, homeID: String? = nil) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let detail = try DemoFixtures.getAutomation(id: id) else {
                throw ControlError.triggerNotFound(id)
            }
            return detail
        }
        let home = try resolveHome(homeID: homeID)
        let trigger = try resolveTrigger(id: id, in: home)
        if let event = trigger as? HMEventTrigger {
            return AccessoryModel.automationDetail(event, homeName: home.name, home: home)
        }
        if let timer = trigger as? HMTimerTrigger {
            return AccessoryModel.timerTriggerDetail(timer, homeName: home.name, home: home)
        }
        return AccessoryModel.triggerSummary(trigger, homeName: home.name, home: home)
    }

    func createAutomation(
        name: String,
        accessoryID: String,
        pressType: Int = 0,
        characteristic: String? = nil,
        triggerValue: String? = nil,
        thresholdMin: String? = nil,
        thresholdMax: String? = nil,
        sceneID: String? = nil,
        actions: [[String: String]]? = nil,
        serviceIndex: Int? = nil,
        weekdays: [Int] = [],
        conditions: [[String: String]] = [],
        timeConditions: [TimeCondition] = [],
        durationSeconds: Int? = nil,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        // Shape check before the demo branch so demo and live reject the same bad operators.
        try Self.validateConditionRowShapes(conditions)
        let wantsThreshold = try Self.validateTriggerRequest(
            characteristic: characteristic,
            triggerValue: triggerValue,
            thresholdMin: thresholdMin,
            thresholdMax: thresholdMax
        )
        if Self.isDemoMode {
            let weekdaysAutoFilled = !timeConditions.isEmpty && weekdays.isEmpty
            let effectiveWeekdays = weekdaysAutoFilled ? [1, 2, 3, 4, 5, 6, 7] : weekdays
            let echoes = Self.timeEchoes(timeConditions)
            let isButton = characteristic == nil
            // Demo accessories carry no characteristic metadata, so only the numeric and
            // ordering rules run here; the live path adds the metadata domain checks below.
            // The parsed bounds are what gets echoed: the live path reports the value it
            // wrote, so demo must not report the raw text and disagree on `1e1` or ` 20 `.
            var demoMin = thresholdMin
            var demoMax = thresholdMax
            if wantsThreshold {
                let normalized = try Self.demoThresholdBounds(
                    min: thresholdMin, max: thresholdMax, label: characteristic ?? "threshold"
                )
                demoMin = normalized.min
                demoMax = normalized.max
            }
            guard let result = DemoFixtures.createAutomation(
                name: name,
                accessoryID: accessoryID,
                triggerType: Self.demoTriggerTypeName(isButton: isButton, wantsThreshold: wantsThreshold),
                pressType: isButton ? Self.demoPressLabel(pressType) : nil,
                serviceIndex: serviceIndex,
                characteristic: characteristic,
                triggerValue: triggerValue,
                thresholdMin: demoMin,
                thresholdMax: demoMax,
                sceneName: sceneID,
                actions: actions,
                conditions: Self.normalizedConditionRows(conditions),
                timeAfter: echoes.after,
                timeBefore: echoes.before,
                weekdays: effectiveWeekdays,
                weekdaysAutoFilled: weekdaysAutoFilled,
                durationSeconds: durationSeconds,
                dryRun: dryRun
            ) else {
                throw ControlError.accessoryNotFound(accessoryID)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)

        guard let accessory = try findAccessory(id: accessoryID, homeID: homeID) else {
            throw ControlError.accessoryNotFound(accessoryID)
        }

        // Resolve & validate condition predicates up-front so we fail before mutating HomeKit.
        // Shared with `createTimeAutomation` via `resolveConditions(_:in:)`.
        let (resolvedConditions, conditionWarnings) = try resolveConditions(conditions, in: home)
        // Ambiguous-service warnings from condition and action rows (#87), echoed on
        // both the dry-run and the success response.
        var rowWarnings = conditionWarnings

        // iOS 15+ marks time-conditional automations without weekday gating as "unreliable".
        // Auto-fill all 7 days when --time-after / --time-before is set but --days is not,
        // so the automation actually fires. Surface this via `weekdays_auto_filled` so the
        // CLI/MCP caller knows we made a behavioural decision on their behalf.
        // See `createTimeAutomation`: it auto-fills whenever `weekdays` is empty, since
        // the trigger event is itself time-of-day. `createAutomation` only auto-fills
        // when explicit time conditions are present — the trigger event here is a
        // characteristic change, so without time predicates there's nothing for iOS
        // to gate on.
        let weekdaysAutoFilled = !timeConditions.isEmpty && weekdays.isEmpty
        let effectiveWeekdays: [Int] = weekdaysAutoFilled ? [1, 2, 3, 4, 5, 6, 7] : weekdays

        // Echo conditions / time conditions back to the caller in a stable, structured shape.
        // Always set when input was provided so dry-run and success responses agree.
        let conditionsEcho: [[String: String]] = resolvedConditions.map {
            AccessoryModel.addingServiceSelector(to: [
                "accessory": $0.accessory.name,
                "accessory_id": $0.accessory.uniqueIdentifier.uuidString,
                "property": $0.property,
                "value": $0.rawValue,
                "operator": $0.comparison.apiValue,
            ], for: $0.characteristic)
        }
        let (timeAfterEcho, timeBeforeEcho) = Self.timeEchoes(timeConditions)
        // Closure used by both dry-run and success paths to attach predicate-related fields.
        // Keeping the shape identical between paths means callers/tests don't need to special-case.
        let attachPredicateFields: ([String: Any]) -> [String: Any] = { existing in
            var r = existing
            if !effectiveWeekdays.isEmpty { r["weekdays"] = effectiveWeekdays }
            if weekdaysAutoFilled { r["weekdays_auto_filled"] = true }
            if !conditionsEcho.isEmpty { r["conditions"] = conditionsEcho }
            if !timeAfterEcho.isEmpty { r["time_after"] = timeAfterEcho }
            if !timeBeforeEcho.isEmpty { r["time_before"] = timeBeforeEcho }
            r["time_window"] = TimeCondition.overnightSummary(timeConditions)
            if !rowWarnings.isEmpty { r["warnings"] = rowWarnings }
            return r
        }

        // Resolve the trigger event before any HomeKit mutation: a rejected bound or an
        // undecodable equality value must fail here, and the dry-run and success
        // responses must describe the same event either way.
        let triggerChar: HMCharacteristic
        let triggerSpec: TriggerEventSpec
        let isButtonTrigger: Bool
        let triggerTypeName: String
        let triggerLabel: String

        if let characteristic {
            // Generic characteristic trigger (motion, contact, occupancy, lux, …)
            triggerChar = try findTriggerCharacteristic(on: accessory, characteristicName: characteristic)
            if wantsThreshold {
                // An equality event on a continuous sensor only fires when the sensor reports
                // that exact number, which it effectively never does. Ordered triggers are
                // HMCharacteristicThresholdRangeEvent, inclusive on each bound it carries.
                let bounds = try Self.thresholdBounds(
                    min: thresholdMin,
                    max: thresholdMax,
                    format: triggerChar.metadata?.format,
                    minimum: triggerChar.metadata?.minimumValue,
                    maximum: triggerChar.metadata?.maximumValue,
                    valid: triggerChar.metadata?.validValues,
                    supportsEventNotification: triggerChar.properties.contains(HMCharacteristicPropertySupportsEventNotification),
                    label: "\(accessory.name).\(characteristic)"
                )
                let range: HMNumberRange
                switch (bounds.min, bounds.max) {
                case let (min?, max?): range = HMNumberRange(minValue: min, maxValue: max)
                case let (min?, nil): range = HMNumberRange(minValue: min)
                case let (nil, max?): range = HMNumberRange(maxValue: max)
                // Unreachable: AutomationThreshold refuses a call with no bound at all.
                case (nil, nil): throw AutomationThreshold.Failure.missingBound
                }
                triggerSpec = .threshold(range)
                triggerLabel = AutomationThreshold.describe(
                    min: bounds.min.map { CharacteristicMapper.formatValue($0, for: triggerChar.characteristicType) },
                    max: bounds.max.map { CharacteristicMapper.formatValue($0, for: triggerChar.characteristicType) },
                    characteristic: characteristic
                )
            } else {
                guard let triggerValue else {
                    throw ControlError.writeFailed("'trigger_value' must be provided as a string when 'characteristic' is specified")
                }
                guard let parsed = CharacteristicMapper.parseValue(triggerValue, for: triggerChar),
                      let nsCopying = (parsed as AnyObject) as? NSCopying else {
                    throw ControlError.writeFailed("Cannot parse trigger value '\(triggerValue)' for characteristic '\(characteristic)'")
                }
                triggerSpec = .equality(nsCopying)
                let formattedValue = CharacteristicMapper.formatValue(parsed, for: triggerChar.characteristicType)
                triggerLabel = "\(characteristic) = \(formattedValue)"
            }
            isButtonTrigger = false
            triggerTypeName = wantsThreshold ? "threshold" : "characteristic"
        } else {
            // Button press trigger (existing path)
            triggerChar = try findInputEventCharacteristic(on: accessory, serviceIndex: serviceIndex)
            triggerSpec = .equality(NSNumber(value: pressType) as NSCopying)
            isButtonTrigger = true
            triggerTypeName = "button"
            triggerLabel = AccessoryModel.pressTypeName(pressType)
        }

        // One trigger echo for both dry-run paths and the success path, so a caller sees the
        // same fields whichever way the request ended.
        let triggerEcho: [String: Any]
        switch triggerSpec {
        case let .threshold(range):
            var echo: [String: Any] = ["characteristic": characteristic ?? ""]
            // Native units, normalized to the stored number via `AutomationThreshold.text`:
            // `1e1` reports "10", and a float reports its shortest single-precision text.
            // `CharacteristicMapper.formatValue` is a *display* renderer — it converts
            // temperatures and appends a unit suffix — so using it here would hand an MCP
            // caller "68°F" where every documented bound is a number.
            let format = triggerChar.metadata?.format
            if let min = range.minValue {
                echo["threshold_min"] = AutomationThreshold.text(min, format: format)
            }
            if let max = range.maxValue {
                echo["threshold_max"] = AutomationThreshold.text(max, format: format)
            }
            triggerEcho = echo
        case .equality:
            if isButtonTrigger {
                var echo: [String: Any] = ["press_type": triggerLabel]
                if let serviceIndex { echo["service_index"] = serviceIndex }
                triggerEcho = echo
            } else {
                triggerEcho = [
                    "characteristic": characteristic ?? "",
                    "trigger_value": triggerValue ?? "",
                ]
            }
        }

        // Resolve the action set: either find an existing scene or create an inline one.
        let actionSet: HMActionSet
        let isInlineActionSet: Bool

        if let actions, !actions.isEmpty {
            // Create an inline action set (like the Home app does for non-scene automations)
            let (resolvedActions, actionWarnings) = try resolveActions(actions, in: home)
            rowWarnings += actionWarnings

            if dryRun {
                var result: [String: Any] = [
                    "dry_run": true,
                    "inline_actions": true,
                    "name": name,
                    "home": home.name,
                    "accessory": accessory.name,
                    "trigger_type": triggerTypeName,
                    "action_count": resolvedActions.count,
                    "actions": resolvedActions.map { action in
                        AccessoryModel.addingServiceSelector(to: [
                            "accessory": action.accessory.name,
                            "characteristic": CharacteristicMapper.name(for: action.characteristic.characteristicType),
                            "value": "\(action.value)",
                        ], for: action.characteristic)
                    },
                ]
                result.merge(triggerEcho) { _, new in new }
                if let durationSeconds { result["duration_seconds"] = durationSeconds }
                return attachPredicateFields(result)
            }

            // Inline action sets are always visible in the Home app's Scenes list —
            // Apple's private SPI (`com.apple.homekit.private-spi-access`) is
            // required to create trigger-owned (hidden) action sets, and is not
            // available to third-party apps. See docs/PRIVATE_API.md.
            let inlineSetName = name
            let newActionSet = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMActionSet, Error>) in
                home.addActionSet(withName: inlineSetName) { actionSet, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let actionSet { continuation.resume(returning: actionSet) }
                    else { continuation.resume(throwing: ControlError.writeFailed("Failed to create action set")) }
                }
            }

            do {
                for resolved in resolvedActions {
                    let writeAction = HMCharacteristicWriteAction(
                        characteristic: resolved.characteristic,
                        targetValue: resolved.value as! NSCopying & NSObjectProtocol
                    )
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        newActionSet.addAction(writeAction) { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                }
            } catch {
                // Cleanup on partial-add failure: the action set already lives in
                // `home.actionSets` from `addActionSet`, but the trigger hasn't been
                // created yet, so a leaked orphan scene tile would persist in the
                // Home app. Remove it before rethrowing.
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    home.removeActionSet(newActionSet) { err in
                        if let err { continuation.resume(throwing: err) }
                        else { continuation.resume() }
                    }
                }
                throw error
            }

            actionSet = newActionSet
            isInlineActionSet = true
        } else if let sceneID {
            // Find an existing scene by UUID-then-name
            guard let existingSet = home.actionSets.first(where: { $0.uniqueIdentifier.uuidString == sceneID })
                    ?? home.actionSets.first(where: { $0.name.localizedCaseInsensitiveCompare(sceneID) == .orderedSame })
            else {
                throw ControlError.sceneNotFound(sceneID)
            }

            if dryRun {
                var result: [String: Any] = [
                    "dry_run": true,
                    "name": name,
                    "home": home.name,
                    "accessory": accessory.name,
                    "trigger_type": triggerTypeName,
                    "scene": existingSet.name,
                ]
                result.merge(triggerEcho) { _, new in new }
                if let durationSeconds { result["duration_seconds"] = durationSeconds }
                return attachPredicateFields(result)
            }

            actionSet = existingSet
            isInlineActionSet = false
        } else {
            throw ControlError.writeFailed("Either 'scene_id' or 'actions' must be provided")
        }

        // Build the complete trigger before adding it to the home. HomeKit exposes
        // weekdays through `recurrences`; encoding them as an OR predicate and then
        // mutating the persisted trigger via `updatePredicate` is rejected by some
        // HomeKit runtimes when combined with significant-time predicates.
        let event: HMEvent
        switch triggerSpec {
        case let .equality(value):
            event = HMCharacteristicEvent(characteristic: triggerChar, triggerValue: value)
        case let .threshold(range):
            event = HMCharacteristicThresholdRangeEvent(characteristic: triggerChar, thresholdRange: range)
        }
        let triggerPredicate = buildCombinedPredicate(
            existing: nil,
            resolvedConditions: resolvedConditions,
            timeConditions: timeConditions
        )
        let triggerRecurrences = weekdayRecurrences(effectiveWeekdays)
        let trigger = HMEventTrigger(
            name: name,
            events: [event],
            end: nil,
            recurrences: triggerRecurrences,
            predicate: triggerPredicate
        )

        // Step 1: Add trigger to home. On failure, clean up the inline action set
        // (which already lives in `home.actionSets` from `addActionSet`) so a
        // failed addTrigger doesn't leave an orphan scene tile in the Home app.
        // Mirrors the cleanup shape used in `createTimeAutomation`'s Step 1 — fulfils
        // the PR #59 follow-up to audit `createAutomation`'s failure paths for
        // orphan-action-set leaks.
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                home.addTrigger(trigger) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        } catch {
            if isInlineActionSet {
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    home.removeActionSet(actionSet) { err in
                        if let err { continuation.resume(throwing: err) }
                        else { continuation.resume() }
                    }
                }
            }
            throw error
        }

        // Step 1b: Attach an HMDurationEvent end-event so HomeKit reverts the
        // trigger's actions after N seconds (e.g. motion-triggered light auto-off).
        if let durationSeconds {
            do {
                try await applyDuration(seconds: durationSeconds, to: trigger)
            } catch {
                await cleanupOrphans(trigger: trigger, isInlineActionSet: isInlineActionSet, actionSet: actionSet, in: home)
                throw error
            }
        }

        // Step 2: Link the action set
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                trigger.addActionSet(actionSet) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        } catch {
            await cleanupOrphans(trigger: trigger, isInlineActionSet: isInlineActionSet, actionSet: actionSet, in: home)
            throw error
        }

        // Step 3: Enable the trigger
        do {
            try await homeKitAsync { trigger.enable(true, completionHandler: $0) }
        } catch {
            await cleanupOrphans(trigger: trigger, isInlineActionSet: isInlineActionSet, actionSet: actionSet, in: home)
            throw error
        }

        let actionLabel = isInlineActionSet ? "\(actionSet.actions.count) inline action(s)" : actionSet.name
        AppLogger.homekit.info("[\(home.name)] Created automation '\(name)': \(accessory.name) \(triggerLabel) → \(actionLabel)")
        var result: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": name,
            "home": home.name,
            "accessory": accessory.name,
            "trigger_type": triggerTypeName,
            "enabled": true,
            "dry_run": false,
            "action_count": actionSet.actions.count,
        ]
        result.merge(triggerEcho) { _, new in new }
        if isInlineActionSet {
            result["inline_actions"] = true
        } else {
            result["scene"] = actionSet.name
        }
        if let durationSeconds {
            result["duration_seconds"] = durationSeconds
        }
        return Self.verifiedCreatedWindow(attachPredicateFields(result), planned: triggerPredicate, trigger: trigger, home: home)
    }

    /// Create a time-of-day automation: `HMCalendarEvent` (HH:MM) or
    /// `HMSignificantTimeEvent` (sunrise/sunset, optionally offset) as the trigger
    /// event, with the same predicate-flag vocabulary as `createAutomation`
    /// (`weekdays` / `conditions` / `timeConditionsAfter` / `timeConditionsBefore` /
    /// `durationSeconds`) ANDed into the trigger's predicate.
    ///
    /// The time-of-day spec is itself the trigger *event*, not a predicate. Adding
    /// a `--time-after sunset-30` flag to a `06:30` clock automation means "fire at
    /// 06:30 AND only when it's already past 30 minutes before sunset" — useful for
    /// e.g. a coffee-maker automation that should skip the wake-up step in summer
    /// when the user is already up.
    ///
    /// Auto-fills `weekdays = [1...7]` (every day) when omitted, since the
    /// trigger event itself is time-of-day and iOS 15+ marks time-conditional
    /// automations without weekday gating as "unreliable". This is stricter
    /// than `createAutomation`, which only auto-fills when explicit time
    /// conditions (`--time-after`/`--time-before`) are present. See the
    /// inline rationale near the `effectiveWeekdays` definition.
    func createTimeAutomation(
        name: String,
        time: String,
        weekdays: [Int] = [],
        conditions: [[String: String]] = [],
        timeConditions: [TimeCondition] = [],
        durationSeconds: Int? = nil,
        sceneID: String? = nil,
        actions: [[String: String]]? = nil,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        try Self.validateConditionRowShapes(conditions)
        if Self.isDemoMode {
            let weekdaysAutoFilled = weekdays.isEmpty
            let effectiveWeekdays = weekdaysAutoFilled ? [1, 2, 3, 4, 5, 6, 7] : weekdays
            let echoes = Self.timeEchoes(timeConditions)
            return DemoFixtures.createTimeAutomation(
                name: name,
                time: time,
                sceneName: sceneID,
                actions: actions,
                conditions: Self.normalizedConditionRows(conditions),
                timeAfter: echoes.after,
                timeBefore: echoes.before,
                weekdays: effectiveWeekdays,
                weekdaysAutoFilled: weekdaysAutoFilled,
                durationSeconds: durationSeconds,
                dryRun: dryRun
            )
        }
        let home = try resolveHome(homeID: homeID)

        // Parse the trigger time-of-day spec. Maps the strict-string ParseError
        // surface to ControlError so direct-socket callers get a precise message.
        let timeSpec: TimeSpec
        do {
            timeSpec = try TimeSpec.parse(time)
        } catch let err as TimeSpec.ParseError {
            throw ControlError.invalidArgument(err.message)
        }

        // Derive the read-side trigger_type tag to match what
        // `AccessoryModel.automationSummary` will render on subsequent list/get.
        let triggerTypeTag: String
        switch timeSpec {
        case .calendar: triggerTypeTag = "calendar"
        case .significantTime: triggerTypeTag = "significant_time"
        }

        // iOS 15+ marks time-conditional automations without weekday gating as
        // "unreliable", and that warning applies just as strongly when the
        // trigger event IS itself a time-of-day fire — the OS treats `endEvent`,
        // `recurrences`, and predicate-gated time windows the same way. Auto-fill
        // all 7 days when no `--days` was provided so the trigger actually fires.
        return try await createStandaloneEventAutomation(
            name: name,
            home: home,
            triggerEvent: timeSpec.makeEvent(),
            triggerFields: ["trigger_type": triggerTypeTag, "time": timeSpec.canonicalString],
            weekdays: weekdays,
            weekdaysAutoFilled: weekdays.isEmpty,
            conditions: conditions,
            timeConditions: timeConditions,
            durationSeconds: durationSeconds,
            sceneID: sceneID,
            actions: actions,
            dryRun: dryRun,
            logDescription: "time automation '\(name)': \(timeSpec.canonicalString)"
        )
    }

    /// Create a presence automation: an `HMPresenceEvent` ("when anyone arrives",
    /// "when the last person leaves", ...) as the trigger event, with the same
    /// action sources and predicate vocabulary as `createTimeAutomation`.
    ///
    /// Weekday auto-fill follows `createAutomation`, not `createTimeAutomation`:
    /// the trigger event is not time-of-day, so the gate is only auto-filled when
    /// explicit time conditions (`time_after` / `time_before`) are present.
    ///
    /// HomeKit evaluates presence on the home hub from the residents' devices, so
    /// the home needs location turned on. `PresenceSpec.describeTriggerError`
    /// turns the location and permission failures into actionable messages.
    func createPresenceAutomation(
        name: String,
        presence: PresenceSpec,
        weekdays: [Int] = [],
        conditions: [[String: String]] = [],
        timeConditions: [TimeCondition] = [],
        durationSeconds: Int? = nil,
        sceneID: String? = nil,
        actions: [[String: String]]? = nil,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        try Self.validateConditionRowShapes(conditions)
        let weekdaysAutoFilled = !timeConditions.isEmpty && weekdays.isEmpty
        if Self.isDemoMode {
            let echoes = Self.timeEchoes(timeConditions)
            return DemoFixtures.createPresenceAutomation(
                name: name,
                presence: presence,
                sceneName: sceneID,
                actions: actions,
                conditions: Self.normalizedConditionRows(conditions),
                timeAfter: echoes.after,
                timeBefore: echoes.before,
                weekdays: weekdaysAutoFilled ? [1, 2, 3, 4, 5, 6, 7] : weekdays,
                weekdaysAutoFilled: weekdaysAutoFilled,
                durationSeconds: durationSeconds,
                dryRun: dryRun
            )
        }
        let home = try resolveHome(homeID: homeID)
        return try await createStandaloneEventAutomation(
            name: name,
            home: home,
            triggerEvent: presence.makeEvent(),
            triggerFields: [
                "trigger_type": "presence",
                "presence_event": presence.event.rawValue,
                "presence_users": presence.users.rawValue,
                "event_summary": presence.summary,
            ],
            weekdays: weekdays,
            weekdaysAutoFilled: weekdaysAutoFilled,
            conditions: conditions,
            timeConditions: timeConditions,
            durationSeconds: durationSeconds,
            sceneID: sceneID,
            actions: actions,
            dryRun: dryRun,
            logDescription: "presence automation '\(name)': \(presence.summary)",
            mapTriggerError: PresenceSpec.describeTriggerError
        )
    }

    /// Shared tail of `createTimeAutomation` and `createPresenceAutomation`: both
    /// build a standalone `HMEventTrigger` around one non-accessory event (a time of
    /// day or a presence change) with the same action-source, predicate, weekday,
    /// duration and cleanup handling. `triggerFields` (trigger_type plus the
    /// event's own echo keys) are merged into the dry-run and success responses.
    /// `mapTriggerError` rewrites an `addTrigger` failure, e.g. into a presence
    /// specific location/authorization message.
    fileprivate func createStandaloneEventAutomation(
        name: String,
        home: HMHome,
        triggerEvent: HMEvent,
        triggerFields: [String: Any],
        weekdays: [Int],
        weekdaysAutoFilled: Bool,
        conditions: [[String: String]],
        timeConditions: [TimeCondition],
        durationSeconds: Int?,
        sceneID: String?,
        actions: [[String: String]]?,
        dryRun: Bool,
        logDescription: String,
        mapTriggerError: (Error) -> Error = { $0 }
    ) async throws -> [String: Any] {
        // Resolve conditions up-front (shared with createAutomation).
        let (resolvedConditions, conditionWarnings) = try resolveConditions(conditions, in: home)
        // Ambiguous-service warnings from condition and action rows (#87).
        var rowWarnings = conditionWarnings

        // The caller decides whether to auto-fill (see `createTimeAutomation` and
        // `createPresenceAutomation`); an auto-filled gate is all seven days.
        let effectiveWeekdays: [Int] = weekdaysAutoFilled ? [1, 2, 3, 4, 5, 6, 7] : weekdays

        // Echo conditions / time conditions back to the caller, identical shape to createAutomation.
        let conditionsEcho: [[String: String]] = resolvedConditions.map {
            AccessoryModel.addingServiceSelector(to: [
                "accessory": $0.accessory.name,
                "accessory_id": $0.accessory.uniqueIdentifier.uuidString,
                "property": $0.property,
                "value": $0.rawValue,
                "operator": $0.comparison.apiValue,
            ], for: $0.characteristic)
        }
        let (timeAfterEcho, timeBeforeEcho) = Self.timeEchoes(timeConditions)

        let attachPredicateFields: ([String: Any]) -> [String: Any] = { existing in
            var r = existing.merging(triggerFields) { current, _ in current }
            if !effectiveWeekdays.isEmpty { r["weekdays"] = effectiveWeekdays }
            if weekdaysAutoFilled { r["weekdays_auto_filled"] = true }
            if !conditionsEcho.isEmpty { r["conditions"] = conditionsEcho }
            if !timeAfterEcho.isEmpty { r["time_after"] = timeAfterEcho }
            if !timeBeforeEcho.isEmpty { r["time_before"] = timeBeforeEcho }
            r["time_window"] = TimeCondition.overnightSummary(timeConditions)
            if !rowWarnings.isEmpty { r["warnings"] = rowWarnings }
            return r
        }

        // Resolve the action set: existing scene or inline action set.
        let actionSet: HMActionSet
        let isInlineActionSet: Bool

        if let actions, !actions.isEmpty {
            let (resolvedActions, actionWarnings) = try resolveActions(actions, in: home)
            rowWarnings += actionWarnings

            if dryRun {
                var result: [String: Any] = [
                    "dry_run": true,
                    "inline_actions": true,
                    "name": name,
                    "home": home.name,
                    "action_count": resolvedActions.count,
                    "actions": resolvedActions.map { action in
                        AccessoryModel.addingServiceSelector(to: [
                            "accessory": action.accessory.name,
                            "characteristic": CharacteristicMapper.name(for: action.characteristic.characteristicType),
                            "value": "\(action.value)",
                        ], for: action.characteristic)
                    },
                ]
                if let durationSeconds { result["duration_seconds"] = durationSeconds }
                return attachPredicateFields(result)
            }

            let inlineSetName = name
            let newActionSet = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMActionSet, Error>) in
                home.addActionSet(withName: inlineSetName) { actionSet, error in
                    if let error { continuation.resume(throwing: error) }
                    else if let actionSet { continuation.resume(returning: actionSet) }
                    else { continuation.resume(throwing: ControlError.writeFailed("Failed to create action set")) }
                }
            }

            do {
                for resolved in resolvedActions {
                    let writeAction = HMCharacteristicWriteAction(
                        characteristic: resolved.characteristic,
                        targetValue: resolved.value as! NSCopying & NSObjectProtocol
                    )
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        newActionSet.addAction(writeAction) { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        }
                    }
                }
            } catch {
                // Cleanup on partial-add failure: the action set already lives in
                // `home.actionSets` from `addActionSet`, but the trigger hasn't been
                // created yet, so a leaked orphan scene tile would persist in the
                // Home app. Remove it before rethrowing.
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    home.removeActionSet(newActionSet) { err in
                        if let err { continuation.resume(throwing: err) }
                        else { continuation.resume() }
                    }
                }
                throw error
            }

            actionSet = newActionSet
            isInlineActionSet = true
        } else if let sceneID {
            guard let existingSet = home.actionSets.first(where: { $0.uniqueIdentifier.uuidString == sceneID })
                    ?? home.actionSets.first(where: { $0.name.localizedCaseInsensitiveCompare(sceneID) == .orderedSame })
            else {
                throw ControlError.sceneNotFound(sceneID)
            }

            if dryRun {
                var result: [String: Any] = [
                    "dry_run": true,
                    "name": name,
                    "home": home.name,
                    "scene": existingSet.name,
                ]
                if let durationSeconds { result["duration_seconds"] = durationSeconds }
                return attachPredicateFields(result)
            }

            actionSet = existingSet
            isInlineActionSet = false
        } else {
            throw ControlError.writeFailed("Either 'scene_id' or 'actions' must be provided")
        }

        // Build the complete trigger before adding it to the home. Weekday gates
        // belong in `recurrences`; the remaining conditions belong in `predicate`.
        let triggerPredicate = buildCombinedPredicate(
            existing: nil,
            resolvedConditions: resolvedConditions,
            timeConditions: timeConditions
        )
        let triggerRecurrences = weekdayRecurrences(effectiveWeekdays)
        let trigger = HMEventTrigger(
            name: name,
            events: [triggerEvent],
            end: nil,
            recurrences: triggerRecurrences,
            predicate: triggerPredicate
        )

        // Step 1: Add trigger to home. On failure, clean up the inline action set
        // (which already lives in `home.actionSets` from `addActionSet`).
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                home.addTrigger(trigger) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        } catch {
            if isInlineActionSet {
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    home.removeActionSet(actionSet) { err in
                        if let err { continuation.resume(throwing: err) }
                        else { continuation.resume() }
                    }
                }
            }
            throw mapTriggerError(error)
        }

        // Step 1b: optional HMDurationEvent.
        if let durationSeconds {
            do {
                try await applyDuration(seconds: durationSeconds, to: trigger)
            } catch {
                await cleanupOrphans(trigger: trigger, isInlineActionSet: isInlineActionSet, actionSet: actionSet, in: home)
                throw error
            }
        }

        // Step 2: Link the action set.
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                trigger.addActionSet(actionSet) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        } catch {
            await cleanupOrphans(trigger: trigger, isInlineActionSet: isInlineActionSet, actionSet: actionSet, in: home)
            throw error
        }

        // Step 3: Enable the trigger.
        do {
            try await homeKitAsync { trigger.enable(true, completionHandler: $0) }
        } catch {
            await cleanupOrphans(trigger: trigger, isInlineActionSet: isInlineActionSet, actionSet: actionSet, in: home)
            throw error
        }

        let actionLabel = isInlineActionSet ? "\(actionSet.actions.count) inline action(s)" : actionSet.name
        AppLogger.homekit.info("[\(home.name)] Created \(logDescription) → \(actionLabel)")
        var result: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": name,
            "home": home.name,
            "enabled": true,
            "dry_run": false,
            "action_count": actionSet.actions.count,
        ]
        if isInlineActionSet {
            result["inline_actions"] = true
        } else {
            result["scene"] = actionSet.name
        }
        if let durationSeconds {
            result["duration_seconds"] = durationSeconds
        }
        return Self.verifiedCreatedWindow(attachPredicateFields(result), planned: triggerPredicate, trigger: trigger, home: home)
    }

    /// Only the new overnight window requires an explicit readback here;
    /// other create response fields keep their existing shape.
    private static func verifiedCreatedWindow(
        _ response: [String: Any], planned: NSPredicate?, trigger: HMEventTrigger, home: HMHome
    ) -> [String: Any] {
        guard let window = response["time_window"] else { return response }
        var result = response
        let expected = AccessoryModel.topLevelConjuncts(planned).compactMap(AccessoryModel.overnightWindow)
        let current = home.triggers.first(where: { $0.uniqueIdentifier == trigger.uniqueIdentifier }) as? HMEventTrigger
        let observed = AccessoryModel.topLevelConjuncts(current?.predicate).compactMap(AccessoryModel.overnightWindow)
        result["planned_time_window"] = window
        let observedPredicate = current?.predicate
        result["time_window"] = observedPredicate.flatMap { predicate in
            AccessoryModel.extractConditions(predicate, in: home).first { $0["type"] as? String == "time_window" }
        }
        let verified = !expected.isEmpty && expected == observed
        result["time_window_verified"] = verified
        if !verified {
            let prior = result["warnings"] as? [String] ?? []
            result["warnings"] = prior + ["The automation was created but its overnight window could not be verified; inspect it before retrying."]
        }
        return result
    }

    /// Add an HMDurationEvent to the trigger's `endEvents` so HomeKit reverts
    /// any characteristics turned on by the trigger after the given duration.
    /// Used by `--duration N` on `automations create` / `create-time` to implement
    /// auto-off for motion-triggered lights and similar patterns.
    private func applyDuration(seconds: Int, to trigger: HMEventTrigger) async throws {
        let durationEvent = HMDurationEvent(duration: TimeInterval(seconds))
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            trigger.updateEndEvents([durationEvent]) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    /// Resolve raw `--condition` rows against the home's accessories + characteristics.
    /// Fails before any HomeKit mutation if any condition is malformed, references an
    /// unknown accessory/characteristic, or has an unparseable value. Shared by
    /// `createAutomation` and `createTimeAutomation`.
    fileprivate func resolveConditions(
        _ conditions: [[String: String]], in home: HMHome
    ) throws -> (conditions: [ResolvedCondition], warnings: [String]) {
        var resolved: [ResolvedCondition] = []
        var warnings: [String] = []
        for (offset, cond) in conditions.enumerated() {
            // Trim and reject whitespace-only values for the same reasons
            // `addAutomationCondition` does — a `"   "` accessory string would
            // pass the bare `.isEmpty` check but fail accessory lookup with a
            // less helpful error. Keeping symmetry with add-condition's
            // discipline so the same input fails the same way at every entry
            // point. (Tightens behavior of PR #56's existing parser.)
            let condAccessoryID = (cond["accessory"] ?? "").trimmingCharacters(in: .whitespaces)
            let condProperty = (cond["property"] ?? cond["characteristic"] ?? "").trimmingCharacters(in: .whitespaces)
            var condValueStr = (cond["value"] ?? "").trimmingCharacters(in: .whitespaces)
            guard !condAccessoryID.isEmpty, !condProperty.isEmpty, !condValueStr.isEmpty else {
                throw ControlError.invalidArgument("Condition must have non-empty 'accessory', 'property', and 'value' keys")
            }
            // Defense-in-depth against a whitespace-only `room` slipping past the
            // socket parser. Silently dropping such a value via `trim-then-nil`
            // would widen the lookup to all rooms and could bind the condition to
            // the wrong same-named accessory in homes with duplicates. Fail loud
            // instead. (The socket parser `parseAccessoryRowsArg` is the primary
            // gate; this guards any other entry point that might construct
            // condition dicts directly.)
            let condRoom: String?
            if let raw = cond["room"] {
                let t = raw.trimmingCharacters(in: .whitespaces)
                guard !t.isEmpty else {
                    throw ControlError.invalidArgument("Condition 'room' must be non-empty when provided")
                }
                condRoom = t
            } else {
                condRoom = nil
            }
            let condAccessory: HMAccessory
            if let found = home.accessories.first(where: { $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(condAccessoryID) == .orderedSame }) {
                condAccessory = found
            } else if let found = try findAccessoryByName(condAccessoryID, room: condRoom, in: home) {
                condAccessory = found
            } else {
                throw ControlError.accessoryNotFound(condAccessoryID)
            }
            // Same visibility rule as action rows: a filtered-out accessory is
            // reported as not found rather than bound into the predicate.
            guard isAccessoryAllowed(condAccessory) else {
                throw ControlError.accessoryNotFound(condAccessoryID)
            }
            guard let (condChar, warning) = try resolveRowCharacteristic(
                property: condProperty, on: condAccessory, row: cond, rowLabel: "Condition \(offset + 1)"
            ) else {
                throw ControlError.invalidArgument("Characteristic '\(condProperty)' not found on '\(condAccessory.name)' for --condition")
            }
            if let warning { warnings.append(warning) }

            // Comparison + bare value, decided by the one shared precedence rule: a
            // named operator wins, a symbol prefix applies only when no operator was
            // named, and naming one plus leaving a prefix is an error rather than a
            // guess. Absent both, equality — unchanged for every pre-existing row.
            let comparison: ConditionComparison
            switch ConditionComparison.resolve(explicitOperator: cond["operator"], value: condValueStr) {
            case let .ok(resolvedComparison, resolvedValue):
                comparison = resolvedComparison
                condValueStr = resolvedValue
            case let .unknownOperator(operatorText):
                throw ControlError.invalidArgument(
                    "Unknown condition operator '\(operatorText)'. Allowed: "
                        + ConditionComparison.allowedOperatorsDescription + "."
                )
            case let .conflict(comparison, conflictValue):
                throw ControlError.invalidArgument(
                    "Condition for '\(condProperty)' names operator '\(comparison.apiValue)' but its value "
                        + "'\(conflictValue)' also starts with a comparison; pass the bare value (for example '30')."
                )
            }
            guard !condValueStr.isEmpty else {
                throw ControlError.invalidArgument(
                    "Condition for '\(condProperty)' has operator '\(comparison.apiValue)' but no value"
                )
            }

            guard let parsed = parseConditionValue(
                condValueStr, property: condProperty, characteristic: condChar, comparison: comparison
            ) else {
                throw ControlError.invalidArgument("Cannot parse condition value '\(condValueStr)' for '\(condProperty)'")
            }
            try Self.validateConditionOperand(
                comparison, parsed: parsed, property: condProperty, characteristic: condChar)
            resolved.append(ResolvedCondition(
                accessory: condAccessory,
                characteristic: condChar,
                property: condProperty,
                value: parsed,
                rawValue: condValueStr,
                comparison: comparison
            ))
        }
        return (resolved, warnings)
    }

    /// Convert an explicit weekday restriction to HomeKit recurrences. An empty
    /// list means every day, which HomeKit represents with nil recurrences.
    ///
    /// Do NOT collapse an all-seven-weekdays list to nil: `createAutomation` and
    /// `createTimeAutomation` deliberately auto-fill `[1...7]` when time
    /// conditions are present without explicit `--days`, because iOS 15+ marks
    /// time-conditional automations without a weekday gate as "unreliable" and
    /// silently declines to fire them. That workaround only holds if the gate
    /// is actually persisted on the trigger — collapsing all-seven back to nil
    /// here would revert the auto-fill and re-introduce the reliability bug.
    /// See the `weekdaysAutoFilled` sites for the reasoning.
    fileprivate func weekdayRecurrences(_ weekdays: [Int]) -> [DateComponents]? {
        let uniqueWeekdays = Array(Set(weekdays)).sorted()
        guard !uniqueWeekdays.isEmpty else { return nil }
        return uniqueWeekdays.map { weekday in
            var components = DateComponents()
            components.weekday = weekday
            return components
        }
    }

    /// Build the AND-combined trigger predicate from characteristic conditions
    /// and time conditions (clock times and sun-relative events).
    ///
    /// Returns nil if all inputs are empty.
    /// Returns the single subpredicate directly if only one is present, or an
    /// `NSCompoundPredicate(andPredicateWithSubpredicates:)` otherwise.
    fileprivate func buildCombinedPredicate(
        existing: NSPredicate?,
        resolvedConditions: [ResolvedCondition],
        timeConditions: [TimeCondition]
    ) -> NSPredicate? {
        var subpredicates: [NSPredicate] = []
        if let existing { subpredicates.append(existing) }
        for cond in resolvedConditions {
            subpredicates.append(
                HMEventTrigger.predicateForEvaluatingTrigger(
                    cond.characteristic,
                    relatedBy: cond.comparison.nsOperator,
                    toValue: cond.value
                )
            )
        }
        subpredicates += TimeCondition.predicates(timeConditions)
        if subpredicates.isEmpty { return nil }
        if subpredicates.count == 1 { return subpredicates[0] }
        return NSCompoundPredicate(andPredicateWithSubpredicates: subpredicates)
    }

    /// Tear down an orphan trigger (and inline action set if we created one)
    /// after a failed step in `createAutomation` / `createTimeAutomation`.
    /// Swallows individual removal errors with `try?` so the caller's original
    /// error is the one that surfaces. Mirrors the cleanup pattern from the
    /// `e6ffa1b` Step 1b hardening (PR #59) — the action set exists in
    /// `home.actionSets` from `addActionSet` regardless of whether it's been
    /// linked to the trigger.
    ///
    /// Order matters: remove the trigger FIRST, then the action set. In Step 2/3
    /// failure paths the action set is already linked to the trigger when cleanup
    /// runs; HomeKit may reject `removeActionSet` on a linked action set, and
    /// because the error is swallowed by `try?` the action set would silently
    /// persist in `home.actionSets`. Removing the trigger first unlinks any
    /// referenced action sets, so the subsequent `removeActionSet` operates on
    /// a true orphan and succeeds.
    fileprivate func cleanupOrphans(
        trigger: HMEventTrigger,
        isInlineActionSet: Bool,
        actionSet: HMActionSet,
        in home: HMHome
    ) async {
        try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            home.removeTrigger(trigger) { err in
                if let err { continuation.resume(throwing: err) }
                else { continuation.resume() }
            }
        }
        if isInlineActionSet {
            try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                home.removeActionSet(actionSet) { err in
                    if let err { continuation.resume(throwing: err) }
                    else { continuation.resume() }
                }
            }
        }
    }

    /// Resolve action definitions to HomeKit accessory/characteristic/value tuples.
    /// The `accessory` field accepts UUIDs (preferred) or names.
    private func resolveActions(
        _ actions: [[String: String]],
        in home: HMHome,
        sceneName: String? = nil,
        existingValues: [UUID: NSCopying] = [:]
    ) throws -> (actions: [(accessory: HMAccessory, characteristic: HMCharacteristic, value: Any)], warnings: [String]) {
        var resolved: [(accessory: HMAccessory, characteristic: HMCharacteristic, value: Any)] = []
        var warnings: [String] = []

        for (offset, action) in actions.enumerated() {
            let rowLabel = "Action \(offset + 1)"
            // 'property' is canonical; 'characteristic' is a documented alias
            // (read paths emit "characteristic", so accept it on write too — issue #76).
            guard let property = action["property"] ?? action["characteristic"],
                  let valueStr = action["value"]
            else {
                throw ControlError.writeFailed("\(rowLabel): property (or characteristic) and value are required")
            }

            let accessory: HMAccessory
            switch resolveActionAccessory(from: action, in: home, requireExactID: sceneName != nil) {
            case .found(let a):
                accessory = a
            case .notFound(let identifier, let roomName):
                throw ControlError.accessoryNotFound(identifier + (roomName.map { " in \($0)" } ?? ""))
            case .ambiguous(let error):
                throw error
            case .missingReference:
                throw ControlError.writeFailed("\(rowLabel): accessory_id or accessory is required")
            }

            guard let (characteristic, warning) = try resolveRowCharacteristic(
                property: property, on: accessory, row: action, rowLabel: rowLabel,
                requireExact: sceneName != nil
            ) else {
                throw ControlError.writeFailed("\(rowLabel): characteristic '\(property)' not found on \(accessory.name)")
            }
            if let warning { warnings.append(warning) }

            let parsedValue = try Self.resolveActionValue(
                valueStr, existing: existingValues[characteristic.uniqueIdentifier],
                type: characteristic.characteristicType, property: property,
                writable: characteristic.properties.contains(HMCharacteristicPropertyWritable),
                format: characteristic.metadata?.format, validValues: characteristic.metadata?.validValues,
                minimum: characteristic.metadata?.minimumValue?.doubleValue,
                maximum: characteristic.metadata?.maximumValue?.doubleValue,
                step: characteristic.metadata?.stepValue?.doubleValue,
                rowLabel: rowLabel, accessoryName: accessory.name
            )

            resolved.append((accessory, characteristic, parsedValue))
        }

        try Self.rejectDuplicateTargets(resolved, context: sceneName.map { "Scene '\($0)'" } ?? "The automation's inline actions")
        return (resolved, warnings)
    }

    static func resolveActionValue(
        _ raw: String, existing: NSCopying?, type: String, property: String,
        writable: Bool, format: String?, validValues: [NSNumber]?,
        minimum: Double? = nil, maximum: Double? = nil, step: Double? = nil,
        rowLabel: String, accessoryName: String
    ) throws -> NSCopying {
        // get_scene may render an opaque value that cannot be parsed. Keep the
        // original typed value when an exact round trip requires no write.
        if let existing, raw.utf8.elementsEqual("\(existing)".utf8) { return existing }
        let context = "\(rowLabel): \(property) on \(accessoryName)"
        try validateRowAccess(type: type, property: context, forWrite: true)
        guard writable else { throw ControlError.characteristicNotWritable(context) }
        guard let value = parseActionValue(
            raw, property: CharacteristicMapper.name(for: type), format: format, validValues: validValues,
            minimum: minimum, maximum: maximum, step: step
        ) else {
            throw ControlError.writeFailed("\(rowLabel): cannot parse value '\(raw)' for \(property) on \(accessoryName)")
        }
        return value
    }

    func deleteAutomation(
        id: String,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = try DemoFixtures.deleteAutomation(id: id, dryRun: dryRun) else {
                throw ControlError.triggerNotFound(id)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        // Resolve over every HMTrigger subclass so HMTimerTrigger (Apple Home native
        // time automations) can also be deleted, not just HMEventTrigger.
        let trigger = try resolveTrigger(id: id, in: home)

        let triggerName = trigger.name
        let sceneCount = trigger.actionSets.count
        if dryRun {
            return [
                "dry_run": true,
                "name": triggerName,
                "home": home.name,
                "scene_count": sceneCount,
            ] as [String: Any]
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            home.removeTrigger(trigger) { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }

        AppLogger.homekit.info("[\(home.name)] Deleted automation '\(triggerName)'")
        // No "dry_run" echo on real runs — readers default the absent key to false (issue #76).
        return ["name": triggerName, "home": home.name] as [String: Any]
    }

    /// Mutates the action sets attached to an existing automation trigger.
    /// Resolves scene names/UUIDs to HMActionSet, then adds/removes them.
    /// Preserves the trigger's UUID — physical buttons / motion sensors keep firing it.
    func updateAutomationActionSets(
        id: String,
        addSceneIDs: [String],
        removeSceneIDs: [String],
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = try DemoFixtures.updateAutomation(id: id, addScenes: addSceneIDs, removeScenes: removeSceneIDs, dryRun: dryRun) else {
                throw ControlError.triggerNotFound(id)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        // addActionSet/removeActionSet live on the HMTrigger base class, so rewire
        // works on every trigger `automations list` emits, event and timer alike
        // (issue #119: this used to resolve HMEventTrigger only).
        let trigger = try resolveTrigger(id: id, in: home)

        var resolvedAdd: [HMActionSet] = []
        var resolvedRemove: [HMActionSet] = []
        var warnings: [String] = []

        for nameOrID in addSceneIDs {
            if let actionSet = home.actionSets.first(where: {
                $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame
                    || $0.name.localizedCaseInsensitiveCompare(nameOrID) == .orderedSame
            }) {
                if trigger.actionSets.contains(actionSet) {
                    warnings.append("Already attached, skipping add: \(actionSet.name)")
                } else {
                    resolvedAdd.append(actionSet)
                }
            } else {
                // An unknown scene is a typo, not a no-op: fail before mutating anything
                // so a real run can't exit 0 having attached nothing.
                throw ControlError.sceneNotFound(nameOrID)
            }
        }

        for nameOrID in removeSceneIDs {
            if let actionSet = trigger.actionSets.first(where: {
                $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame
                    || $0.name.localizedCaseInsensitiveCompare(nameOrID) == .orderedSame
            }) {
                resolvedRemove.append(actionSet)
            } else {
                warnings.append("Scene not attached to this automation (remove): \(nameOrID)")
            }
        }

        let summary: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trigger.name,
            "home": home.name,
            "before": trigger.actionSets.map { $0.name },
            "before_ids": trigger.actionSets.map { $0.uniqueIdentifier.uuidString },
            "to_add": resolvedAdd.map { $0.name },
            "to_add_ids": resolvedAdd.map { $0.uniqueIdentifier.uuidString },
            "to_remove": resolvedRemove.map { $0.name },
            "to_remove_ids": resolvedRemove.map { $0.uniqueIdentifier.uuidString },
            "warnings": warnings,
        ]

        // Refuse operations that would leave the trigger with zero scenes attached.
        // HomeKit doesn't define behavior for an empty actionSets collection — the
        // trigger fires but does nothing, and may become hard to manage in the Home
        // app. Callers wanting to retire a trigger should delete it instead.
        let resultingCount = trigger.actionSets.count + resolvedAdd.count - resolvedRemove.count
        guard resultingCount > 0 else {
            throw ControlError.invalidArgument(
                "Operation would leave trigger '\(trigger.name)' with no attached scenes. Delete the automation instead, or attach a replacement scene.")
        }

        if dryRun {
            var dry = summary
            dry["dry_run"] = true
            return dry
        }

        // Add first so we never leave the trigger with zero action sets midway.
        for actionSet in resolvedAdd {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                trigger.addActionSet(actionSet) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }
        for actionSet in resolvedRemove {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                trigger.removeActionSet(actionSet) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }

        AppLogger.homekit.info(
            "[\(home.name)] Rewired automation '\(trigger.name)': +\(resolvedAdd.count) -\(resolvedRemove.count)")

        var result = summary
        result["dry_run"] = false
        result["after"] = trigger.actionSets.map { $0.name }
        result["after_ids"] = trigger.actionSets.map { $0.uniqueIdentifier.uuidString }
        return result
    }

    /// Append a characteristic condition (ANDed) to an existing automation's predicate,
    /// preserving the trigger UUID so button bindings, Siri references, and other
    /// UUID-keyed integrations survive the modification.
    ///
    /// Only HMEventTrigger supports characteristic-condition predicates. HMTimerTrigger
    /// (Apple Home native time automations) and other HMTrigger subclasses don't expose
    /// `updatePredicate`, so we reject those up-front with a clear error.
    ///
    /// Flatten-at-write strategy: when the trigger's existing predicate is a
    /// top-level AND compound that ISN'T a characteristic leaf, extract its
    /// subpredicates and rebuild a fresh top-level AND with the new condition
    /// appended. Successive calls keep the top-level AND 1-deep — its children
    /// remain the standard `HMEventTrigger.predicateForEvaluatingTrigger` leaves
    /// (each itself a 2-element AND of comparisons). This holds for predicates
    /// HomeClaw wrote; predicates written by Apple Home or other HomeKit clients
    /// may already have nested structures we preserve when extending.
    /// `AccessoryModel.extractConditions` + `flattenTopAnd` (see #56 / 34fd00f)
    /// decode this back to a flat list of conditions regardless of write-time
    /// nesting, so the read-side decoder handles either case.
    ///
    /// HMEventTrigger.updatePredicate is observed to leave the original predicate
    /// intact on failure (Apple's docs deliver an error via the completion handler
    /// without formally documenting atomicity, but empirically no partial mutation
    /// occurs). Earlier steps in this method (resolve accessory / characteristic,
    /// parse value, build the combined predicate) run before the mutation and
    /// surface as plain `throws` — no partial mutation can occur there either.
    ///
    /// Idempotency: repeated calls with the same accessory+property+value silently
    /// append duplicate conjuncts. `A AND A` is logically `A` so HomeKit
    /// evaluation is unaffected, but `extractConditions` will report the
    /// duplicates and the predicate grows. This is intentional for retry-safety
    /// after transient HomeKit errors; callers wanting deduplication should
    /// `get` the trigger first and filter against the existing conditions.
    ///
    /// `conditionRoom` is an optional disambiguator forwarded to the name-based
    /// accessory lookup. When two accessories share a name across different rooms,
    /// the caller can pass the room name to scope the match. Ignored when
    /// `accessoryID` already resolves as a UUID. Mirrors the `room` disambiguator
    /// accepted by `createAutomation`'s `--condition` parser. When the accessory
    /// name matches multiple accessories across rooms and `conditionRoom` is nil,
    /// `findAccessoryByName` returns the first match by HomeKit's accessory
    /// iteration order — non-deterministic from the user's perspective. Pass
    /// `conditionRoom` (or use the accessory's UUID) to disambiguate.
    func addAutomationCondition(
        id: String,
        accessoryID: String,
        conditionRoom: String? = nil,
        property: String,
        value: String,
        comparison: ConditionComparison? = nil,
        serviceSelector: [String: String] = [:],
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        // Decide comparison + bare value up front, before the demo branch, so demo mode
        // resolves `--value "<30"` exactly as live does instead of persisting the literal
        // "<30" and echoing equality.
        let resolution: ConditionComparison
        var resolvedValue = value
        switch ConditionComparison.resolve(explicitOperator: comparison?.apiValue, value: value) {
        case let .ok(resolvedComparison, resolvedConditionValue):
            resolution = resolvedComparison
            resolvedValue = resolvedConditionValue
        case let .unknownOperator(operatorText):
            throw ControlError.invalidArgument(
                "Unknown condition operator '\(operatorText)'. Allowed: "
                    + ConditionComparison.allowedOperatorsDescription + "."
            )
        case let .conflict(conflictComparison, conflictValue):
            throw ControlError.invalidArgument(
                "Condition names operator '\(conflictComparison.apiValue)' but its value '\(conflictValue)' "
                    + "also starts with a comparison; pass the bare value (for example '30')."
            )
        }
        let resolvedTrimmedValue = resolvedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        // Any operator the caller spelled — explicit key or symbolic prefix — needs a value,
        // including `==`, whose resolved comparison is `.equal` and would otherwise slip past
        // this check into the demo path (live rejects it later with a generic message).
        let operatorSupplied = comparison != nil || ConditionComparison.splitValuePrefix(value) != nil
        if resolvedTrimmedValue.isEmpty, operatorSupplied {
            throw ControlError.invalidArgument(
                "Condition for '\(property.trimmingCharacters(in: .whitespaces))' has operator "
                    + "'\(resolution.apiValue)' but no value; write the comparison against a value, "
                    + "or drop the operator."
            )
        }
        // Before the demo branch: an on/off token under an ordered comparison is invalid
        // with or without characteristic metadata, so demo refuses it exactly as live does.
        if let message = ConditionComparison.booleanTokenRejection(resolution, value: resolvedValue, property: property) {
            throw ControlError.invalidArgument(message)
        }
        if Self.isDemoMode {
            // Validate the selector the same way the live path does, so a malformed
            // service_index fails identically in demo mode.
            _ = try Self.rowServiceSelector(from: serviceSelector, label: "Condition")
            switch try DemoFixtures.addAutomationCondition(id: id, accessoryID: accessoryID, room: conditionRoom, property: property, value: resolvedValue, comparison: resolution, serviceSelector: serviceSelector, dryRun: dryRun) {
            case .ok(let result): return result
            case .automationNotFound: throw ControlError.triggerNotFound(id)
            case .accessoryNotFound: throw ControlError.accessoryNotFound(accessoryID)
            }
        }
        let home = try resolveHome(homeID: homeID)

        // Only HMEventTrigger supports updatePredicate. Resolve over every trigger
        // subclass first so a timer automation gets a clear type error instead of
        // "not found".
        let trigger = try resolveEventTrigger(
            id: id, in: home, operation: "add-condition",
            detail: "HMTimerTrigger doesn't expose the predicate API needed to append a condition. " +
                "There's no in-place workaround that preserves the trigger UUID — recreating via " +
                "`automations create-time` would produce a new UUID, breaking any references " +
                "(button bindings, Siri shortcuts, integrations) to the original.")

        // Resolve the new condition's accessory + characteristic + value before mutating.
        // Mirrors `createAutomation`'s `--condition` resolution path so the same inputs
        // produce the same errors regardless of which command was called. Trim
        // `conditionRoom` here too so a future Swift caller that bypasses
        // SocketServer (where the wire-side trim happens) still gets the same
        // discipline — defensive layer-symmetry, not a duplicate of the wire check.
        let trimmedAccessoryID = accessoryID.trimmingCharacters(in: .whitespaces)
        let trimmedProperty = property.trimmingCharacters(in: .whitespaces)
        let trimmedValue = resolvedValue.trimmingCharacters(in: .whitespaces)
        let effectiveComparison = resolution
        let trimmedRoom: String? = {
            guard let raw = conditionRoom else { return nil }
            let t = raw.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? nil : t
        }()
        guard !trimmedAccessoryID.isEmpty,
              !trimmedProperty.isEmpty,
              !trimmedValue.isEmpty else {
            throw ControlError.invalidArgument("Each of accessory/property/value must be non-empty")
        }
        // Track which lookup path resolved the accessory so we only echo `room` in
        // the response when the room scoping was actually meaningful (the
        // name-based path used it). UUID lookups ignore the room hint, so echoing
        // it back would suggest the room mattered when it didn't.
        let condAccessory: HMAccessory
        let roomScopedLookup: Bool
        if let found = home.accessories.first(where: { $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(trimmedAccessoryID) == .orderedSame }) {
            condAccessory = found
            roomScopedLookup = false
        } else if let found = try findAccessoryByName(trimmedAccessoryID, room: trimmedRoom, in: home) {
            condAccessory = found
            roomScopedLookup = (trimmedRoom != nil)
        } else {
            throw ControlError.accessoryNotFound(trimmedAccessoryID)
        }
        guard let (condChar, selectorWarning) = try resolveRowCharacteristic(
            property: trimmedProperty, on: condAccessory, row: serviceSelector, rowLabel: "Condition"
        ) else {
            throw ControlError.invalidArgument("Characteristic '\(trimmedProperty)' not found on '\(condAccessory.name)'")
        }
        guard let parsedValue = parseConditionValue(
            trimmedValue, property: trimmedProperty, characteristic: condChar,
            comparison: effectiveComparison
        ) else {
            throw ControlError.invalidArgument("Cannot parse condition value '\(trimmedValue)' for '\(trimmedProperty)'")
        }
        try Self.validateConditionOperand(
            effectiveComparison, parsed: parsedValue, property: trimmedProperty, characteristic: condChar)

        let newConditionPredicate = HMEventTrigger.predicateForEvaluatingTrigger(
            condChar,
            relatedBy: effectiveComparison.nsOperator,
            toValue: parsedValue
        )

        // Flatten-at-write: if the existing predicate is already a top-level AND that's
        // NOT a characteristic-leaf (the 2-sub `char == X AND value == Y` shape HomeKit
        // uses to express a single characteristic predicate), reuse its subpredicates so
        // the result stays a single flat N-ary AND instead of growing nested.
        let combinedPredicate: NSPredicate
        if let existing = trigger.predicate {
            if let compound = existing as? NSCompoundPredicate,
               compound.compoundPredicateType == .and,
               let subs = compound.subpredicates as? [NSPredicate],
               !AccessoryModel.isCharacteristicLeaf(subs)
            {
                var flattened = subs
                flattened.append(newConditionPredicate)
                combinedPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: flattened)
            } else {
                combinedPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [existing, newConditionPredicate])
            }
        } else {
            combinedPredicate = newConditionPredicate
        }

        // Project the post-add characteristic-condition count from the structured
        // decoder. Filter to `type == "characteristic"` so the count matches what a
        // user expects after `add-condition` — i.e. the number of characteristic
        // predicates ANDed in the trigger, NOT the total conjunct count (which
        // would also include weekday and time-of-day predicates).
        //
        // Dry-run projects this count from the same `extractConditions` decoder a
        // follow-up `get` would use, so structurally the count should match. Exact
        // equality assumes HomeKit preserves the predicate's AND structure on
        // `updatePredicate` round-trip — empirically observed but not formally
        // documented by Apple. Note: predicates with conjunct shapes outside
        // `extractConditions`'s recognized set (e.g. HomeKit-native NOT-compounds,
        // exotic comparison operators) won't be counted, so the projected count
        // can under-report on triggers Apple Home wrote with non-standard shapes.
        let projectedConditionCount = AccessoryModel
            .extractConditions(combinedPredicate, in: home)
            .filter { ($0["type"] as? String) == "characteristic" }
            .count

        var result: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trigger.name,
            "home": home.name,
            "accessory": condAccessory.name,
            "accessory_id": condAccessory.uniqueIdentifier.uuidString,
            "property": trimmedProperty,
            "value": trimmedValue,
            "operator": effectiveComparison.apiValue,
            "condition_count_after": projectedConditionCount,
        ]
        for (key, selectorValue) in AccessoryModel.serviceSelectorFields(for: condChar) {
            result[key] = selectorValue
        }
        if let selectorWarning { result["warnings"] = [selectorWarning] }
        // Echo back the room disambiguator only when it actually scoped the
        // accessory lookup (the name-based path was taken AND the caller passed
        // a room). Echoing it back on the UUID path would suggest the room
        // mattered when in fact it was ignored — UUID lookup is unambiguous and
        // the room hint is silently discarded.
        if roomScopedLookup, let trimmedRoom { result["room"] = trimmedRoom }

        if dryRun {
            result["dry_run"] = true
            return result
        }

        // See the function-level docstring for atomicity / failure semantics.
        try await homeKitAsync { trigger.updatePredicate(combinedPredicate, completionHandler: $0) }

        AppLogger.homekit.info(
            "[\(home.name)] Added condition to automation '\(trigger.name)': \(condAccessory.name).\(trimmedProperty) \(effectiveComparison.displaySymbol) \(trimmedValue)")
        result["dry_run"] = false
        return result
    }

    /// Edit an existing automation in place, preserving the trigger UUID.
    ///
    /// Every field is optional and only the fields passed are changed:
    /// - `newName` renames the trigger. This is the only edit a timer automation
    ///   (HMTimerTrigger) accepts; all other fields need an HMEventTrigger.
    /// - `time` replaces *all* trigger events with one time-of-day event
    ///   (`HMCalendarEvent` / `HMSignificantTimeEvent`, same vocabulary as `create-time`).
    /// - `weekdays` replaces the weekday gate (`recurrences`); an empty array means
    ///   every day. Weekday conjuncts an older HomeClaw wrote into the predicate are
    ///   dropped at the same time so the two gates can't disagree.
    /// - `conditions` replaces every characteristic condition; an empty array removes them.
    /// - `timeConditions` replaces the whole time window (after *and* before); an empty
    ///   array removes it.
    /// - `durationSeconds` sets the auto-revert (`HMDurationEvent` end event);
    ///   `clearDuration` removes all end events.
    ///
    /// Predicate edits work per conjunct kind (see `AccessoryModel.conjunctKind`): the
    /// kinds an edit doesn't replace are kept as they are, including conjuncts the
    /// decoder can't read (`unknown`), so editing the time window never drops a
    /// condition Apple Home wrote.
    ///
    /// Weekday auto-fill mirrors `createTimeAutomation`: when an edit touches timing
    /// (`time`, `weekdays`, the time window) and the result is time-based but has no
    /// weekday gate, all 7 days are filled in and `weekdays_auto_filled` is reported.
    ///
    /// Everything is resolved and validated before the first HomeKit write. Writes run
    /// in the order predicate → recurrences → events → end events → name; if one fails,
    /// the steps already applied are restored from the values read before the edit
    /// (best effort, reported in the error). After the writes the trigger is re-read and
    /// compared with the plan (`verified`, `mismatches`).
    func editAutomation(
        id: String,
        newName: String? = nil,
        time: String? = nil,
        weekdays: [Int]? = nil,
        conditions: [[String: String]]? = nil,
        timeConditions: [TimeCondition]? = nil,
        durationSeconds: Int? = nil,
        clearDuration: Bool = false,
        homeID: String? = nil,
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()

        let trimmedName: String? = try newName.map { raw in
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { throw ControlError.invalidArgument("'new_name' must be non-empty when provided") }
            return t
        }
        let timeSpec: TimeSpec?
        do {
            timeSpec = try time.map { try TimeSpec.parse($0) }
        } catch let err as TimeSpec.ParseError {
            throw ControlError.invalidArgument(err.message)
        }
        if let weekdays, let bad = weekdays.first(where: { !(1...7).contains($0) }) {
            throw ControlError.invalidArgument("Invalid weekday \(bad); use 1-7 (1=Sun ... 7=Sat)")
        }
        if let durationSeconds {
            guard !clearDuration else {
                throw ControlError.invalidArgument("Pass either 'duration_seconds' or 'clear_duration', not both")
            }
            guard (1...86400).contains(durationSeconds) else {
                throw ControlError.invalidArgument("'duration_seconds' must be between 1 and 86400 (24 hours)")
            }
        }
        let editsEventTrigger = timeSpec != nil || weekdays != nil || conditions != nil
            || timeConditions != nil || durationSeconds != nil || clearDuration
        guard editsEventTrigger || trimmedName != nil else {
            throw ControlError.invalidArgument(
                "Nothing to edit. Pass at least one of new_name, time, weekdays, conditions, time_after, time_before, duration_seconds or clear_duration.")
        }

        try Self.validateConditionRowShapes(conditions ?? [])
        if Self.isDemoMode {
            guard let result = try DemoFixtures.editAutomation(
                id: id, newName: trimmedName, time: timeSpec?.canonicalString, weekdays: weekdays,
                conditions: conditions.map(Self.normalizedConditionRows),
                timeEchoes: timeConditions.map { Self.timeEchoes($0) },
                durationSeconds: durationSeconds, clearDuration: clearDuration, dryRun: dryRun)
            else { throw ControlError.triggerNotFound(id) }
            return result
        }
        let home = try resolveHome(homeID: homeID)

        // Name-only edits work on every trigger subclass; anything else needs an event trigger.
        guard editsEventTrigger else {
            let trigger = try resolveTrigger(id: id, in: home)
            return try await renameTrigger(trigger, to: trimmedName!, in: home, dryRun: dryRun)
        }
        let trigger = try resolveEventTrigger(
            id: id, in: home, operation: "edit",
            detail: "Only the name of a timer automation can be changed in place (pass just new_name).")

        let (resolvedConditions, warnings) = try conditions.map { try resolveConditions($0, in: home) } ?? ([], [])

        // Snapshot everything an edit can touch, for the before view and for rollback.
        let before = AccessoryModel.automationDetail(trigger, homeName: home.name, home: home)
        let oldName = trigger.name
        let oldPredicate = trigger.predicate
        let oldRecurrences = trigger.recurrences
        let oldEvents = trigger.events
        let oldEndEvents = trigger.endEvents

        // Predicate: keep the conjunct kinds this edit doesn't replace.
        let replacesCharacteristic = conditions != nil
        let replacesTime = timeConditions != nil
        let dropsWeekdayConjuncts = weekdays != nil
        let oldConjuncts = AccessoryModel.topLevelConjuncts(oldPredicate)
        var newConjuncts = AccessoryModel.retainedConjuncts(oldConjuncts,
            replacingCharacteristic: replacesCharacteristic, replacingTime: replacesTime, replacingWeekdays: dropsWeekdayConjuncts)
        if let added = buildCombinedPredicate(
            existing: nil, resolvedConditions: resolvedConditions, timeConditions: timeConditions ?? [])
        {
            newConjuncts += AccessoryModel.topLevelConjuncts(added)
        }
        let predicateChanged = newConjuncts.map(\.predicateFormat) != oldConjuncts.map(\.predicateFormat)
        let newPredicate: NSPredicate? = switch newConjuncts.count {
        case 0: nil
        case 1: newConjuncts[0]
        default: NSCompoundPredicate(andPredicateWithSubpredicates: newConjuncts)
        }

        // Recurrences, with the create-time auto-fill for time-based results.
        let newEvents: [HMEvent] = timeSpec.map { [$0.makeEvent()] } ?? oldEvents
        var newRecurrences = weekdays.map { weekdayRecurrences($0) } ?? oldRecurrences
        var weekdaysAutoFilled = false
        let touchesTiming = timeSpec != nil || weekdays != nil || timeConditions != nil
        let isTimeBased = newEvents.contains { $0 is HMCalendarEvent || $0 is HMSignificantTimeEvent }
            || newConjuncts.contains { ["time", "time_window"].contains(AccessoryModel.conjunctKind($0)) }
        let hasWeekdayConjunct = newConjuncts.contains { AccessoryModel.conjunctKind($0) == "weekdays" }
        // Preserve the lack of a weekday gate when replacing an existing
        // overnight window with another overnight window only. A change into
        // a daytime window still receives the normal weekday auto-fill.
        let preservingOvernightSchedule = replacesTime && weekdays == nil && timeSpec == nil
            && oldConjuncts.contains { AccessoryModel.overnightWindow($0) != nil }
            && newConjuncts.contains { AccessoryModel.overnightWindow($0) != nil }
        if touchesTiming, isTimeBased, (newRecurrences ?? []).isEmpty, !hasWeekdayConjunct, !preservingOvernightSchedule {
            newRecurrences = weekdayRecurrences([1, 2, 3, 4, 5, 6, 7])
            weekdaysAutoFilled = true
        }
        let recurrencesChanged = Self.weekdaySet(newRecurrences) != Self.weekdaySet(oldRecurrences)

        let newEndEvents: [HMEvent]? = durationSeconds.map { [HMDurationEvent(duration: TimeInterval($0))] }
            ?? (clearDuration ? [] : nil)
        let renamed = trimmedName.map { $0 != oldName } ?? false

        var changes: [String] = []
        if predicateChanged { changes.append("predicate") }
        if recurrencesChanged { changes.append("weekdays") }
        if timeSpec != nil { changes.append("events") }
        if newEndEvents != nil { changes.append("duration") }
        if renamed { changes.append("name") }

        var planned: [String: Any] = ["name": trimmedName ?? oldName]
        if let timeSpec {
            planned["time"] = timeSpec.canonicalString
            planned["trigger_type"] = { if case .calendar = timeSpec { return "calendar" } else { return "significant_time" } }()
        }
        if weekdays != nil || weekdaysAutoFilled { planned["weekdays"] = Self.weekdaySet(newRecurrences) }
        if weekdaysAutoFilled { planned["weekdays_auto_filled"] = true }
        if predicateChanged {
            planned["conditions"] = AccessoryModel.extractConditions(newPredicate, in: home)
                .filter { ($0["type"] as? String) != "weekdays" }
        }
        if let durationSeconds { planned["duration_seconds"] = durationSeconds }
        if clearDuration { planned["duration_seconds"] = NSNull() }

        var result: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trimmedName ?? oldName,
            "home": home.name,
            "changes": changes,
            "before": before,
            "planned": planned,
        ]
        if timeSpec != nil {
            // Time triggers carry no `events` rows in the get shape (they surface as
            // fire_time / event_summary), so report the summary plus any event rows.
            var replaced: [String: Any] = ["trigger_type": before["trigger_type"] ?? "unknown"]
            if let summary = before["event_summary"] as? String { replaced["summary"] = Self.bareEventSummary(summary) }
            if let rows = before["events"] as? [[String: Any]], !rows.isEmpty { replaced["events"] = rows }
            result["replaced_trigger"] = replaced
        }
        if !warnings.isEmpty { result["warnings"] = warnings }
        if dryRun || changes.isEmpty {
            result["dry_run"] = dryRun
            if changes.isEmpty { result["unchanged"] = true }
            return result
        }

        // Apply, restoring earlier steps if a later one fails.
        var undo: [(step: String, run: @MainActor () async throws -> Void)] = []
        func apply(_ step: String, _ write: @MainActor () async throws -> Void,
                   restore: @escaping @MainActor () async throws -> Void) async throws {
            do {
                try await write()
                undo.append((step, restore))
            } catch {
                var restored: [String] = []
                var notRestored: [String] = []
                for entry in undo.reversed() {
                    do { try await entry.run(); restored.append(entry.step) } catch { notRestored.append(entry.step) }
                }
                var message = "Editing '\(oldName)' failed at step '\(step)': \(error.localizedDescription)."
                if !restored.isEmpty { message += " Restored: \(restored.joined(separator: ", "))." }
                if !notRestored.isEmpty {
                    message += " Could not restore: \(notRestored.joined(separator: ", ")) — check the automation with `automations get`."
                }
                throw ControlError.writeFailed(message)
            }
        }
        if predicateChanged {
            try await apply("predicate", { try await homeKitAsync { trigger.updatePredicate(newPredicate, completionHandler: $0) } },
                            restore: { try await self.homeKitAsync { trigger.updatePredicate(oldPredicate, completionHandler: $0) } })
        }
        if recurrencesChanged {
            try await apply("weekdays", { try await homeKitAsync { trigger.updateRecurrences(newRecurrences, completionHandler: $0) } },
                            restore: { try await self.homeKitAsync { trigger.updateRecurrences(oldRecurrences, completionHandler: $0) } })
        }
        if timeSpec != nil {
            try await apply("events", { try await homeKitAsync { trigger.updateEvents(newEvents, completionHandler: $0) } },
                            restore: { try await self.homeKitAsync { trigger.updateEvents(oldEvents, completionHandler: $0) } })
        }
        if let newEndEvents {
            try await apply("duration", { try await homeKitAsync { trigger.updateEndEvents(newEndEvents, completionHandler: $0) } },
                            restore: { try await self.homeKitAsync { trigger.updateEndEvents(oldEndEvents, completionHandler: $0) } })
        }
        if renamed, let trimmedName {
            try await apply("name", { try await homeKitAsync { trigger.updateName(trimmedName, completionHandler: $0) } },
                            restore: { try await self.homeKitAsync { trigger.updateName(oldName, completionHandler: $0) } })
        }

        // Re-read and compare with the plan.
        let after = AccessoryModel.automationDetail(trigger, homeName: home.name, home: home)
        var mismatches: [String] = []
        if trigger.name != (trimmedName ?? oldName) { mismatches.append("name") }
        if Self.weekdaySet(trigger.recurrences) != Self.weekdaySet(newRecurrences) { mismatches.append("weekdays") }
        if predicateChanged,
           !AccessoryModel.conjunctsMatch(newConjuncts, AccessoryModel.topLevelConjuncts(trigger.predicate)) {
            mismatches.append("predicate")
        }
        if timeSpec != nil, trigger.events.count != newEvents.count { mismatches.append("events") }
        if let newEndEvents {
            let duration = { (events: [HMEvent]) in events.compactMap { ($0 as? HMDurationEvent)?.duration } }
            if duration(trigger.endEvents) != duration(newEndEvents) { mismatches.append("duration") }
        }

        AppLogger.homekit.info("[\(home.name)] Edited automation '\(trigger.name)': \(changes.joined(separator: ", "))")
        result["dry_run"] = false
        result["automation"] = after
        result["verified"] = mismatches.isEmpty
        if !mismatches.isEmpty { result["mismatches"] = mismatches }
        return result
    }

    /// Name-only edit, valid for every trigger subclass.
    private func renameTrigger(_ trigger: HMTrigger, to newName: String, in home: HMHome, dryRun: Bool) async throws -> [String: Any] {
        let oldName = trigger.name
        let changed = newName != oldName
        var result: [String: Any] = [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": newName,
            "home": home.name,
            "changes": changed ? ["name"] : [String](),
            "before": ["name": oldName],
            "planned": ["name": newName],
        ]
        guard changed, !dryRun else {
            result["dry_run"] = dryRun
            if !changed { result["unchanged"] = true }
            return result
        }
        try await homeKitAsync { trigger.updateName(newName, completionHandler: $0) }
        AppLogger.homekit.info("[\(home.name)] Renamed automation '\(oldName)' to '\(trigger.name)'")
        result["dry_run"] = false
        result["verified"] = trigger.name == newName
        return result
    }

    /// `event_summary` without the auto-off and condition-count suffixes
    /// `automationSummary` appends, i.e. just the trigger event.
    static func bareEventSummary(_ summary: String) -> String {
        summary.replacingOccurrences(
            of: #" \((off after [^)]*|\+\d+ conditions?)\)"#, with: "", options: .regularExpression)
    }

    /// Sorted, de-duplicated weekdays (1=Sun ... 7=Sat) of a recurrence list.
    static func weekdaySet(_ recurrences: [DateComponents]?) -> [Int] {
        Array(Set((recurrences ?? []).compactMap(\.weekday).filter { (1...7).contains($0) })).sorted()
    }

    func enableAutomation(
        id: String,
        enabled: Bool,
        homeID: String? = nil
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = try DemoFixtures.enableAutomation(id: id, enabled: enabled) else {
                throw ControlError.triggerNotFound(id)
            }
            return result
        }
        let home = try resolveHome(homeID: homeID)
        // Resolve over every HMTrigger subclass so timer automations can also be
        // enabled/disabled.
        let trigger = try resolveTrigger(id: id, in: home)

        try await homeKitAsync { trigger.enable(enabled, completionHandler: $0) }

        AppLogger.homekit.info("[\(home.name)] \(enabled ? "Enabled" : "Disabled") automation '\(trigger.name)'")
        return [
            "id": trigger.uniqueIdentifier.uuidString,
            "name": trigger.name,
            "enabled": enabled,
            "home": home.name,
        ] as [String: Any]
    }

    // MARK: - Edit one characteristic trigger event (issue #173)

    private static let eventAppendSession = UUID().uuidString

    /// Preview by default. Appends or replaces one OR alternative without
    /// rebuilding unrelated events, predicates, action links or scheduling.
    func editCharacteristicAutomationEvent(
        id: String, accessoryID: String, characteristic: String, value: String,
        serviceName: String? = nil, serviceID: String? = nil, serviceIndex: Int? = nil,
        homeID: String? = nil, apply: Bool = false, fingerprint: String? = nil, replacing eventID: UUID? = nil
    ) async throws -> [String: Any] {
        let operation = eventID == nil ? "append-event" : "retarget-event"
        await waitForReady()
        guard !Self.isDemoMode else {
            throw ControlError.invalidArgument("\(operation) is not available through demo state; use the synthetic transaction tests")
        }
        let candidates: [HMHome]
        if let homeID {
            candidates = homes.filter { $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(homeID) == .orderedSame
                || $0.name.localizedCaseInsensitiveCompare(homeID) == .orderedSame }
        } else { candidates = filteredHomes(homeID: nil) }
        guard candidates.count == 1, let home = candidates.first else {
            throw ControlError.invalidArgument("\(operation) requires one unambiguous home; pass its UUID")
        }
        let trigger = try resolveEventTrigger(id: id, in: home, operation: operation)
        guard let accessory = try findAccessory(id: accessoryID, homeID: home.uniqueIdentifier.uuidString) else {
            throw ControlError.accessoryNotFound(accessoryID)
        }
        guard isAccessoryAllowed(accessory), HomeClawConfig.shared.filterMode != "allowlist"
                || HomeClawConfig.shared.allowedIDs?.contains(accessory.uniqueIdentifier.uuidString) == true else {
            throw ControlError.invalidArgument("The trigger accessory is excluded or its selection is unavailable under Selected Only")
        }
        guard let type = CharacteristicMapper.characteristicType(forName: characteristic) else {
            throw ControlError.characteristicNotFound("Unknown characteristic: '\(characteristic)'")
        }
        let service = try selectService(on: accessory, from: accessory.services.filter {
            $0.characteristics.contains { $0.characteristicType == type }
        }, purpose: "carrying \(characteristic)", type: nil, name: serviceName, id: serviceID, index: serviceIndex)
        let matches = service.characteristics.filter { $0.characteristicType == type }
        guard matches.count == 1, let target = matches.first else {
            throw ControlError.invalidArgument("The service must have exactly one matching characteristic")
        }
        // Apple's initializer throws an Objective-C exception for a characteristic
        // without notification support, so validate BEFORE constructing the event.
        guard target.properties.contains(HMCharacteristicPropertySupportsEventNotification) else {
            throw ControlError.invalidArgument("The characteristic does not support event notifications")
        }
        let metadata = target.metadata
        let typed = try Self.automationEventEditValue(
            value, characteristicType: target.characteristicType, format: metadata?.format,
            minimum: metadata?.minimumValue, maximum: metadata?.maximumValue, validValues: metadata?.validValues
        )
        let originalObjects = trigger.events
        let before = Self.eventAppendSnapshot(trigger, home: home, events: originalObjects)
        var sourceDetails: [String: String]?
        if let eventID {
            let index = try CharacteristicEventAppend.replacementIndex(in: before.events, id: eventID)
            guard let source = originalObjects[index] as? HMCharacteristicEvent<NSCopying>,
                  source.uniqueIdentifier == eventID,
                  let sourceService = source.characteristic.service,
                  let sourceAccessory = sourceService.accessory,
                  home.accessories.contains(where: { $0.uniqueIdentifier == sourceAccessory.uniqueIdentifier }),
                  isAccessoryAllowed(sourceAccessory), HomeClawConfig.shared.filterMode != "allowlist"
                    || HomeClawConfig.shared.allowedIDs?.contains(sourceAccessory.uniqueIdentifier.uuidString) == true else {
                throw ControlError.invalidArgument("The existing event accessory is excluded or not available in this home")
            }
            sourceDetails = [
                "id": eventID.uuidString,
                "accessory_id": sourceAccessory.uniqueIdentifier.uuidString,
                "service_id": sourceService.uniqueIdentifier.uuidString,
                "characteristic": CharacteristicMapper.name(for: source.characteristic.characteristicType),
                "characteristic_id": source.characteristic.uniqueIdentifier.uuidString,
                "value": (source.triggerValue as? NSNumber)?.stringValue ?? "",
            ]
        }
        let event = HMCharacteristicEvent<NSCopying>(characteristic: target, triggerValue: typed)
        let addition = Self.eventAppendEvent(event).event
        let outcome = try await CharacteristicEventAppend.run(
            before: before, addition: addition, originalObjects: originalObjects, newObject: event as HMEvent,
            apply: apply, expectedFingerprint: fingerprint, replacing: eventID, unchangedReadbackRechecks: 3,
            reread: {
                guard let currentHome = self.homeManager?.homes.first(where: { $0.uniqueIdentifier == home.uniqueIdentifier }),
                      let current = currentHome.triggers.first(where: { $0.uniqueIdentifier == trigger.uniqueIdentifier }) as? HMEventTrigger else {
                    throw ControlError.triggerNotFound(trigger.uniqueIdentifier.uuidString)
                }
                return Self.eventAppendSnapshot(current, home: currentHome)
            },
            write: { events in
                try await CharacteristicEventAppend.awaitCallback(
                    begin: { trigger.updateEvents(events, completionHandler: $0) },
                    scheduleTimeout: { fire in DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: fire) })
            })
        var result = outcome.dictionary
        result["id"] = trigger.uniqueIdentifier.uuidString
        result["home_id"] = home.uniqueIdentifier.uuidString
        result["event"] = ["accessory_id": accessory.uniqueIdentifier.uuidString,
                           "service_id": service.uniqueIdentifier.uuidString,
                           "characteristic": characteristic, "characteristic_id": target.uniqueIdentifier.uuidString,
                           "value": typed.stringValue]
        if let sourceDetails { result["replaced_event"] = sourceDetails }
        result["existing_event_ids"] = before.events.map(\.id)
        result["verification_scope"] = "Re-enumerated current HomeKit objects after the callback and compared event behavior and preserved guards; event IDs and order can change. Not independent iCloud confirmation. Unknown event/action payloads are refused. Opaque predicates are retained by identity, never decoded or rebuilt."
        return result
    }

    /// Append and retarget share the same characteristic and operand validation.
    static func automationEventEditValue(
        _ value: String, characteristicType: String, format: String?,
        minimum: NSNumber?, maximum: NSNumber?, validValues: [NSNumber]?
    ) throws -> NSNumber {
        let advertisedValues = validValues.flatMap { $0.isEmpty ? nil : $0 }
        let normalized = try normalizedEventValue(
            value, characteristicType: characteristicType,
            hasAdvertisedIntegerDomain: advertisedValues != nil || minimum != nil || maximum != nil
        )
        guard let typed = CharacteristicEventAppend.value(
            normalized, format: format, minimum: minimum, maximum: maximum, valid: advertisedValues
        ), format == HMCharacteristicMetadataFormatFloat
            || CharacteristicMapper.allowsInteger(typed, characteristicType: characteristicType,
                                                  validValues: advertisedValues, minimum: minimum, maximum: maximum)
        else {
            throw ControlError.invalidArgument("An explicit finite boolean/numeric trigger value matching the characteristic's format, bounds and valid values is required")
        }
        return typed
    }

    static func normalizedEventValue(
        _ value: String, characteristicType: String, hasAdvertisedIntegerDomain: Bool = false
    ) throws -> String {
        let property = CharacteristicMapper.name(for: characteristicType)
        if CharacteristicMapper.isSecurityState(property) {
            guard let state = CharacteristicMapper.securityStateValue(value, property: property) else {
                throw ControlError.invalidArgument("Invalid security system state for \(property)")
            }
            return state.stringValue
        }
        if CharacteristicMapper.isHeaterCoolerState(characteristicType) {
            if let state = CharacteristicMapper.namedHVACMode(value, characteristicType: characteristicType) {
                return String(state)
            }
            if hasAdvertisedIntegerDomain { return value }
            // Preserve integral spellings already accepted by event editing, such as "2.0".
            if let number = CharacteristicEventAppend.value(value, format: HMCharacteristicMetadataFormatUInt8,
                                                           minimum: nil, maximum: nil, valid: nil),
               let state = CharacteristicMapper.hvacStateValue(number.stringValue, characteristicType: characteristicType) {
                return String(state)
            }
            throw ControlError.invalidArgument("Invalid heater-cooler state for \(property)")
        }
        return value
    }

    /// Change numeric bounds on the selected event, keeping its characteristic
    /// and using the same preview/readback/guard transaction as a retarget.
    func editAutomationThreshold(_ request: CharacteristicEventAppend.ThresholdRequest) async throws -> [String: Any] {
        await waitForReady()
        let operation = "edit-threshold"
        guard !Self.isDemoMode else {
            throw ControlError.invalidArgument("\(operation) is not available through demo state; use the synthetic transaction tests")
        }
        let candidates: [HMHome]
        if let homeID = request.homeID {
            candidates = homes.filter { $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(homeID) == .orderedSame
                || $0.name.localizedCaseInsensitiveCompare(homeID) == .orderedSame }
        } else { candidates = filteredHomes(homeID: nil) }
        guard candidates.count == 1, let home = candidates.first else {
            throw ControlError.invalidArgument("\(operation) requires one unambiguous home; pass its UUID")
        }
        let trigger = try resolveEventTrigger(id: request.id, in: home, operation: operation)
        let original = trigger.events
        let before = Self.eventAppendSnapshot(trigger, home: home, events: original)
        let index = try CharacteristicEventAppend.replacementIndex(in: before.events, id: request.eventID, threshold: true)
        guard let source = original[index] as? HMCharacteristicThresholdRangeEvent,
              let accessory = source.characteristic.service?.accessory,
              home.accessories.contains(where: { $0.uniqueIdentifier == accessory.uniqueIdentifier }),
              isAccessoryAllowed(accessory), HomeClawConfig.shared.filterMode != "allowlist"
                || HomeClawConfig.shared.allowedIDs?.contains(accessory.uniqueIdentifier.uuidString) == true else {
            throw ControlError.invalidArgument("The existing event accessory is excluded or not available in this home")
        }
        let characteristic = source.characteristic
        guard characteristic.properties.contains(HMCharacteristicPropertySupportsEventNotification),
              let metadata = characteristic.metadata else {
            throw ControlError.invalidArgument("The threshold characteristic has no event notifications or metadata")
        }
        let range = source.thresholdRange
        let bounds = try CharacteristicEventAppend.thresholdBounds(
            currentMin: range.minValue, currentMax: range.maxValue, min: request.min, max: request.max,
            format: metadata.format, minimum: metadata.minimumValue,
            maximum: metadata.maximumValue, valid: metadata.validValues)
        let replacementRange: HMNumberRange
        switch (bounds.min, bounds.max) {
        case let (min?, max?): replacementRange = HMNumberRange(minValue: min, maxValue: max)
        case let (min?, nil): replacementRange = HMNumberRange(minValue: min)
        case let (nil, max?): replacementRange = HMNumberRange(maxValue: max)
        case (nil, nil): throw CharacteristicEventAppend.Invalid.unsupportedThresholdSource
        }
        let event = HMCharacteristicThresholdRangeEvent(characteristic: characteristic, thresholdRange: replacementRange)
        let fingerprinted = Self.eventAppendEvent(event)
        guard !fingerprinted.unsupported else { throw CharacteristicEventAppend.Invalid.unsupportedThresholdSource }
        let planned = fingerprinted.event
        let outcome = try await CharacteristicEventAppend.run(
            before: before, addition: planned, originalObjects: original, newObject: event as HMEvent,
            apply: request.apply, expectedFingerprint: request.fingerprint, replacing: request.eventID,
            threshold: true, unchangedReadbackRechecks: 3,
            reread: {
                guard let currentHome = self.homeManager?.homes.first(where: { $0.uniqueIdentifier == home.uniqueIdentifier }),
                      let current = currentHome.triggers.first(where: { $0.uniqueIdentifier == trigger.uniqueIdentifier }) as? HMEventTrigger else {
                    throw ControlError.triggerNotFound(trigger.uniqueIdentifier.uuidString)
                }
                return Self.eventAppendSnapshot(current, home: currentHome)
            },
            write: { events in
                try await CharacteristicEventAppend.awaitCallback(
                    begin: { trigger.updateEvents(events, completionHandler: $0) },
                    scheduleTimeout: { fire in DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: fire) })
            })
        func boundDetails(_ min: NSNumber?, _ max: NSNumber?) -> [String: Any] {
            var fields: [String: Any] = ["characteristic_id": characteristic.uniqueIdentifier.uuidString]
            fields["min"] = min
            fields["max"] = max
            return fields
        }
        var result = outcome.dictionary
        result["id"] = before.triggerID
        result["home_id"] = before.homeID
        result["replaced_event"] = boundDetails(range.minValue, range.maxValue)
            .merging(["id": request.eventID.uuidString]) { old, _ in old }
        result["planned_event"] = boundDetails(bounds.min, bounds.max)
        if outcome.status == "verified", let observed = outcome.after?.events.first(where: {
            $0.signature == planned.signature && $0.characteristicID == planned.characteristicID && $0.value == planned.value
        }) {
            result["observed_event"] = boundDetails(bounds.min, bounds.max)
                .merging(["id": observed.id]) { old, _ in old }
        }
        return result
    }

    private static func eventAppendValue(_ value: Any?, format: String? = nil) -> String? {
        guard let value else { return "any_change" }
        if let number = value as? NSNumber {
            return CharacteristicEventAppend.canonicalNumber(number, format: format)
        }
        if let string = value as? String { return "string:" + string }
        return nil
    }

    private static func eventAppendComponents(_ components: DateComponents?) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(components)).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable"
    }

    private static func eventAppendEvent(_ event: HMEvent) -> (event: CharacteristicEventAppend.Event, unsupported: Bool) {
        let id = event.uniqueIdentifier.uuidString
        if let characteristic = event as? HMCharacteristicEvent<NSCopying>,
           let value = eventAppendValue(characteristic.triggerValue, format: characteristic.characteristic.metadata?.format) {
            return (.init(id: id, signature: "characteristic", characteristicID: characteristic.characteristic.uniqueIdentifier.uuidString, value: value), false)
        }
        if let threshold = event as? HMCharacteristicThresholdRangeEvent {
            let range = threshold.thresholdRange
            let format = threshold.characteristic.metadata?.format
            let min = range.minValue.flatMap { CharacteristicEventAppend.canonicalNumber($0, format: format) }
            let max = range.maxValue.flatMap { CharacteristicEventAppend.canonicalNumber($0, format: format) }
            // Encode positions explicitly so max-only and min-only differ.
            let valid = (min != nil || max != nil) && (range.minValue == nil || min != nil)
                && (range.maxValue == nil || max != nil) && format != "bool"
            let value = valid ? "min=\(min ?? "-");max=\(max ?? "-")" : nil
            return (.init(id: id, signature: "threshold", characteristicID: threshold.characteristic.uniqueIdentifier.uuidString,
                          value: value), !valid)
        }
        let signature: String
        let unsupported: Bool
        switch event {
        case let calendar as HMCalendarEvent:
            signature = "calendar:" + eventAppendComponents(calendar.fireDateComponents); unsupported = false
        case let sun as HMSignificantTimeEvent:
            signature = "significant:" + sun.significantEvent.rawValue + ":" + eventAppendComponents(sun.offset); unsupported = false
        case let duration as HMDurationEvent:
            signature = "duration:\(duration.duration)"; unsupported = !duration.duration.isFinite
        default:
            signature = String(describing: type(of: event)); unsupported = true
        }
        return (.init(id: id, signature: signature, characteristicID: nil, value: nil), unsupported)
    }

    private static func eventAppendSnapshot(
        _ trigger: HMEventTrigger, home: HMHome, events objects: [HMEvent]? = nil
    ) -> CharacteristicEventAppend.Snapshot {
        let events = (objects ?? trigger.events).map(eventAppendEvent)
        let ends = trigger.endEvents.map(eventAppendEvent)
        var unsupported = (events + ends).filter(\.unsupported).map { "unsupported event \($0.event.signature)" }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let endsJSON = (try? encoder.encode(ends.map(\.event))).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable"
        let recurrenceJSON = (try? encoder.encode(trigger.recurrences)).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable"
        var actionRows: [String] = []
        for set in trigger.actionSets {
            var rows: [String] = []
            for action in set.actions {
                guard let write = action as? HMCharacteristicWriteAction<NSCopying>,
                      let value = eventAppendValue(write.targetValue, format: write.characteristic.metadata?.format) else {
                    unsupported.append("unsupported action in \(set.uniqueIdentifier.uuidString)"); continue
                }
                rows.append("\(write.uniqueIdentifier.uuidString):\(write.characteristic.uniqueIdentifier.uuidString):\(value)")
                if HomeClawConfig.shared.filterMode == "allowlist" {
                    guard let accessory = write.characteristic.service?.accessory,
                          home.accessories.contains(where: { $0.uniqueIdentifier == accessory.uniqueIdentifier }),
                          HomeClawConfig.shared.allowedIDs?.contains(accessory.uniqueIdentifier.uuidString) == true else {
                        unsupported.append("linked scene has an excluded or unresolved accessory under Selected Only"); continue
                    }
                }
            }
            let rowJSON = (try? encoder.encode(rows)).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable"
            actionRows.append("\(set.uniqueIdentifier.uuidString):\(set.name):\(set.actionSetType):\(rowJSON)")
        }
        let actionJSON = (try? encoder.encode(actionRows)).map { String(decoding: $0, as: UTF8.self) } ?? "unencodable"
        var guards = ["session": eventAppendSession, "name": trigger.name,
                      "enabled": String(trigger.isEnabled), "execute_once": String(trigger.executeOnce),
                      "recurrences": recurrenceJSON, "end_events": endsJSON, "action_sets": actionJSON,
                      "filter": HomeClawConfig.shared.filterMode,
                      "allowed_ids": (HomeClawConfig.shared.allowedIDs ?? []).sorted().joined(separator: ",")]
        if let predicate = trigger.predicate {
            guards["predicate_format"] = predicate.predicateFormat
            guards["predicate_identity"] = String(describing: ObjectIdentifier(predicate))
        } else { guards["predicate_format"] = "nil" }
        return .init(homeID: home.uniqueIdentifier.uuidString, triggerID: trigger.uniqueIdentifier.uuidString,
                     events: events.map(\.event), guards: guards, unsupported: unsupported.sorted())
    }

    // MARK: - Accessory replacement across automations (issue #120)

    /// Plan, and with `apply` perform, moving the write actions an accessory
    /// carries in automation action sets onto one or more replacements.
    ///
    /// Only visible scenes (present in `home.actionSets`) can be written.
    /// Automation-owned hidden sets are always reported `unsupported` with manual
    /// Apple Home steps: the HomeKit daemon refuses third-party writes to them
    /// without Apple's private SPI entitlement (docs/PRIVATE_API.md). Triggers,
    /// conditions, enabled state and recurrence are never touched; visible sets
    /// are edited in place, so their UUIDs survive.
    func migrateAutomationActions(
        oldAccessory oldQuery: String,
        newAccessories newQueries: [String],
        automationID: String?,
        homeID: String?,
        apply: Bool
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            return try DemoFixtures.migrateActions(
                oldAccessory: oldQuery, newAccessories: newQueries, automationID: automationID, apply: apply)
        }
        let home = try resolveHome(homeID: homeID)
        guard !newQueries.isEmpty else {
            throw ControlError.invalidArgument("Provide at least one replacement accessory")
        }

        // Old accessory: the resolver throws on ambiguity (#136). After a physical
        // swap it may already be gone, so a UUID that no longer resolves is still
        // accepted and matched against action rows by UUID.
        // A filtered (restricted) accessory is reported as not found, exactly like
        // every other command; the UUID fallback is only for a lookup miss.
        let hit = try findAccessory(id: oldQuery, homeID: home.uniqueIdentifier.uuidString).map {
            ActionMigration.LookupHit(
                id: $0.uniqueIdentifier.uuidString, name: $0.name, room: $0.room?.name,
                allowed: isAccessoryAllowed($0))
        }
        let old: ActionMigration.OldAccessory
        switch ActionMigration.resolveOld(query: oldQuery, hit: hit) {
        case .resolved(let resolved): old = resolved
        case .restricted, .notFound: throw ControlError.accessoryNotFound(oldQuery)
        }

        var replacements: [HMAccessory] = []
        for query in newQueries {
            guard let accessory = try findAccessory(id: query, homeID: home.uniqueIdentifier.uuidString),
                  isAccessoryAllowed(accessory) else {
                throw ControlError.accessoryNotFound(query)
            }
            guard accessory.uniqueIdentifier.uuidString.caseInsensitiveCompare(old.id) != .orderedSame else {
                throw ControlError.invalidArgument("'\(query)' is the accessory being replaced")
            }
            guard !replacements.contains(where: { $0.uniqueIdentifier == accessory.uniqueIdentifier }) else {
                throw ControlError.invalidArgument("Replacement '\(accessory.name)' is listed more than once")
            }
            replacements.append(accessory)
        }
        let newModels = replacements.map(Self.migrationAccessory)

        let triggers: [HMTrigger]
        if let automationID {
            triggers = [try resolveTrigger(id: automationID, in: home)]
        } else {
            triggers = home.triggers
        }

        let visibleIDs = Set(home.actionSets.map(\.uniqueIdentifier))
        var usedBy: [UUID: [ActionMigration.TriggerRef]] = [:]
        for trigger in home.triggers {
            for set in trigger.actionSets {
                usedBy[set.uniqueIdentifier, default: []].append(
                    .init(id: trigger.uniqueIdentifier.uuidString, name: trigger.name))
            }
        }

        var liveSets: [String: HMActionSet] = [:]
        var liveActions: [String: HMAction] = [:]
        var automations: [ActionMigration.AutomationSnapshot] = []
        for trigger in triggers {
            var sets: [ActionMigration.ActionSetSnapshot] = []
            for set in trigger.actionSets {
                liveSets[set.uniqueIdentifier.uuidString] = set
                for action in set.actions { liveActions[action.uniqueIdentifier.uuidString] = action }
                let (rows, other) = Self.migrationRows(set)
                sets.append(.init(
                    id: set.uniqueIdentifier.uuidString, name: set.name,
                    visible: visibleIDs.contains(set.uniqueIdentifier), rows: rows,
                    nonWriteActionCount: other, usedBy: usedBy[set.uniqueIdentifier] ?? []))
            }
            let summary = AccessoryModel.triggerSummary(trigger, homeName: home.name, home: home)
            let type = summary["trigger_type"] as? String ?? "unknown"
            automations.append(.init(
                id: trigger.uniqueIdentifier.uuidString,
                name: trigger.name,
                enabled: trigger.isEnabled,
                triggerType: type,
                triggerSummary: summary["event_summary"] as? String ?? type,
                triggerUsesOldAccessory: Self.triggerWatches(trigger, accessoryID: old.id),
                actionSets: sets))
        }
        let plans = ActionMigration.plan(automations: automations, old: old, replacements: newModels)

        // Visible scenes that use the old accessory but no automation: reported so
        // nothing is silently missed; `update-scene` covers them.
        var unattached: [(id: String, name: String, actionCount: Int)] = []
        if automationID == nil {
            for set in home.actionSets where usedBy[set.uniqueIdentifier] == nil {
                let count = Self.migrationRows(set).rows.filter { ActionMigration.isOld($0, old.id) }.count
                if count > 0 { unattached.append((set.uniqueIdentifier.uuidString, set.name, count)) }
            }
        }

        let warnings = ActionMigration.warnings(old: old, plans: plans)

        guard apply else {
            return ActionMigration.report(
                home: home.name, old: old, replacements: newModels, automationFilter: automationID,
                plans: plans, unattachedScenes: unattached, applyResults: nil, warnings: warnings)
        }

        // Rollback metadata goes out before any write: in the log here, and in
        // every set's `rollback` block of the result.
        let toApply = ActionMigration.setsToApply(plans)
        for plan in toApply {
            let rollback = plan.rollback.map(ActionMigration.json)
            if let data = try? JSONSerialization.data(withJSONObject: rollback, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                AppLogger.homekit.info(
                    "[\(home.name)] migrate-actions rollback for '\(plan.name)' (\(plan.actionSetID)): \(text, privacy: .public)")
            }
        }

        var results: [String: ActionMigration.ApplyResult] = [:]
        var failed = false
        for plan in toApply {
            if failed {
                results[plan.actionSetID] = .init(
                    status: .skipped, addedActions: [], removedActionIDs: [], verification: nil, error: nil,
                    note: "Skipped after an earlier set failed")
                continue
            }
            let result = await applyMigration(
                plan, in: home, liveSets: liveSets, liveActions: liveActions, replacements: replacements)
            if result.status != .applied || result.verification?.verified != true || result.error != nil { failed = true }
            results[plan.actionSetID] = result
        }

        AppLogger.homekit.info(
            "[\(home.name)] migrate-actions applied \(results.values.filter { $0.status == .applied }.count) of \(toApply.count) visible set(s)")
        return ActionMigration.report(
            home: home.name, old: old, replacements: newModels, automationFilter: automationID,
            plans: plans, unattachedScenes: unattached, applyResults: results, warnings: warnings)
    }

    /// Mutate one visible set in place: add the new actions, then remove the old
    /// ones, then re-read the set and verify it holds exactly the planned actions.
    /// A failure stops here and reports what was already written.
    private func applyMigration(
        _ plan: ActionMigration.SetPlan,
        in home: HMHome,
        liveSets: [String: HMActionSet],
        liveActions: [String: HMAction],
        replacements: [HMAccessory]
    ) async -> ActionMigration.ApplyResult {
        var added: [String] = []
        var removed: [String] = []
        func failure(_ message: String) -> ActionMigration.ApplyResult {
            .init(status: .failed, addedActions: added, removedActionIDs: removed, verification: nil, error: message,
                  note: added.isEmpty && removed.isEmpty ? "Nothing was written" : "Partially written; see rollback")
        }
        guard let set = liveSets[plan.actionSetID],
              home.actionSets.contains(where: { $0.uniqueIdentifier == set.uniqueIdentifier }) else {
            return failure("Action set is no longer a visible scene")
        }
        let triggersBefore = Set(home.triggers.filter { $0.actionSets.contains(set) }.map(\.uniqueIdentifier))

        do {
            for addition in plan.additions {
                guard let source = liveActions[addition.sourceActionID] as? HMCharacteristicWriteAction<NSCopying>,
                      let characteristic = replacements
                        .first(where: { $0.uniqueIdentifier.uuidString == addition.accessoryID })?
                        .services.first(where: { $0.uniqueIdentifier.uuidString == addition.serviceID })?
                        .characteristics.first(where: { $0.uniqueIdentifier.uuidString == addition.characteristicID })
                else {
                    return failure("Lost track of \(addition.accessoryName) \(addition.characteristicName)")
                }
                // Copy the old action's exact target value object rather than
                // re-parsing its display form.
                guard let target = source.targetValue as? (NSCopying & NSObjectProtocol) else {
                    return failure("Target value for \(addition.characteristicName) is not copyable")
                }
                let action = HMCharacteristicWriteAction(characteristic: characteristic, targetValue: target)
                try await homeKitAsync { set.addAction(action, completionHandler: $0) }
                added.append(action.uniqueIdentifier.uuidString)
            }
            for row in plan.removals {
                guard let action = liveActions[row.actionID] else {
                    return failure("Lost track of old action \(row.actionID)")
                }
                try await homeKitAsync { set.removeAction(action, completionHandler: $0) }
                removed.append(row.actionID)
            }
        } catch {
            return failure(error.localizedDescription)
        }

        // Re-read the set from home.actionSets after the completion handlers.
        guard let reread = home.actionSets.first(where: { $0.uniqueIdentifier == set.uniqueIdentifier }) else {
            return failure("Action set disappeared from home.actionSets after the write")
        }
        let (rows, other) = Self.migrationRows(reread)
        let verification = ActionMigration.verify(
            expected: plan.expected,
            actual: rows.map { .init(characteristicID: $0.characteristicID, value: $0.value) })
        var problems: [String] = []
        if !verification.verified { problems.append("The scene does not contain exactly the planned actions") }
        if other != plan.nonWriteActionCount {
            problems.append("Non-write action count changed from \(plan.nonWriteActionCount) to \(other)")
        }
        let triggersAfter = Set(home.triggers.filter { $0.actionSets.contains(reread) }.map(\.uniqueIdentifier))
        if triggersAfter != triggersBefore {
            problems.append("The automations using this scene changed during the write")
        }
        return .init(
            status: .applied, addedActions: added, removedActionIDs: removed, verification: verification,
            error: problems.isEmpty ? nil : problems.joined(separator: "; "), note: nil)
    }

    private static func migrationAccessory(_ accessory: HMAccessory) -> ActionMigration.Accessory {
        .init(
            id: accessory.uniqueIdentifier.uuidString,
            name: accessory.name,
            room: accessory.room?.name,
            services: accessory.services.map { service in
                .init(
                    id: service.uniqueIdentifier.uuidString,
                    name: service.name,
                    type: service.serviceType,
                    characteristics: service.characteristics.map { c in
                        .init(
                            id: c.uniqueIdentifier.uuidString,
                            type: c.characteristicType,
                            name: CharacteristicMapper.name(for: c.characteristicType),
                            writable: c.properties.contains(HMCharacteristicPropertyWritable))
                    },
                    index: AccessoryModel.serviceLabelIndex(of: service))
            })
    }

    /// Plain rows for a set's characteristic write actions, plus the count of
    /// any other kind of action.
    private static func migrationRows(_ set: HMActionSet) -> (rows: [ActionMigration.ActionRow], other: Int) {
        var rows: [ActionMigration.ActionRow] = []
        var other = 0
        for action in set.actions {
            guard let write = action as? HMCharacteristicWriteAction<NSCopying> else {
                other += 1
                continue
            }
            let characteristic = write.characteristic
            let service = characteristic.service
            let accessory = service?.accessory
            rows.append(.init(
                actionID: action.uniqueIdentifier.uuidString,
                accessoryID: accessory?.uniqueIdentifier.uuidString ?? "",
                accessoryName: accessory?.name ?? "Unknown",
                room: accessory?.room?.name,
                serviceID: service?.uniqueIdentifier.uuidString,
                serviceName: service?.name,
                serviceType: service?.serviceType,
                characteristicID: characteristic.uniqueIdentifier.uuidString,
                characteristicType: characteristic.characteristicType,
                characteristicName: CharacteristicMapper.name(for: characteristic.characteristicType),
                value: ActionMigration.Value(any: write.targetValue)))
        }
        return (rows, other)
    }

    /// Whether an automation's trigger events watch the given accessory.
    private static func triggerWatches(_ trigger: HMTrigger, accessoryID: String) -> Bool {
        guard let event = trigger as? HMEventTrigger else { return false }
        return event.events.contains { e in
            let characteristic: HMCharacteristic?
            if let c = e as? HMCharacteristicEvent<NSCopying> { characteristic = c.characteristic }
            else if let t = e as? HMCharacteristicThresholdRangeEvent { characteristic = t.characteristic }
            else { characteristic = nil }
            return characteristic?.service?.accessory?.uniqueIdentifier.uuidString
                .caseInsensitiveCompare(accessoryID) == .orderedSame
        }
    }

    // MARK: - Private Helpers

    /// Outcome of matching a user-supplied automation identifier against a
    /// list of candidates. Generic so the demo fixtures and the HomeKit path
    /// share one matching contract.
    enum IdentifierMatch<T> {
        case found(T)
        case ambiguous([T])
        case notFound
    }

    /// Match `query` against candidates by UUID first (case-insensitive: UUIDs
    /// emitted by `automations list` are uppercase, but callers may lowercase
    /// them), then by exact name (case-insensitive). A UUID hit always wins over
    /// a name hit. More than one name hit is `.ambiguous` rather than silently
    /// taking whichever trigger HomeKit happens to enumerate first.
    nonisolated static func matchIdentifier<T>(
        _ query: String,
        in candidates: [T],
        id: (T) -> String,
        name: (T) -> String
    ) -> IdentifierMatch<T> {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return .notFound }
        if let byID = candidates.first(where: { id($0).caseInsensitiveCompare(needle) == .orderedSame }) {
            return .found(byID)
        }
        let byName = candidates.filter { name($0).localizedCaseInsensitiveCompare(needle) == .orderedSame }
        switch byName.count {
        case 0: return .notFound
        case 1: return .found(byName[0])
        default: return .ambiguous(byName)
        }
    }

    /// Render ambiguity candidates as "name (UUID)" lines for error messages.
    nonisolated static func formatCandidates(_ pairs: [(name: String, id: String)]) -> String {
        pairs.map { "  - \($0.name) (\($0.id))" }.joined(separator: "\n")
    }

    /// Resolve any HMTrigger subclass (event, timer, ...) by UUID or unique name.
    /// This is the single resolver for every automation command, so anything
    /// `automations list` emits (it iterates all of `home.triggers`) resolves here.
    /// Throws `.triggerNotFound` or `.ambiguousTrigger`.
    private func resolveTrigger(id: String, in home: HMHome) throws -> HMTrigger {
        switch Self.matchIdentifier(
            id, in: home.triggers, id: { $0.uniqueIdentifier.uuidString }, name: { $0.name })
        {
        case .found(let trigger):
            return trigger
        case .ambiguous(let matches):
            throw ControlError.ambiguousTrigger(
                id, Self.formatCandidates(matches.map { ($0.name, $0.uniqueIdentifier.uuidString) }))
        case .notFound:
            throw ControlError.triggerNotFound(id)
        }
    }

    /// Resolve a trigger that must be an HMEventTrigger (predicate / event
    /// characteristic operations). Uses the same resolver as every other
    /// automation command, so a timer automation gets a clear "wrong trigger
    /// type" error instead of "not found".
    private func resolveEventTrigger(
        id: String, in home: HMHome, operation: String, detail: String? = nil
    ) throws -> HMEventTrigger {
        let trigger = try resolveTrigger(id: id, in: home)
        if let event = trigger as? HMEventTrigger { return event }
        let kind = trigger is HMTimerTrigger
            ? "a timer automation (HMTimerTrigger)"
            : "a \(String(describing: type(of: trigger))) automation"
        var message = "Automation '\(trigger.name)' (\(trigger.uniqueIdentifier.uuidString)) is \(kind); " +
            "\(operation) only applies to event automations (HMEventTrigger)."
        if let detail { message += " " + detail }
        throw ControlError.unsupportedTriggerType(message)
    }

    private func findInputEventCharacteristic(
        on accessory: HMAccessory,
        serviceIndex: Int?
    ) throws -> HMCharacteristic {
        let targetService = try Self.selectInputEventService(
            from: accessory.services,
            accessoryName: accessory.name,
            serviceIndex: serviceIndex,
            serviceType: { $0.serviceType },
            labelIndex: { service in
                guard let indexChar = service.characteristics.first(where: {
                    $0.characteristicType == CharacteristicMapper.serviceLabelIndexType
                }), let value = indexChar.value as? NSNumber else { return nil }
                return value.intValue
            }
        )

        // Find the input_event characteristic on the selected service
        guard let inputEvent = targetService.characteristics.first(where: {
            $0.characteristicType == HMCharacteristicTypeInputEvent
        }) else {
            throw ControlError.characteristicNotFound(
                "input_event not found on '\(accessory.name)' button service"
            )
        }

        return inputEvent
    }

    /// Resolve button services using plain values so selection can be tested without
    /// constructing HomeKit objects. Doorbells carry input_event on their Doorbell
    /// service; camera, motion and other services must never become button targets.
    nonisolated static func selectInputEventService<T>(
        from services: [T],
        accessoryName: String,
        serviceIndex: Int?,
        serviceType: (T) -> String,
        labelIndex: (T) -> Int?
    ) throws -> T {
        let candidates = services.filter {
            let type = serviceType($0)
            return type == HMServiceTypeStatelessProgrammableSwitch || type == HMServiceTypeDoorbell
        }
        let indices = candidates.compactMap(labelIndex)
        let available = indices.map(String.init).joined(separator: ", ")
        let pick = pickService(from: candidates) { service in
            guard let serviceIndex else { return true }
            return labelIndex(service) == serviceIndex
        }
        switch pick {
        case .found(let service):
            return service
        case .noCandidates:
            throw ControlError.serviceNotFound(
                "'\(accessoryName)' has no programmable switch or doorbell services"
            )
        case .noMatch:
            let requested = serviceIndex.map(String.init) ?? "unspecified"
            throw ControlError.serviceNotFound(
                "No button with service_index \(requested) on '\(accessoryName)'. Available: \(available)"
            )
        case .ambiguous(let matches):
            if let serviceIndex {
                throw ControlError.serviceNotFound(
                    "'\(accessoryName)' has \(matches.count) button services with service_index \(serviceIndex); cannot select a unique button"
                )
            }
            let hasUniqueIndex = indices.contains { index in indices.filter { $0 == index }.count == 1 }
            let hint = hasUniqueIndex
                ? "Specify --service-index using a unique ServiceLabelIndex (\(available))"
                : "No unique service_index is available"
            throw ControlError.serviceNotFound(
                "'\(accessoryName)' has \(matches.count) button services. \(hint)"
            )
        }
    }

    /// Validate create-time bounds against what the trigger characteristic reports.
    ///
    /// `AutomationThreshold` owns the rules; this adapter supplies the HomeKit metadata it
    /// needs and reports failures in the `ControlError` vocabulary the socket and CLI already
    /// surface.
    ///
    /// Takes the reported values rather than the `HMCharacteristic` itself: a characteristic
    /// cannot be constructed in a test, so every refusal below would otherwise be reachable only
    /// on a live home. The caller passes `characteristic.metadata` and the notification
    /// property.
    ///
    /// Without metadata there is no range, format or valid-value list to check a bound against,
    /// and HomeKit happily writes an out-of-range threshold that then never fires, so each gap
    /// is refused rather than guessed at.
    static func thresholdBounds(
        min: String?,
        max: String?,
        format: String?,
        minimum: NSNumber?,
        maximum: NSNumber?,
        valid: [NSNumber]?,
        supportsEventNotification: Bool,
        label: String
    ) throws -> AutomationThreshold.Bounds {
        // `HMCharacteristicThresholdRangeEvent`'s initializer raises an Objective-C exception
        // for a characteristic that does not publish events, so refuse before constructing it.
        guard supportsEventNotification else {
            throw ControlError.invalidArgument(
                "'\(label)' does not publish event notifications for a threshold trigger, so "
                    + "one created on it could never fire."
            )
        }
        guard let format else {
            throw ControlError.invalidArgument(
                "'\(label)' reports no characteristic metadata, so its numeric range cannot be "
                    + "verified. Retry once the accessory is reachable."
            )
        }
        do {
            return try AutomationThreshold.bounds(
                min: min, max: max, format: format,
                minimum: minimum, maximum: maximum, valid: valid, label: label
            )
        } catch let failure as AutomationThreshold.Failure {
            throw ControlError.invalidArgument(failure.errorDescription ?? "Invalid threshold bounds.")
        }
    }

    /// Finds a characteristic by its human-readable name on any service of the accessory.
    private func findTriggerCharacteristic(
        on accessory: HMAccessory,
        characteristicName: String
    ) throws -> HMCharacteristic {
        guard let charType = CharacteristicMapper.characteristicType(forName: characteristicName) else {
            throw ControlError.characteristicNotFound("Unknown characteristic: '\(characteristicName)'")
        }
        for service in accessory.services {
            if let char = service.characteristics.first(where: { $0.characteristicType == charType }) {
                return char
            }
        }
        throw ControlError.characteristicNotFound(
            "'\(accessory.name)' has no '\(characteristicName)' characteristic"
        )
    }

    private func resolveHome(homeID: String?) throws -> HMHome {
        guard let home = filteredHomes(homeID: homeID).first else {
            throw ControlError.homeNotFound(homeID ?? "default")
        }
        return home
    }

    private func homeKitAsync(_ block: @escaping (@Sendable @escaping (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            block { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
    }

    private func findRoom(id: String, in home: HMHome) -> HMRoom? {
        if let room = home.rooms.first(where: { $0.uniqueIdentifier.uuidString == id }) {
            return room
        }
        return home.rooms.first(where: { $0.name.localizedCaseInsensitiveCompare(id) == .orderedSame })
    }

    private func findZone(id: String, in home: HMHome) -> HMZone? {
        if let zone = home.zones.first(where: { $0.uniqueIdentifier.uuidString == id }) {
            return zone
        }
        return home.zones.first(where: { $0.name.localizedCaseInsensitiveCompare(id) == .orderedSame })
    }

    struct SceneImportTarget<Target> {
        let target: Target
        let accessoryName: String
        let type: String
        let writable: Bool
        let format: String?
        let validValues: [NSNumber]?
        var minimum: Double? = nil
        var maximum: Double? = nil
        var step: Double? = nil
    }

    /// Preflight every row before returning any actions to the scene writer.
    static func prepareSceneImport<Target>(
        _ actions: [[String: String]],
        resolve: ([String: String], Int, String, inout [String]) throws -> SceneImportTarget<Target>?
    ) throws -> (actions: [(target: Target, value: NSCopying & NSObjectProtocol)], warnings: [String]) {
        var resolved: [(target: Target, value: NSCopying & NSObjectProtocol)] = []
        var warnings: [String] = []
        for (offset, action) in actions.enumerated() {
            guard let property = action["property"] ?? action["characteristic"], let raw = action["value"] else {
                warnings.append("Skipping action with missing fields: \(action)")
                continue
            }
            guard let target = try resolve(action, offset, property, &warnings) else { continue }
            let characteristic = CharacteristicMapper.name(for: target.type)
            guard target.writable else {
                throw ControlError.characteristicNotWritable("Action \(offset + 1): \(characteristic) on \(target.accessoryName)")
            }
            guard let value = parseActionValue(
                raw, property: characteristic,
                format: target.format, validValues: target.validValues,
                minimum: target.minimum, maximum: target.maximum, step: target.step
            ) else {
                if CharacteristicMapper.hvacModes[target.type] != nil {
                    throw ControlError.writeFailed(
                        "Action \(offset + 1): unsupported HVAC value '\(raw)' for \(property) on \(target.accessoryName)")
                }
                warnings.append("Cannot parse value '\(raw)' for \(property) on \(target.accessoryName)")
                continue
            }
            resolved.append((target.target, value))
        }
        return (resolved, warnings)
    }

    func importScene(
        name: String,
        homeName: String? = nil,
        actions: [[String: String]],
        dryRun: Bool = false
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.importScene(name: name, actions: actions, dryRun: dryRun) }
        let home = try resolveHome(homeID: homeName)

        // Resolve each action to an accessory + characteristic + value
        typealias Target = (accessory: HMAccessory, characteristic: HMCharacteristic)
        let (actionsWithTargets, warnings) = try Self.prepareSceneImport(actions) {
            action, offset, property, warnings -> SceneImportTarget<Target>? in
            let accessory: HMAccessory
            switch resolveActionAccessory(from: action, in: home) {
            case .found(let a):
                accessory = a
            case .notFound(let identifier, let roomName):
                warnings.append("Accessory not found: \(identifier)" + (roomName.map { " in \($0)" } ?? ""))
                return nil
            case .ambiguous(let error):
                // Fail the whole command, before any write: skipping would let an
                // import create a scene missing this action, or let an update drop
                // the existing action it can't match.
                throw error
            case .missingReference:
                warnings.append("Skipping action with no accessory reference: \(action)")
                return nil
            }

            // A bad or unmatched service selector throws instead of skipping: an
            // import would silently lose the action, and an update would remove the
            // existing action on that service.
            guard let (characteristic, selectorWarning) = try resolveRowCharacteristic(
                property: property, on: accessory, row: action, rowLabel: "Action \(offset + 1)", forWrite: true
            ) else {
                warnings.append("Characteristic '\(property)' not found on \(accessory.name)")
                return nil
            }
            if let selectorWarning { warnings.append(selectorWarning) }

            return SceneImportTarget(
                target: (accessory: accessory, characteristic: characteristic),
                accessoryName: accessory.name, type: characteristic.characteristicType,
                writable: characteristic.properties.contains(HMCharacteristicPropertyWritable),
                format: characteristic.metadata?.format, validValues: characteristic.metadata?.validValues,
                minimum: characteristic.metadata?.minimumValue?.doubleValue,
                maximum: characteristic.metadata?.maximumValue?.doubleValue,
                step: characteristic.metadata?.stepValue?.doubleValue
            )
        }
        let resolvedActions = actionsWithTargets.map { action in
            (accessory: action.target.accessory, characteristic: action.target.characteristic, value: action.value as Any)
        }

        try Self.rejectDuplicateTargets(resolvedActions, context: "Scene '\(name)'")

        if dryRun {
            return [
                "dry_run": true,
                "name": name,
                "home": home.name,
                "resolved_actions": resolvedActions.count,
                "warnings": warnings,
                "actions": resolvedActions.map { action in
                    AccessoryModel.addingServiceSelector(to: [
                        "accessory": action.accessory.name,
                        "accessory_id": action.accessory.uniqueIdentifier.uuidString,
                        "room": action.accessory.room?.name ?? "Default Room",
                        "characteristic": CharacteristicMapper.name(for: action.characteristic.characteristicType),
                        "value": "\(action.value)",
                    ], for: action.characteristic)
                },
            ] as [String: Any]
        }

        // Create the action set
        let actionSet = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HMActionSet, Error>) in
            home.addActionSet(withName: name) { actionSet, error in
                if let error { continuation.resume(throwing: error) }
                else if let actionSet { continuation.resume(returning: actionSet) }
                else { continuation.resume(throwing: ControlError.writeFailed("Failed to create scene: \(name)")) }
            }
        }

        // Add each action
        var addedCount = 0
        for resolved in resolvedActions {
            let writeAction = HMCharacteristicWriteAction(
                characteristic: resolved.characteristic,
                targetValue: resolved.value as! NSCopying & NSObjectProtocol
            )
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                actionSet.addAction(writeAction) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            addedCount += 1
        }

        AppLogger.homekit.info("[\(home.name)] Imported scene '\(name)' with \(addedCount) action(s)")

        return [
            "created": true,
            "name": actionSet.name,
            "home": home.name,
            "action_count": addedCount,
            "warnings": warnings,
        ] as [String: Any]
    }

    @MainActor
    final class SceneUpdates {
        private var writing: Set<UUID> = []

        func run<Result>(
            id: UUID, name: String, dryRun: Bool,
            preview: (String?) -> Result, write: () async throws -> Result
        ) async throws -> Result {
            if dryRun {
                let warning = writing.contains(id)
                    ? "An update is in progress for this scene. This preview may reflect partially applied changes."
                    : nil
                return preview(warning)
            }
            guard writing.insert(id).inserted else {
                throw ControlError.writeFailed("An update is already in progress for scene '\(name)'")
            }
            defer { writing.remove(id) }
            return try await write()
        }
    }

    private let sceneUpdates = SceneUpdates()

    /// Adds or updates requested actions on a scene in place, preserving its UUID
    /// so any automations that reference the scene continue to work.
    /// Lookup by UUID first, then by case-insensitive name.
    func updateScene(
        nameOrID: String,
        homeName: String? = nil,
        actions: [[String: String]],
        dryRun: Bool = false,
        replace: Bool
    ) async throws -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode {
            guard let result = try DemoFixtures.updateScene(
                id: nameOrID, home: homeName, actions: actions, dryRun: dryRun, replace: replace
            ) else {
                throw ControlError.accessoryNotFound("Scene not found: \(nameOrID)")
            }
            return result
        }
        let targetHomes: [HMHome]
        if let homeName {
            targetHomes = homes.filter {
                $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(homeName) == .orderedSame
                    || $0.name.localizedCaseInsensitiveCompare(homeName) == .orderedSame
            }
            guard targetHomes.count == 1 else {
                throw ControlError.invalidArgument("Home '\(homeName)' must identify exactly one home. Use a home UUID.")
            }
        } else {
            targetHomes = filteredHomes(homeID: nil)
        }

        let visible = targetHomes.flatMap { home in home.actionSets.map { (scene: $0, home: home) } }
        let byID = visible.filter { $0.scene.uniqueIdentifier.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame }
        let matches = byID.isEmpty
            ? visible.filter { $0.scene.name.localizedCaseInsensitiveCompare(nameOrID) == .orderedSame }
            : byID
        guard matches.count <= 1 else {
            throw ControlError.invalidArgument("Scene '\(nameOrID)' matches multiple scenes. Use a scene UUID.")
        }
        guard let (actionSet, home) = matches.first else {
            // A hidden, trigger-owned scene (e.g. an auto-generated close-all bound
            // to a Pico button) resolves via get-scene but lives under the trigger,
            // not home.actionSets — so update-scene can't edit it in place. Point the
            // user at the tool that CAN detach it instead of a bare "not found".
            for home in targetHomes {
                let isHidden = allActionSets(in: home).contains { entry in
                    entry.hidden
                        && (entry.actionSet.uniqueIdentifier.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame
                            || entry.actionSet.name.localizedCaseInsensitiveCompare(nameOrID) == .orderedSame)
                }
                if isHidden {
                    throw ControlError.invalidArgument(
                        "'\(nameOrID)' is a hidden trigger-owned scene and can't be edited with update-scene. "
                            + "Use 'automations rewire <automation> --remove-scene \(nameOrID)' to detach it from its button."
                    )
                }
            }
            throw ControlError.accessoryNotFound("Scene not found: \(nameOrID)")
        }

        let oldActions = Array(actionSet.actions)
        let oldWriteActions = oldActions.compactMap { $0 as? HMCharacteristicWriteAction<NSCopying> }
        let existingValues = Dictionary(
            oldWriteActions.map { ($0.characteristic.uniqueIdentifier, $0.targetValue) },
            uniquingKeysWith: { first, _ in first }
        )
        let (resolvedActions, warnings) = try resolveActions(
            actions, in: home, sceneName: actionSet.name, existingValues: existingValues
        )

        return try await sceneUpdates.run(
            id: actionSet.uniqueIdentifier, name: actionSet.name, dryRun: dryRun
        ) { warning in
            return [
                "dry_run": true,
                "name": actionSet.name,
                "id": actionSet.uniqueIdentifier.uuidString,
                "home": home.name,
                "existing_action_count": actionSet.actions.count,
                "resolved_actions": resolvedActions.count,
                "warnings": warnings + (warning.map { [$0] } ?? []),
                "actions": resolvedActions.map { action in
                    AccessoryModel.addingServiceSelector(to: [
                        "accessory": action.accessory.name,
                        "accessory_id": action.accessory.uniqueIdentifier.uuidString,
                        "room": action.accessory.room?.name ?? "Default Room",
                        "characteristic": CharacteristicMapper.name(for: action.characteristic.characteristicType),
                        "value": "\(action.value)",
                    ], for: action.characteristic)
                },
            ] as [String: Any]
        } write: {
            try await applySceneUpdate(
                actionSet: actionSet, home: home, oldActions: oldActions, oldWriteActions: oldWriteActions,
                resolvedActions: resolvedActions, warnings: warnings, replace: replace
            )
        }
    }

    private func applySceneUpdate(
        actionSet: HMActionSet, home: HMHome, oldActions: [HMAction],
        oldWriteActions: [HMCharacteristicWriteAction<NSCopying>],
        resolvedActions: [(accessory: HMAccessory, characteristic: HMCharacteristic, value: Any)],
        warnings: [String], replace: Bool
    ) async throws -> [String: Any] {
        var additions: [(accessory: HMAccessory, characteristic: HMCharacteristic, value: Any)] = []
        var targetUpdates: [(
            action: HMCharacteristicWriteAction<NSCopying>,
            previousValue: NSCopying,
            desiredValue: NSCopying
        )] = []

        for resolved in resolvedActions {
            let existingAction = oldWriteActions.first {
                $0.characteristic.uniqueIdentifier == resolved.characteristic.uniqueIdentifier
            }
            guard let existingAction else {
                additions.append(resolved)
                continue
            }

            let previousObject = existingAction.targetValue as AnyObject
            let desiredObject = resolved.value as AnyObject
            guard previousObject !== desiredObject,
                  (previousObject as? NSObjectProtocol)?.isEqual(desiredObject) != true else { continue }

            targetUpdates.append((
                action: existingAction,
                previousValue: existingAction.targetValue,
                desiredValue: resolved.value as! NSCopying
            ))
        }

        let desiredCharacteristicIDs = Set(resolvedActions.map { $0.characteristic.uniqueIdentifier })
        let removals = replace ? oldActions.filter { action in
            guard let writeAction = action as? HMCharacteristicWriteAction<NSCopying> else {
                return true
            }
            return !desiredCharacteristicIDs.contains(writeAction.characteristic.uniqueIdentifier)
        } : []

        var addedActions: [HMAction] = []
        var appliedTargetUpdates: [(
            action: HMCharacteristicWriteAction<NSCopying>,
            previousValue: NSCopying
        )] = []
        var removedActions: [HMAction] = []
        do {
            for resolved in additions {
                let writeAction = HMCharacteristicWriteAction(
                    characteristic: resolved.characteristic,
                    targetValue: resolved.value as! NSCopying & NSObjectProtocol
                )
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    actionSet.addAction(writeAction) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                addedActions.append(writeAction)
            }

            for update in targetUpdates {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    update.action.updateTargetValue(update.desiredValue) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                appliedTargetUpdates.append((update.action, update.previousValue))
            }

            for action in removals {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    actionSet.removeAction(action) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                removedActions.append(action)
            }
        } catch {
            // Roll back each completed delta so a partial failure leaves the
            // scene behaving as it did before the update.
            for action in removedActions {
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    actionSet.addAction(action) { _ in continuation.resume() }
                }
            }
            for update in appliedTargetUpdates.reversed() {
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    update.action.updateTargetValue(update.previousValue) { _ in continuation.resume() }
                }
            }
            for action in addedActions {
                try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    actionSet.removeAction(action) { _ in continuation.resume() }
                }
            }
            throw error
        }
        let addedCount = addedActions.count
        let removedCount = removedActions.count

        AppLogger.homekit.info(
            "[\(home.name)] Updated scene '\(actionSet.name)': added \(addedCount), updated \(appliedTargetUpdates.count), removed \(removedCount)")

        return [
            "updated": true,
            "name": actionSet.name,
            "id": actionSet.uniqueIdentifier.uuidString,
            "home": home.name,
            "removed_action_count": removedCount,
            "added_action_count": addedCount,
            "updated_action_count": appliedTargetUpdates.count,
            "warnings": warnings,
        ] as [String: Any]
    }

    // MARK: - Scene Management Helpers

    /// Result of resolving an action's accessory reference against a home.
    enum ActionAccessoryLookup {
        case found(HMAccessory)
        case notFound(identifier: String, room: String?)
        /// Name (and room, if given) matched several visible accessories.
        case ambiguous(ControlError)
        case missingReference
    }

    /// Resolve an action dictionary to a live HMAccessory in the given home.
    ///
    /// Scene updates require a supplied `accessory_id` to match exactly.
    /// Without an ID, `accessory` must resolve uniquely by UUID or name,
    /// optionally scoped by `room`. Imports may also use this fallback
    /// when an exported ID no longer exists.
    func resolveActionAccessory(from action: [String: String], in home: HMHome, requireExactID: Bool = false) -> ActionAccessoryLookup {
        if let uuid = action["accessory_id"],
           let found = home.accessories.first(where: {
               $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(uuid) == .orderedSame
           }) {
            return .found(found)
        }

        if requireExactID, let id = action["accessory_id"] {
            return .notFound(identifier: id, room: nil)
        }

        guard let identifier = action["accessory"] else {
            return .missingReference
        }

        if let found = home.accessories.first(where: {
            $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(identifier) == .orderedSame
        }) {
            return .found(found)
        }

        let roomName = action["room"]
        do {
            if let found = try findAccessoryByName(identifier, room: roomName, in: home) {
                return .found(found)
            }
        } catch let error as ControlError {
            return .ambiguous(error)
        } catch {
            return .notFound(identifier: identifier, room: roomName)
        }
        return .notFound(identifier: identifier, room: roomName)
    }

    /// Find an accessory by name and optional room within a specific home.
    /// Throws `.ambiguousAccessory` when the name (and room, if given) still
    /// matches more than one visible accessory.
    private func findAccessoryByName(_ name: String, room roomName: String?, in home: HMHome) throws -> HMAccessory? {
        let matches = home.accessories.filter { accessory in
            guard accessory.name.localizedCaseInsensitiveCompare(name) == .orderedSame else { return false }
            guard let roomName else { return true }
            return accessory.room?.name.localizedCaseInsensitiveCompare(roomName) == .orderedSame
        }
        return try uniqueAccessory(named: name, among: matches)
    }

    /// Resolve each row to the canonical (operator, value) shape live would write. Demo mode
    /// stores rows as given, so without this a `"<30"` value persists as a literal while the
    /// live path stores `< 30`.
    static func normalizedConditionRows(_ rows: [[String: String]]) -> [[String: String]] {
        rows.map { row in
            var normalized = row
            if case let .ok(comparison, value) = ConditionComparison.resolve(
                explicitOperator: row["operator"], value: row["value"] ?? "") {
                normalized["operator"] = comparison.apiValue
                normalized["value"] = value
            }
            return normalized
        }
    }

    /// Reject a create request whose trigger arguments contradict each other.
    ///
    /// A threshold trigger replaces the equality event, so `trigger_value` and bounds cannot
    /// both be supplied, and a bound without a characteristic describes nothing. Checked
    /// before either the demo or the live branch, so both reject the same call with the same
    /// message — the native MCP handler and the socket both rely on this being enforced here
    /// rather than in each entry point.
    ///
    /// Returns whether the request is a threshold create.
    @discardableResult
    static func validateTriggerRequest(
        characteristic: String?,
        triggerValue: String?,
        thresholdMin: String?,
        thresholdMax: String?
    ) throws -> Bool {
        let wantsThreshold = thresholdMin != nil || thresholdMax != nil
        guard wantsThreshold else { return false }
        guard characteristic != nil else {
            throw ControlError.invalidArgument(
                "'threshold_min' and 'threshold_max' need 'characteristic': a threshold "
                    + "describes the value range of the watched characteristic."
            )
        }
        guard triggerValue == nil else {
            throw ControlError.invalidArgument(
                "'trigger_value' and 'threshold_min'/'threshold_max' are mutually exclusive: "
                    + "a threshold trigger replaces the equality event."
            )
        }
        return true
    }

    /// The trigger kind a demo create reports.
    ///
    /// A characteristic create is a threshold when bounds were supplied, and a button create
    /// never is, whatever else is passed. Extracted so the selection can be tested: demo mode
    /// is gated on an environment variable read at launch.
    static func demoTriggerTypeName(isButton: Bool, wantsThreshold: Bool) -> String {
        isButton ? "button" : (wantsThreshold ? "threshold" : "characteristic")
    }

    /// Normalize the bounds a demo create echoes.
    ///
    /// Demo accessories carry no metadata, so only the numeric and ordering rules run here;
    /// the values echoed back are the parsed ones, because that is what the live path reports
    /// after it writes. Extracted from the demo branch so this rewrite is testable: demo mode
    /// comes from an environment variable read once at launch, so a test cannot enter the
    /// branch itself.
    static func demoThresholdBounds(
        min: String?,
        max: String?,
        label: String
    ) throws -> (min: String?, max: String?) {
        do {
            let bounds = try AutomationThreshold.bounds(
                min: min, max: max, format: nil, minimum: nil, maximum: nil, valid: nil, label: label
            )
            return (bounds.min?.stringValue, bounds.max?.stringValue)
        } catch let failure as AutomationThreshold.Failure {
            // Report it the way the live path does, so a demo preview and a real create of the
            // same bad bound fail with the same wording.
            throw ControlError.invalidArgument(failure.errorDescription ?? "Invalid threshold bounds.")
        }
    }

    /// Validate condition-row shapes that need no home graph, so demo mode refuses the same
    /// malformed operator input the live path refuses. Accessory existence, characteristic
    /// resolution and operand typing still require the real home and are checked later.
    static func validateConditionRowShapes(_ rows: [[String: String]]) throws {
        for row in rows {
            let property = (row["property"] ?? row["characteristic"] ?? "").trimmingCharacters(in: .whitespaces)
            let label = property.isEmpty ? "condition" : "'\(property)'"
            switch ConditionComparison.resolve(explicitOperator: row["operator"], value: row["value"] ?? "") {
            case let .ok(comparison, value):
                guard !value.isEmpty else {
                    // Only blame the operator when the caller actually named one, or wrote a
                    // bare operator as the value. A plain row with a missing value is a
                    // different mistake, and "operator '==' but no value" about a row that
                    // never named an operator sends the caller looking in the wrong place.
                    let namedOperator = row["operator"] != nil
                        || ConditionComparison.splitValuePrefix(row["value"] ?? "") != nil
                    if namedOperator {
                        throw ControlError.invalidArgument(
                            "Condition for \(label) has operator '\(comparison.apiValue)' but no value"
                        )
                    }
                    throw ControlError.invalidArgument(
                        "Condition for \(label) must have a non-empty value"
                    )
                }
                if let message = ConditionComparison.booleanTokenRejection(comparison, value: value, property: property) {
                    throw ControlError.invalidArgument(message)
                }
            case let .unknownOperator(operatorText):
                throw ControlError.invalidArgument(
                    "Unknown condition operator '\(operatorText)'. Allowed: "
                        + ConditionComparison.allowedOperatorsDescription + "."
                )
            case let .conflict(comparison, conflictValue):
                throw ControlError.invalidArgument(
                    "Condition for \(label) names operator '\(comparison.apiValue)' but its value "
                        + "'\(conflictValue)' also starts with a comparison; "
                        + "pass the bare value (for example '30')."
                )
            }
        }
    }

    /// Reject an ordered comparison whose operand is not numeric.
    ///
    /// `parseActionValue` maps "1"/"0"/"true"/"on" to a bool for any property it does not
    /// classify as numeric, so `power < 1` would otherwise become `power < true`; and on a
    /// boolean characteristic even `power < 50` yields a gate that can never do what was
    /// asked. HomeKit accepts both predicates and the automation silently misbehaves, which
    /// is worse than refusing the write. Equality and inequality on booleans stay allowed.
    private static func validateConditionOperand(
        _ comparison: ConditionComparison,
        parsed: NSCopying & NSObjectProtocol,
        property: String,
        characteristic: HMCharacteristic
    ) throws {
        if let message = conditionOperandRejection(
            comparison, parsed: parsed, property: property, format: characteristic.metadata?.format) {
            throw ControlError.invalidArgument(message)
        }
    }

    /// HomeKit metadata formats whose values are numbers, so ordered comparisons mean
    /// something. Everything else (bool, string, data, tlv8, …) only supports == / !=.
    nonisolated static let numericCharacteristicFormats: Set<String> = [
        HMCharacteristicMetadataFormatFloat, HMCharacteristicMetadataFormatInt,
        HMCharacteristicMetadataFormatUInt8, HMCharacteristicMetadataFormatUInt16,
        HMCharacteristicMetadataFormatUInt32, HMCharacteristicMetadataFormatUInt64,
    ]

    /// Properties `parseActionValue` always treats as numeric — "0"/"1" are never read as
    /// booleans for these. Also the fallback evidence that a property is numeric when a
    /// characteristic reports no metadata.
    nonisolated static let knownNumericProperties: Set<String> = [
        "target_position", "current_position", "brightness", "hue", "saturation",
        "color_temperature", "target_temperature", "rotation_speed", "battery_level",
        "volume", "volume_control_type", "rotation_direction", "position_state",
        "current_tilt_angle", "target_tilt_angle", "swing_mode",
        "target_fan_state", "current_fan_state",
        "current_heating_cooling", "target_heating_cooling",
        "current_heater_cooler_state", "target_heater_cooler_state",
        "heating_threshold", "cooling_threshold",
        "current_humidity", "target_humidity", "current_light_level",
        "charging_state", "lock_current_state", "lock_target_state",
        "current_door_state", "target_door_state", "contact_state",
        "security_system_current_state", "security_system_target_state",
    ]

    /// Plain-value core of `validateConditionOperand`, so it is testable without an
    /// `HMCharacteristic` (which has no public initializer). Returns the error message,
    /// or nil when the comparison is acceptable.
    ///
    /// Only an ordered comparison is checked. It is allowed only when the characteristic
    /// is known to be numeric: a numeric metadata format, or — when the characteristic
    /// reports no metadata at all — a property `parseActionValue` classifies as numeric.
    /// Unknown metadata is otherwise refused rather than trusted, because HomeKit accepts
    /// `power < 50` as a predicate and the automation then silently never does what was
    /// asked. A boolean operand is refused even on a numeric characteristic.
    nonisolated static func conditionOperandRejection(
        _ comparison: ConditionComparison,
        parsed: NSCopying & NSObjectProtocol,
        property: String,
        format: String?
    ) -> String? {
        guard comparison.requiresNumericOperand else { return nil }
        let advice = "use a numeric characteristic (for example current_light_level) for a threshold."
        if let format {
            if format == HMCharacteristicMetadataFormatBool {
                return "Operator '\(comparison.apiValue)' needs a numeric characteristic, but '\(property)' is on/off. "
                    + "On/off characteristics only support == and !=; " + advice
            }
            if !numericCharacteristicFormats.contains(format) {
                return "Operator '\(comparison.apiValue)' needs a numeric characteristic, but '\(property)' has "
                    + "format '\(format)'. Non-numeric characteristics only support == and !=; " + advice
            }
        } else if !knownNumericProperties.contains(property.lowercased()) {
            return "Operator '\(comparison.apiValue)' needs a numeric characteristic, but '\(property)' reports "
                + "no format metadata, so it cannot be confirmed numeric. Use == or !=, or " + advice
        }
        if let number = parsed as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return "Operator '\(comparison.apiValue)' needs a numeric value, but '\(property)' resolved "
                + "'\(number)' to a boolean. On/off characteristics only support == and !=; " + advice
        }
        // The legacy parser also accepts NaN, infinities and overflowing decimals.
        // Reject them for thresholds while leaving equality's early return unchanged.
        if let number = parsed as? NSNumber, !number.doubleValue.isFinite {
            return "Operator '\(comparison.apiValue)' needs a finite numeric value for '\(property)'."
        }
        return nil
    }

    /// Integer operand for a condition on a numeric-format characteristic, or nil to fall
    /// back to `parseActionValue`. That parser reads "0"/"1" as booleans for any property
    /// outside `knownNumericProperties`, so `current_temperature < 0` would otherwise
    /// become `< false`. The characteristic's metadata is the authority, not the list.
    nonisolated static func numericConditionOperand(_ raw: String, format: String?) -> NSNumber? {
        guard let format, numericCharacteristicFormats.contains(format),
              let integer = Int(raw.trimmingCharacters(in: .whitespaces)) else { return nil }
        return NSNumber(value: integer)
    }

    /// Metadata-driven numeric operand, but only for a comparison that needs one.
    ///
    /// Extracted so the gate itself is testable: removing the `requiresNumericOperand` condition
    /// would silently restore the pre-fix behaviour for equality rows, and nothing else would
    /// notice.
    nonisolated static func orderedNumericConditionOperand(
        _ raw: String, format: String?, comparison: ConditionComparison
    ) -> NSNumber? {
        guard comparison.requiresNumericOperand else { return nil }
        return numericConditionOperand(raw, format: format)
    }

    /// Parse a condition operand.
    ///
    /// Only an ordered comparison consults the characteristic's numeric metadata, because only
    /// there does `parseActionValue`'s boolean coercion of "0"/"1" produce a gate that can never
    /// match. An equality condition keeps the exact operand it always had, so a pre-existing
    /// `occupancy_detected == 1` row is still written as a boolean, not silently turned into a
    /// number comparison.
    private func parseConditionValue(
        _ raw: String,
        property: String,
        characteristic: HMCharacteristic,
        comparison: ConditionComparison
    ) -> (NSCopying & NSObjectProtocol)? {
        Self.parseConditionValue(
            raw, property: property, characteristicType: characteristic.characteristicType,
            format: characteristic.metadata?.format, comparison: comparison
        )
    }

    static func parseConditionValue(
        _ raw: String, property: String, characteristicType: String,
        format: String?, comparison: ConditionComparison
    ) -> (NSCopying & NSObjectProtocol)? {
        let canonicalProperty = CharacteristicMapper.name(for: characteristicType)
        if CharacteristicMapper.isSecurityState(canonicalProperty) {
            return CharacteristicMapper.securityStateValue(raw, property: canonicalProperty)
        }
        if let number = orderedNumericConditionOperand(raw, format: format, comparison: comparison) {
            return number
        }
        if CharacteristicMapper.hvacModes[characteristicType] != nil {
            // Numeric operands compare against a mode; they need not represent a mode themselves.
            let token = raw.trimmingCharacters(in: .whitespaces)
            if let integer = Int(token) { return NSNumber(value: integer) }
            if let number = Double(token) { return NSNumber(value: number) }
        }
        return parseActionValue(raw, property: property)
    }

    /// Parse a human-readable action value back to an NSCopying-conforming type.
    /// Handles: ON/OFF, percentages (85%), temperatures (45.5deg), mireds (400mireds),
    /// lock states (Locked/Unlocked), and bare numbers.
    static func parseActionValue(
        _ raw: String, property: String, format: String? = nil, validValues: [NSNumber]? = nil,
        minimum: Double? = nil, maximum: Double? = nil, step: Double? = nil
    ) -> (NSCopying & NSObjectProtocol)? {
        let propertyName = CharacteristicMapper.name(for: property.uppercased()).lowercased()
        // Security systems are observable only, including scene and automation actions.
        guard !CharacteristicMapper.isSecurityState(propertyName) else { return nil }
        if let type = CharacteristicMapper.characteristicType(forName: propertyName),
           CharacteristicMapper.hvacModes[type] != nil {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let value: NSNumber
            if let digits = AutomationThreshold.integerText(token), let integer = Int(digits) {
                value = NSNumber(value: integer)
            } else if token.lowercased().contains("0x"), let hex = AutomationThreshold.finiteNumber(token),
                      let integer = Int(exactly: hex) {
                value = NSNumber(value: integer)
            } else if let mode = CharacteristicMapper.namedHVACMode(token, characteristicType: type) {
                value = NSNumber(value: mode)
            } else {
                return nil
            }
            let number = value.doubleValue
            guard validValues?.contains(value) != false,
                  minimum.map({ number >= $0 }) != false,
                  maximum.map({ number <= $0 }) != false else { return nil }
            if let step, step > 0 {
                // Step offsets are measured from the advertised minimum, or zero without one.
                let offset = (number - (minimum ?? 0)) / step
                guard abs(offset - offset.rounded()) <= 1e-9 else { return nil }
            }
            return value
        }
        if format == HMCharacteristicMetadataFormatString { return raw as NSString }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)

        // Properties that are always numeric — never interpret "0"/"1" as boolean
        let requiresNumericValue = Self.knownNumericProperties.contains(propertyName)
        let isNumericProperty = requiresNumericValue
            || format.map { Self.numericCharacteristicFormats.contains($0) } == true

        let word = trimmed.uppercased()
        switch word {
        case "ON", "TRUE", "OFF", "FALSE":
            let isOn = word == "ON" || word == "TRUE"
            if !isNumericProperty { return NSNumber(value: isOn) }

            // Known numeric properties retain their own vocabulary, even for
            // two-state enums such as locks. Active is a documented on/off enum.
            let isBinaryEnum = validValues.map { Set($0.map(\.doubleValue)) == [0, 1] }
                ?? (propertyName == "active")
            guard !requiresNumericValue, isBinaryEnum else { return nil }
            return NSNumber(value: isOn ? 1 : 0)
        case "1" where !isNumericProperty: return NSNumber(value: true)
        case "0" where !isNumericProperty: return NSNumber(value: false)
        default: break
        }

        // Lock states
        switch trimmed.lowercased() {
        case "locked": return NSNumber(value: 1)
        case "unlocked": return NSNumber(value: 0)
        default: break
        }

        // Percentage: "85%"
        if trimmed.hasSuffix("%"), let n = Double(trimmed.dropLast()) {
            return NSNumber(value: n)
        }

        // Temperature: "45.5deg"
        if trimmed.lowercased().hasSuffix("deg"), let n = Double(trimmed.dropLast(3)) {
            return NSNumber(value: n)
        }

        // Color temperature in mireds: "400mireds"
        if trimmed.lowercased().hasSuffix("mireds"), let n = Double(trimmed.dropLast(6)) {
            return NSNumber(value: n)
        }

        // Bare integer
        if let n = Int(trimmed) {
            return NSNumber(value: n)
        }

        // Bare double
        if let n = Double(trimmed) {
            return NSNumber(value: n)
        }

        return nil
    }

    // MARK: - Search

    func searchAccessories(query: String, category: String? = nil, homeID: String? = nil) async -> [[String: Any]] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.searchAccessories(query: query, category: category) }
        let lowercasedQuery = query.lowercased()
        let targetHomes = filteredHomes(homeID: homeID)

        // Pre-compute enrichment data for display names and aliases
        let allFiltered = targetHomes.flatMap { filterAccessories($0.accessories) }
        let displayNames = DeviceMap.computeDisplayNames(for: allFiltered)

        var results: [HMAccessory] = []
        for home in targetHomes {
            for accessory in home.accessories {
                // Existing matches
                let nameMatch = accessory.name.lowercased().contains(lowercasedQuery)
                let roomMatch = accessory.room?.name.lowercased().contains(lowercasedQuery) ?? false
                let catName = CharacteristicMapper.inferredCategoryName(for: accessory)
                let catMatch = catName.contains(lowercasedQuery)

                // New matches
                let semanticType = DeviceMap.inferSemanticType(for: accessory)
                let semanticMatch = semanticType.rawValue.contains(lowercasedQuery)

                let displayName = displayNames[accessory.uniqueIdentifier] ?? accessory.name
                let displayNameMatch = displayName.lowercased().contains(lowercasedQuery)

                let manufacturerMatch =
                    accessory.manufacturer?.lowercased().contains(lowercasedQuery) ?? false

                let aliases = DeviceMap.generateAliases(
                    accessory: accessory, semanticType: semanticType,
                    category: catName, accessories: allFiltered
                )
                let aliasMatch = aliases.contains { $0.contains(lowercasedQuery) }

                if nameMatch || roomMatch || catMatch || semanticMatch || displayNameMatch
                    || manufacturerMatch || aliasMatch
                {
                    results.append(accessory)
                }
            }
        }

        // Filter by category if specified
        if let category {
            results = results.filter {
                ServiceDiscovery.matchesCategory(
                    category, accessoryCategory: CharacteristicMapper.inferredCategoryName(for: $0),
                    services: AccessoryModel.discoveryServices(of: $0)
                )
            }
        }

        let filtered = filterAccessories(results)
        let roomZones = buildRoomZoneLookup(for: targetHomes)
        let bridgeMetadata = BridgeMetadata(homes: targetHomes, isAccessoryVisible: isAccessoryAllowed, isReachable: reportedReachability)

        let output = filtered.map { accessory in
            let id = accessory.uniqueIdentifier
            let semanticType = DeviceMap.inferSemanticType(for: accessory)
            let zone: String? = accessory.room.flatMap { roomZones[$0.uniqueIdentifier] }
            return AccessoryModel.accessorySummary(
                accessory,
                cachedState: cache.cachedState(for: id.uuidString),
                zone: zone,
                displayName: displayNames[id],
                semanticType: semanticType.rawValue,
                bridge: bridgeMetadata.bridgeSummary(for: accessory),
                bridgedAccessoryIDs: bridgeMetadata.bridgedAccessoryIDs(for: accessory),
                reachable: reportedReachability(of: accessory)
            )
        }
        if cache.isStale { Task { await warmCache() } }
        return output
    }

    // MARK: - Device Map

    func deviceMap(homeID: String? = nil) async -> [String: Any] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.deviceMap() }
        let targetHomes = filteredHomes(homeID: homeID)
        let result = DeviceMap.buildMap(
            homes: targetHomes, filter: filterAccessories, cache: cache, isReachable: reportedReachability
        )
        if cache.isStale { Task { await warmCache() } }
        return result
    }

    // MARK: - Unfiltered (Settings UI)

    /// Returns ALL accessories across all homes, ignoring filter settings.
    /// Used by the settings UI to populate the device checkbox list.
    func listAllAccessories() async -> [[String: Any]] {
        await waitForReady()
        if Self.isDemoMode { return DemoFixtures.allAccessoriesWithHome() }
        refreshSavedReferences()
        let bridgeMetadata = BridgeMetadata(homes: homes, isReachable: reportedReachability)
        return homes.flatMap { home in
            home.accessories.map { accessory in
                let id = accessory.uniqueIdentifier.uuidString
                var dict: [String: Any] = [
                    "id": id,
                    "name": accessory.name,
                    "category": CharacteristicMapper.inferredCategoryName(for: accessory),
                    "reachable": reportedReachability(of: accessory),
                    "home_name": home.name,
                    "home_id": home.uniqueIdentifier.uuidString,
                ]
                if let room = accessory.room {
                    dict["room"] = room.name
                }
                let homeDisplayName = AccessoryModel.computeHomeAppDisplayName(
                    for: accessory, roomName: accessory.room?.name)
                if homeDisplayName != accessory.name {
                    dict["home_display_name"] = homeDisplayName
                }
                if let cachedState = cache.cachedState(for: id), !cachedState.isEmpty {
                    dict["state"] = cachedState
                }
                if let bridge = bridgeMetadata.bridgeSummary(for: accessory) {
                    dict["bridge"] = bridge
                }
                let bridgedAccessoryIDs = bridgeMetadata.bridgedAccessoryIDs(for: accessory)
                if !bridgedAccessoryIDs.isEmpty {
                    dict["is_bridge"] = true
                    dict["bridged_accessory_count"] = bridgedAccessoryIDs.count
                }
                return dict
            }
        }
    }

    // MARK: - Menu Data

    /// Kept separate from CLI/MCP policy. Rechecked on a menu invocation as well
    /// as in the snapshot so changing device selection cannot use a stale item.
    private func menuSceneDisabledReason(_ actionSet: HMActionSet, in home: HMHome) -> String? {
        let config = HomeClawConfig.shared
        guard config.filterMode == "allowlist" else { return nil }
        let knownIDs = Set(home.accessories.map { $0.uniqueIdentifier.uuidString })
        let targets: [String?] = actionSet.actions.map { action in
            guard let write = action as? HMCharacteristicWriteAction<NSCopying>,
                  let accessory = write.characteristic.service?.accessory,
                  knownIDs.contains(accessory.uniqueIdentifier.uuidString)
            else { return nil }
            return accessory.uniqueIdentifier.uuidString
        }
        return MenuScenePolicy.disabledReason(actionAccessoryIDs: targets, allowedIDs: config.allowedIDs)
    }

    /// Builds a complete snapshot of the current home's rooms, accessories, and scenes
    /// for the menu bar. Reads only from the in-memory cache — no async I/O.
    func buildMenuData() -> [String: Any] {
        guard homesReady else { return ["ready": false] }
        if Self.isDemoMode { return DemoFixtures.menuData() }

        let targetHomes = filteredHomes(homeID: nil)
        guard let selectedHome = targetHomes.first else {
            return ["ready": true, "selected_home": "", "homes": [], "scenes": [], "rooms": []]
        }
        let bridgeMetadata = BridgeMetadata(homes: [selectedHome], isAccessoryVisible: isAccessoryAllowed, isReachable: reportedReachability)

        let homesList: [[String: Any]] = homes.map { home in
            [
                "id": home.uniqueIdentifier.uuidString,
                "name": home.name,
                "is_selected": home.uniqueIdentifier == selectedHome.uniqueIdentifier,
            ]
        }

        let scenesList: [[String: Any]] = selectedHome.actionSets
            .map { scene in
                var summary = AccessoryModel.sceneSummary(scene)
                if let reason = menuSceneDisabledReason(scene, in: selectedHome) {
                    summary["menu_disabled_reason"] = reason
                }
                return summary
            }
            .sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }

        // Category priority: controllable items first, then status-only
        let categoryOrder: [String: Int] = [
            "lightbulb": 0, "switch": 1, "outlet": 2, "fan": 3,
            "air_purifier": 4, "valve": 5, "window_covering": 6,
            "thermostat": 10, "lock": 11, "door": 12, "garage_door": 13,
            "camera": 14, "doorbell": 15, "security_system": 16,
            "sensor": 20, "programmable_switch": 21,
        ]

        let roomsList: [[String: Any]] = selectedHome.rooms.compactMap { room in
            let filtered = filterAccessories(room.accessories)
            guard !filtered.isEmpty else { return nil }
            let accessories: [[String: Any]] = filtered
                .map { accessory in
                    let id = accessory.uniqueIdentifier.uuidString
                    var summary = AccessoryModel.accessorySummary(
                        accessory,
                        cachedState: cache.cachedState(for: id),
                        bridge: bridgeMetadata.bridgeSummary(for: accessory),
                        bridgedAccessoryIDs: bridgeMetadata.bridgedAccessoryIDs(for: accessory),
                        reachable: reportedReachability(of: accessory)
                    )
                    summary["homekit_reachable"] = accessory.isReachable
                    return summary
                }
                .sorted { a, b in
                    let catA = a["category"] as? String ?? "other"
                    let catB = b["category"] as? String ?? "other"
                    let orderA = categoryOrder[catA] ?? 50
                    let orderB = categoryOrder[catB] ?? 50
                    if orderA != orderB { return orderA < orderB }
                    return (a["name"] as? String ?? "") < (b["name"] as? String ?? "")
                }
            return [
                "name": room.name,
                "accessories": accessories,
            ]
        }
        .sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }

        var data: [String: Any] = [
            "ready": true,
            "selected_home": selectedHome.name,
            "homes": homesList,
            "scenes": scenesList,
            "rooms": roomsList,
        ]

        let cb = WebhookCircuitBreaker.shared
        if cb.state != .closed {
            data["webhookCircuit"] = [
                "state": cb.state.rawValue,
                "softTripCount": cb.softTripCount,
                "remainingSeconds": cb.remainingCooldownSeconds,
                "totalDropped": cb.totalDroppedCount,
            ] as [String: Any]
        }

        return data
    }

    /// Debounced push of menu data via notification. Coalesces rapid updates
    /// (e.g., a scene triggering many accessories) into a single rebuild.
    func scheduleMenuDataPush() {
        menuPushTask?.cancel()
        menuPushTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            NotificationCenter.default.post(name: .homeKitMenuDataDidChange, object: nil)
        }
    }

    /// Safety net for late accessory hydration. `HMHomeManager` reports homes (and
    /// their action sets) before `home.accessories` fully populates, and it does not
    /// always re-fire `homeManagerDidUpdateHomes` once they do — leaving the menu
    /// showing scenes but no devices. When we become ready with zero accessories,
    /// re-warm and re-push a few times so the menu fills in on its own, then stop
    /// once accessories appear. The push happens BEFORE the hydrated check so the
    /// tick that observes hydration also refreshes the menu — otherwise the menu
    /// would stay on the empty snapshot until some other refresh path ran. A
    /// genuinely empty home just pushes the same empty snapshot a few times and stops.
    private func scheduleAccessoryHydrationRetry() {
        hydrationRetryTask?.cancel()
        hydrationRetryTask = Task { @MainActor in
            for delaySeconds in [2, 4, 8] {
                try? await Task.sleep(for: .seconds(delaySeconds))
                if Task.isCancelled { return }
                AppLogger.homekit.info("Accessory hydration retry: re-warming + re-pushing menu (\(self.totalAccessoryCount) accessory(ies))")
                await warmCache()
                scheduleMenuDataPush()
                if totalAccessoryCount > 0 { return }  // hydrated and pushed — done
            }
        }
    }

    // MARK: - Cache

    /// Warms the cache by reading interesting values from all filtered accessories.
    /// Skips unreachable devices (retains their last known cached values).
    func warmCache() async {
        guard !isWarmingCache else { return }
        isWarmingCache = true
        defer { isWarmingCache = false }

        // Accessories can load after their home. Match saved ids before filtering.
        refreshSavedReferences()
        readAccessoryIDs = []
        // This reads the recovered ones, so the loop below does not read them too.
        if !recoveredAccessoryIDs.isEmpty { Task { await warmRecoveredAccessories() } }
        let start = Date()
        let allAccessories = homes.flatMap(\.accessories)
        let filtered = filterAccessories(allAccessories)
        let currentHash = exposedDeviceHash

        // If device set changed, invalidate stale entries
        if !cache.deviceHashMatches(currentHash) {
            cache.invalidateValues()
            AppLogger.homekit.info("Device set changed, cache invalidated")
        }

        var warmedCount = 0
        for accessory in filtered {
            let id = accessory.uniqueIdentifier.uuidString
            guard accessory.isReachable, !recoveredAccessoryIDs.contains(id), readAccessoryIDs.insert(id).inserted
            else { continue }

            var state: [String: String] = [:]
            await warm(accessory) { _, name, value in state[name] = value ?? "--" }
            if !state.isEmpty {
                cache.setValues(for: id, state: state)
            }
            warmedCount += 1
            // Yield between accessories so other MainActor work (socket requests, UI) can run
            await Task.yield()
        }

        // Some may have been exposed again meanwhile. `warmRecoveredAccessories` reads those.
        cache.markWarmed(deviceHash: exposedDeviceHash)
        let elapsed = Date().timeIntervalSince(start)
        AppLogger.homekit.info(
            "Cache warmed: \(warmedCount)/\(filtered.count) accessories in \(String(format: "%.1f", elapsed))s"
        )
        scheduleMenuDataPush()
    }

    /// Reads the interesting values of an accessory and subscribes to their changes. Reports each
    /// value once it is read, or nil if the accessory gave none and HomeKit holds none.
    private func warm(_ accessory: HMAccessory, report: (HMCharacteristic, String, String?) -> Void) async {
        for service in accessory.services {
            for characteristic in service.characteristics {
                let name = CharacteristicMapper.name(for: characteristic.characteristicType)
                guard AccessoryModel.isInterestingState(name) else { continue }
                let succeeded = await readValueWithTimeout(characteristic).succeeded
                if succeeded { missingFirstValues.remove(characteristic.uniqueIdentifier) }
                report(characteristic, name, succeeded || characteristic.value != nil
                    ? CharacteristicMapper.formatValue(characteristic.value, for: characteristic.characteristicType)
                    : nil)
                // Subscribe to push notifications so the delegate callback fires
                // when the value changes externally (e.g. Home app, physical switch).
                // Without this, only security accessories (locks, doors) push updates.
                if !characteristic.isNotificationEnabled {
                    try? await characteristic.enableNotification(true)
                }
            }
        }
    }

    /// Extracts interesting state from an accessory after a live read and updates the cache.
    private func updateCacheFromAccessory(
        _ accessory: HMAccessory,
        readReport: AccessoryReadReport? = nil
    ) {
        var state: [String: String] = [:]
        for service in accessory.services {
            for characteristic in service.characteristics {
                let name = CharacteristicMapper.name(for: characteristic.characteristicType)
                if AccessoryModel.isInterestingState(name) {
                    if let readReport,
                       readReport.attestation(for: characteristic.uniqueIdentifier)?.succeeded
                           != true
                    {
                        continue
                    }
                    if characteristic.value != nil { missingFirstValues.remove(characteristic.uniqueIdentifier) }
                    state[name] = CharacteristicMapper.formatValue(
                        characteristic.value, for: characteristic.characteristicType
                    )
                }
            }
        }
        if !state.isEmpty {
            // A partial refresh must not erase last-known values for the
            // characteristics whose reads failed, so merge rather than replace.
            if readReport != nil {
                cache.mergeValues(for: accessory.uniqueIdentifier.uuidString, state: state)
            } else {
                cache.setValues(for: accessory.uniqueIdentifier.uuidString, state: state)
            }
            cache.save()
        }
    }

    /// Force-refreshes the cache. Returns stats for the socket command.
    func refreshCache() async -> [String: Any] {
        await warmCache()
        return [
            "cached_accessories": cache.cachedAccessoryCount,
            "is_stale": cache.isStale,
            "last_warmed": cache.lastWarmedString as Any,
        ]
    }

    // MARK: - Value Reading

    /// Refreshes supported readable values before serializing accessory detail.
    /// Skip unmapped vendor UUIDs so an unrelated vendor read cannot fail
    /// the sweep. Their rows are kept, without a live-read attestation.
    private func readSupportedValues(for accessory: HMAccessory) async -> AccessoryReadReport {
        var report = AccessoryReadReport()
        var readable: [(characteristic: HMCharacteristic, isState: Bool, isMetadata: Bool)] = []
        for service in accessory.services {
            for characteristic in service.characteristics {
                guard characteristic.properties.contains(HMCharacteristicPropertyReadable) else { continue }
                let type = characteristic.characteristicType
                let name = CharacteristicMapper.name(for: type)
                let mapped = name != type
                guard AccessoryReadReport.requiresLiveRead(characteristicType: type, isMapped: mapped) else {
                    report.skipUnmapped(characteristicID: characteristic.uniqueIdentifier)
                    continue
                }
                let isMetadata = service.serviceType == HMServiceTypeAccessoryInformation
                    || Self.recoveryMetadataNames.contains(name)
                let isState = !isMetadata && (AccessoryModel.isInterestingState(name)
                    || (mapped && CharacteristicMapper.isWebhookRelevant(name)))
                readable.append((characteristic, isState, isMetadata))
            }
        }

        // A bridge can serve accessory information for an offline child.
        // Select the state probe before reading anything in service order.
        var probeID: UUID?
        var recovered = false
        var metadataFallbackID: UUID?
        if !accessory.isReachable, !Task.isCancelled {
            if let probe = readable.first(where: { $0.isState })?.characteristic {
                probeID = probe.uniqueIdentifier
                let attestation = await readDirectValue(probe, accessory: accessory, allowRecovery: true)
                report.record(characteristicID: probe.uniqueIdentifier, attestation: attestation)
                recovered = attestation.succeeded
            }
            if !reportedReachability(of: accessory) {
                metadataFallbackID = readable.first(where: { $0.isMetadata })?.characteristic.uniqueIdentifier
            }
        }

        for row in readable {
            let characteristic = row.characteristic
            let id = characteristic.uniqueIdentifier
            guard id != probeID else { continue }
            let attestation: CharacteristicReadAttestation
            if !Task.isCancelled && (accessory.isReachable || (recovered && reportedReachability(of: accessory))) {
                attestation = await readValueWithTimeout(characteristic)
            } else if !Task.isCancelled && id == metadataFallbackID {
                // Metadata can still be useful, but never proves reachability.
                attestation = await readValueWithTimeout(characteristic, timeout: Self.recoveryReadTimeout)
            } else {
                attestation = .completed(succeeded: false)
            }
            report.record(characteristicID: id, attestation: attestation)
        }
        return report
    }

    private func reportedReachability(of accessory: HMAccessory) -> Bool {
        reachability.reportedReachability(
            accessoryID: accessory.uniqueIdentifier.uuidString, homeKitReachable: accessory.isReachable
        )
    }

    private func readDirectValue(
        _ characteristic: HMCharacteristic, accessory: HMAccessory,
        allowRecovery: Bool, timeout: TimeInterval = HomeKitManager.readTimeout
    ) async -> CharacteristicReadAttestation {
        let reachable = accessory.isReachable
        let wasReportedReachable = reportedReachability(of: accessory)
        let timeout = reachable ? timeout : Self.recoveryReadTimeout
        let result = await reachability.read(
            accessoryID: accessory.uniqueIdentifier.uuidString, homeKitReachable: reachable,
            allowRecovery: allowRecovery, timeout: timeout, onTimeout: { Self.logReadTimeout(timeout) }
        ) { completion in
            Self.startRead(characteristic, completion: completion)
        }
        if wasReportedReachable != reportedReachability(of: accessory) { scheduleMenuDataPush() }
        return result
    }

    private static let recoveryReadTimeout: TimeInterval = 2
    private static let recoveryMetadataNames: Set<String> = [
        "name", "manufacturer", "model", "serial_number", "firmware_version", "hardware_version", "software_version",
    ]

    /// Hard ceiling for a single HomeKit characteristic read.
    private static let readTimeout: TimeInterval = 6

    /// Best-effort refresh of `characteristic.value` with a hard timeout.
    ///
    /// HomeKit's `readValue` can leave its completion handler pending
    /// indefinitely under load (large bridges, many accessories — issue #66).
    /// The async `readValue()` is an auto-imported completion-handler API and
    /// does NOT honor Swift task cancellation, so a structured timeout can't
    /// unblock it — we must use the completion form and race it against a timer.
    /// Because the socket dispatcher serializes on the main actor, one stuck
    /// read otherwise stalls every later request: the "first call fast, later
    /// calls balloon to ~95s / hang" signature in the bug report. A timed-out
    /// read simply leaves the previously cached `characteristic.value` in place.
    ///
    /// The success timestamp is captured inside HomeKit's completion handler.
    /// Timeout/error results carry no observation time, so callers cannot mistake
    /// the unchanged `characteristic.value` for a fresh read.
    @discardableResult
    private func readValueWithTimeout(
        _ characteristic: HMCharacteristic, timeout: TimeInterval = HomeKitManager.readTimeout
    ) async -> CharacteristicReadAttestation {
        await BoundedCharacteristicRead.run(timeout: timeout, onTimeout: { Self.logReadTimeout(timeout) }) {
            Self.startRead(characteristic, completion: $0)
        }
    }

    private nonisolated static func logReadTimeout(_ timeout: TimeInterval) {
        AppLogger.homekit.warning("readValue timed out after \(timeout, format: .fixed(precision: 0))s; serving last-known value")
    }

    private static func startRead(_ characteristic: HMCharacteristic, completion: @escaping @Sendable (Bool) -> Void) {
        characteristic.readValue { error in
            if let error {
                AppLogger.homekit.debug("readValue failed: \(error.localizedDescription, privacy: .public)")
            }
            completion(error == nil)
        }
    }

    // MARK: - Private Helpers

    /// Builds a room UUID → zone name lookup table for enrichment.
    private func buildRoomZoneLookup(for targetHomes: [HMHome]) -> [UUID: String] {
        var roomZones: [UUID: String] = [:]
        for home in targetHomes {
            let zones = DeviceMap.resolveZones(for: home)
            for zone in zones {
                for room in zone.rooms {
                    roomZones[room.uniqueIdentifier] = zone.name
                }
            }
        }
        return roomZones
    }

    private func filterAccessories(_ accessories: [HMAccessory]) -> [HMAccessory] {
        let config = HomeClawConfig.shared
        guard config.filterMode == "allowlist" else { return accessories }
        // No list means nothing was selected, so nothing is exposed.
        let allowed = config.allowedIDs ?? []
        return accessories.filter { allowed.contains($0.uniqueIdentifier.uuidString) }
    }

    private func isAccessoryAllowed(_ accessory: HMAccessory) -> Bool {
        let config = HomeClawConfig.shared
        guard config.filterMode == "allowlist" else { return true }
        return config.allowedIDs?.contains(accessory.uniqueIdentifier.uuidString) == true
    }

    /// Resolve explicit socket selectors to a stable identity before dispatch.
    func resolveSocketHome(_ selector: String) async throws -> String {
        if Self.isDemoMode {
            if DemoFixtures.homeID.caseInsensitiveCompare(selector) == .orderedSame
                || DemoFixtures.homeName.localizedCaseInsensitiveCompare(selector) == .orderedSame {
                return DemoFixtures.homeID
            }
            throw ControlError.homeNotFound(selector)
        }
        await waitForReady()
        return try Self.requireUniqueSocketHome(
            selector, matchingIDs: filteredHomes(homeID: selector).map { $0.uniqueIdentifier.uuidString }
        )
    }

    static func requireUniqueSocketHome(_ selector: String, matchingIDs: [String]) throws -> String {
        guard let id = matchingIDs.first else { throw ControlError.homeNotFound(selector) }
        guard matchingIDs.count == 1 else {
            throw ControlError.invalidArgument("Home '\(selector)' matches multiple homes. Use a home UUID.")
        }
        return id
    }

    private func filteredHomes(homeID: String?) -> [HMHome] {
        Self.selectHomes(
            homes, requested: homeID, preferred: HomeClawConfig.shared.defaultHomeID,
            id: { $0.uniqueIdentifier.uuidString }, name: \.name, isPrimary: \.isPrimary
        )
    }

    /// An explicit selector limits the candidates even when there is only one home.
    /// A stale configured default still falls back to the primary or first home.
    static func selectHomes<Home>(
        _ homes: [Home], requested: String?, preferred: String?,
        id: (Home) -> String, name: (Home) -> String, isPrimary: (Home) -> Bool
    ) -> [Home] {
        func matches(_ selector: String) -> [Home] {
            let byID = homes.filter { id($0).caseInsensitiveCompare(selector) == .orderedSame }
            if !byID.isEmpty { return byID }
            return homes.filter { name($0).localizedCaseInsensitiveCompare(selector) == .orderedSame }
        }

        if let requested {
            guard !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return matches(requested)
        }

        if let preferred {
            let preferredHomes = matches(preferred)
            if !preferredHomes.isEmpty { return preferredHomes }
        }
        return (homes.first(where: isPrimary) ?? homes.first).map { [$0] } ?? []
    }

    private func writeHomes(homeID: String?) throws -> [HMHome] {
        let candidates = filteredHomes(homeID: homeID)
        if let homeID, candidates.isEmpty {
            throw ControlError.homeNotFound(homeID)
        }
        return candidates
    }

    /// Returns the home that contains the given accessory, or nil if not found.
    private func findHome(for accessory: HMAccessory) -> HMHome? {
        homes.first { $0.accessories.contains(where: { $0.uniqueIdentifier == accessory.uniqueIdentifier }) }
    }

    /// Resolve an accessory by UUID (case-insensitive) or exact name. A name that
    /// matches more than one visible accessory throws `.ambiguousAccessory` rather
    /// than acting on whichever HomeKit enumerates first: duplicate names are
    /// common after a re-pair, and every write path resolves through here.
    private func findAccessory(id: String, homeID: String? = nil, forWrite: Bool = false) throws -> HMAccessory? {
        let candidates = forWrite ? try writeHomes(homeID: homeID) : filteredHomes(homeID: homeID)
        let accessories = candidates.flatMap(\.accessories)
        if let byID = accessories.first(where: {
            $0.uniqueIdentifier.uuidString.caseInsensitiveCompare(id) == .orderedSame
        }) {
            return byID
        }
        return try uniqueAccessory(
            named: id, among: accessories.filter { $0.name.localizedCaseInsensitiveCompare(id) == .orderedSame })
    }

    /// Pick the single visible accessory among same-name `matches`. Several visible
    /// matches are ambiguous. Filter-hidden accessories never appear in candidate
    /// lists; a lone hidden match is returned so callers' `isAccessoryAllowed`
    /// check reports it as not found, exactly as before.
    private func uniqueAccessory(named query: String, among matches: [HMAccessory]) throws -> HMAccessory? {
        switch Self.pickVisibleMatch(matches, isVisible: { isAccessoryAllowed($0) }) {
        case .found(let accessory): return accessory
        case .ambiguous(let visible): throw ControlError.ambiguousAccessory(query, Self.accessoryCandidates(visible))
        case .notFound: return nil
        }
    }

    /// Choose among same-name matches: exactly one visible match wins; several
    /// visible matches are ambiguous (and list only visible candidates); with no
    /// visible match, the first hidden one is returned for the caller to reject.
    nonisolated static func pickVisibleMatch<T>(_ matches: [T], isVisible: (T) -> Bool) -> IdentifierMatch<T> {
        let visible = matches.filter(isVisible)
        switch visible.count {
        case 0: return matches.first.map { .found($0) } ?? .notFound
        case 1: return .found(visible[0])
        default: return .ambiguous(visible)
        }
    }

    /// "name (room, UUID)" lines for an accessory ambiguity error.
    private static func accessoryCandidates(_ accessories: [HMAccessory]) -> String {
        formatCandidates(accessories.map { accessory in
            let room = accessory.room?.name ?? "Default Room"
            return ("\(accessory.name) — \(room)", accessory.uniqueIdentifier.uuidString)
        })
    }

    /// Resolves the target of a service-level operation. `id` is an accessory name or
    /// UUID, or the UUID of one of an accessory's services (the per-service `id` in
    /// `get --json`), in which case `service` is that service.
    private func findServiceTarget(id: String, homeID: String?) throws -> (accessory: HMAccessory, service: HMService?)? {
        if let accessory = try findAccessory(id: id, homeID: homeID) {
            return (accessory, nil)
        }
        for home in filteredHomes(homeID: homeID) {
            for accessory in home.accessories {
                if let service = accessory.services.first(where: {
                    $0.uniqueIdentifier.uuidString.localizedCaseInsensitiveCompare(id) == .orderedSame
                }) {
                    return (accessory, service)
                }
            }
        }
        return nil
    }

    /// Picks exactly one service from `candidates` with the service selectors.
    /// Unset selectors match everything, so a lone candidate needs none. Throws when
    /// none or several match, listing the services to pick from.
    private func selectService(
        on accessory: HMAccessory,
        from candidates: [HMService],
        purpose: String,
        type: String?, name: String?, id: String?, index: Int?,
        pickHint: String = "Pass service_name, service_index, or service_id to pick one"
    ) throws -> HMService {
        if let index, index < 1 {
            throw ControlError.invalidArgument("service_index is 1-based; got \(index)")
        }
        func hints(_ services: [HMService]) -> String {
            services.map { ServiceDescriptor($0).selectorHint }.joined(separator: "\n")
        }
        switch Self.pickService(from: candidates, where: { serviceMatches($0, type: type, name: name, id: id, index: index) }) {
        case .found(let service):
            return service
        case .noCandidates:
            throw ControlError.serviceNotFound("'\(accessory.name)' has no service \(purpose)")
        case .noMatch:
            throw ControlError.serviceNotFound(
                """
                No service on '\(accessory.name)' \(purpose) matches the given selectors. Services \(purpose):
                \(hints(candidates))
                """
            )
        case .ambiguous(let matches):
            throw ControlError.ambiguousService(
                """
                '\(accessory.name)' has \(matches.count) services \(purpose). \(pickHint):
                \(hints(matches))
                """
            )
        }
    }

    /// Outcome of choosing one service from a candidate list.
    enum ServicePick<T> {
        case found(T)
        /// The accessory has no service eligible for the operation at all.
        case noCandidates
        /// Eligible services exist, but the selectors excluded all of them.
        case noMatch
        case ambiguous([T])
    }

    /// Choose exactly one of `candidates` that `matches`. Never falls back to the
    /// first candidate: several matches are `.ambiguous`, so a write can't land on
    /// whichever service HomeKit happens to list first.
    nonisolated static func pickService<T>(from candidates: [T], where matches: (T) -> Bool) -> ServicePick<T> {
        if candidates.isEmpty { return .noCandidates }
        let hits = candidates.filter(matches)
        switch hits.count {
        case 0: return .noMatch
        case 1: return .found(hits[0])
        default: return .ambiguous(hits)
        }
    }

    /// Whether a service can be renamed on its own. The Accessory Information service
    /// carries the accessory's identity, not a Home app tile, so it's never a target.
    nonisolated static func isRenamableService(type: String) -> Bool {
        type != HMServiceTypeAccessoryInformation
    }

    /// Identifying details for a single service, used to disambiguate characteristics
    /// that appear on several services of the same accessory (multi-gang switches,
    /// multi-button remotes) and to describe the service a write landed on.
    struct ServiceDescriptor: Equatable, Sendable {
        let name: String
        let type: String
        let id: String
        let index: Int?

        init(_ service: HMService) {
            name = service.name
            type = service.serviceType
            id = service.uniqueIdentifier.uuidString
            index = Self.labelIndex(of: service)
        }

        /// Plain-value initializer, for tests (`HMService` has no public initializer).
        init(name: String, type: String, id: String, index: Int?) {
            self.name = name
            self.type = type
            self.id = id
            self.index = index
        }

        /// The ServiceLabelIndex value, i.e. which physical channel/button this is.
        /// Multi-gang accessories expose it; single-service accessories usually don't.
        static func labelIndex(of service: HMService) -> Int? {
            AccessoryModel.serviceLabelIndex(of: service)
        }

        /// One line describing how to address this specific service.
        var selectorHint: String {
            var parts = ["service_name: \"\(name)\""]
            if let index { parts.append("service_index: \(index)") }
            parts.append("service_id: \(id)")
            parts.append("service_type: \(type)")
            return "  - " + parts.joined(separator: ", ")
        }

        var dictionary: [String: Any] {
            var dict: [String: Any] = ["name": name, "type": type, "id": id]
            if let index { dict["index"] = index }
            return dict
        }
    }

    /// Result of a characteristic lookup, which may be ambiguous.
    enum CharacteristicLookup {
        case found(HMCharacteristic, String, ServiceDescriptor)
        case ambiguous([ServiceDescriptor])
        case notFound
        /// The characteristic exists on the accessory, but the service selectors
        /// excluded every service carrying it. Carries the services that do have it,
        /// so the error can say what the caller could have asked for.
        case noServiceMatched([ServiceDescriptor])
    }

    // MARK: - Service selectors on action and condition rows (#87)

    /// The optional `service_name` / `service_id` / `service_index` keys of one
    /// scene or automation action row, or one condition row. Rows travel as
    /// `[String: String]`, so `service_index` arrives as text and is parsed here.
    struct RowServiceSelector: Equatable, Sendable {
        var name: String?
        var id: String?
        var index: Int?

        var isEmpty: Bool { name == nil && id == nil && index == nil }

        static let keys = ["service_name", "service_id", "service_index"]
    }

    /// Parses a 1-based channel number given as text. Rejects anything that isn't
    /// a whole number of at least 1 (`"two"`, `"1.5"`, `"0"`, `""`), so a typo can't
    /// fall through to "no service matched" or silently drop the selector.
    nonisolated static func parseServiceIndex(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let value = Int(trimmed), value >= 1 else { return nil }
        return value
    }

    /// Reads the service selector keys from a row. `label` names the row in errors
    /// (e.g. `Action 2`). An absent key is "no selector"; a present but empty or
    /// malformed one is an error rather than being ignored.
    nonisolated static func rowServiceSelector(
        from row: [String: String], label: String
    ) throws -> RowServiceSelector {
        func text(_ key: String) throws -> String? {
            guard let raw = row[key] else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                throw ControlError.invalidArgument("\(label): '\(key)' must be non-empty when provided")
            }
            return trimmed
        }
        var selector = RowServiceSelector()
        selector.name = try text("service_name")
        selector.id = try text("service_id")
        if let raw = try text("service_index") {
            guard let index = parseServiceIndex(raw) else {
                throw ControlError.invalidArgument(
                    "\(label): 'service_index' must be a whole number of at least 1, got '\(raw)'")
            }
            selector.index = index
        }
        return selector
    }

    /// What to do when a row's characteristic exists on several services.
    enum RowAmbiguityOutcome: Equatable {
        /// No selector was given: keep the historical first-match result so existing
        /// scene JSON keeps working, but say so (never silently).
        case useFirst(ServiceDescriptor, warning: String)
        /// A selector was given and still matched several services.
        case fail(String)
    }

    /// Decides an ambiguous row lookup. `candidates` are the services carrying the
    /// characteristic, in HomeKit's order (the first is what the pre-#87 resolver
    /// picked). Plain values so the policy is unit-testable.
    nonisolated static func resolveRowAmbiguity(
        _ candidates: [ServiceDescriptor],
        hasSelector: Bool,
        rowLabel: String,
        accessoryName: String,
        property: String,
        requireExact: Bool = false
    ) -> RowAmbiguityOutcome {
        let hints = candidates.map(\.selectorHint).joined(separator: "\n")
        guard !requireExact, !hasSelector, let first = candidates.first else {
            return .fail(
                """
                \(rowLabel): \(candidates.count) services on '\(accessoryName)' match '\(property)'. \
                Add service_id to pick exactly one:
                \(hints)
                """
            )
        }
        return .useFirst(
            first,
            warning: """
                \(rowLabel): '\(property)' on '\(accessoryName)' exists on \(candidates.count) services; \
                used the first ("\(first.name)"). Pass service_name, service_index, or service_id to pick one:
                \(hints)
                """
        )
    }

    /// Error text for a row whose selectors exclude every service carrying the
    /// characteristic.
    nonisolated static func rowSelectorMismatchMessage(
        rowLabel: String, accessoryName: String, property: String, carriers: [ServiceDescriptor]
    ) -> String {
        """
        \(rowLabel): no service on '\(accessoryName)' matches the given selectors. \
        '\(property)' is on:
        \(carriers.map(\.selectorHint).joined(separator: "\n"))
        """
    }

    /// Error text when a row's characteristic is on none of the accessory's
    /// services. Nil for a row without a selector, whose caller decides (scene
    /// import/update skip it with a warning). A row with a selector named a specific
    /// service to write, so it fails instead of being dropped (#87).
    nonisolated static func rowNotFoundError(
        hasSelector: Bool, rowLabel: String, accessoryName: String, property: String
    ) -> String? {
        guard hasSelector else { return nil }
        return "\(rowLabel): '\(property)' is not on any service of '\(accessoryName)', "
            + "so the service selectors can't match. Nothing was changed."
    }

    /// Identity of the thing an action writes: one characteristic type on one
    /// service of one accessory. Two gangs of a dual relay share the accessory and
    /// the property but not the service, so both of their actions survive (#87).
    struct ActionTargetKey: Hashable, Sendable {
        let accessoryID: String
        let serviceID: String
        let characteristicType: String
    }

    /// Offset of the first key that repeats an earlier one, or nil when all differ.
    nonisolated static func firstDuplicateTarget(_ keys: [ActionTargetKey]) -> Int? {
        var seen = Set<ActionTargetKey>()
        for (offset, key) in keys.enumerated() where !seen.insert(key).inserted {
            return offset
        }
        return nil
    }

    /// The target key of a resolved characteristic.
    private static func actionTargetKey(accessory: HMAccessory, characteristic: HMCharacteristic) -> ActionTargetKey {
        ActionTargetKey(
            accessoryID: accessory.uniqueIdentifier.uuidString,
            serviceID: characteristic.service?.uniqueIdentifier.uuidString ?? "",
            characteristicType: characteristic.characteristicType
        )
    }

    /// Rejects a list of resolved actions that writes the same characteristic of the
    /// same service twice. HomeKit can't hold two write actions for one
    /// characteristic in a scene, and which value wins would be arbitrary.
    private static func rejectDuplicateTargets(
        _ actions: [(accessory: HMAccessory, characteristic: HMCharacteristic, value: Any)],
        context: String
    ) throws {
        let keys = actions.map { actionTargetKey(accessory: $0.accessory, characteristic: $0.characteristic) }
        guard let offset = firstDuplicateTarget(keys) else { return }
        let dup = actions[offset]
        let serviceName = dup.characteristic.service?.name ?? "?"
        throw ControlError.invalidArgument(
            "\(context) contains more than one requested action for \(dup.accessory.name)'s "
                + "\(CharacteristicMapper.name(for: dup.characteristic.characteristicType)) characteristic "
                + "on service \"\(serviceName)\". Use service_name, service_index, or service_id to "
                + "target a different service of the same accessory."
        )
    }

    /// Resolves the characteristic an action or condition row targets, honoring the
    /// row's service selectors through `findCharacteristic`.
    ///
    /// - Returns: nil when a row without a selector names a characteristic the
    ///   accessory doesn't have. Otherwise returns the characteristic and an optional
    ///   warning when a caller accepts the first of several matching services.
    /// - Throws: when a selector is invalid, or when an exact row matches multiple targets.
    private func resolveRowCharacteristic(
        property: String, on accessory: HMAccessory, row: [String: String], rowLabel: String,
        forWrite: Bool = false, requireExact: Bool = false
    ) throws -> (characteristic: HMCharacteristic, warning: String?)? {
        let selector = try Self.rowServiceSelector(from: row, label: rowLabel)
        switch findCharacteristic(
            named: property, on: accessory,
            serviceName: selector.name, serviceID: selector.id, serviceIndex: selector.index, requireExact: requireExact
        ) {
        case .found(let characteristic, _, _):
            try Self.validateRowAccess(type: characteristic.characteristicType, property: property, forWrite: forWrite)
            return (characteristic, nil)
        case .notFound:
            if let message = Self.rowNotFoundError(
                hasSelector: !selector.isEmpty, rowLabel: rowLabel,
                accessoryName: accessory.name, property: property
            ) {
                throw ControlError.characteristicNotFound(message)
            }
            return nil
        case .noServiceMatched(let carriers):
            throw ControlError.serviceNotFound(Self.rowSelectorMismatchMessage(
                rowLabel: rowLabel, accessoryName: accessory.name, property: property, carriers: carriers))
        case .ambiguous(let candidates):
            if requireExact && candidates.count == 1 {
                throw ControlError.invalidArgument("\(rowLabel): multiple '\(property)' characteristics match on the same service of '\(accessory.name)'")
            }
            switch Self.resolveRowAmbiguity(
                candidates, hasSelector: !selector.isEmpty,
                rowLabel: rowLabel, accessoryName: accessory.name, property: property, requireExact: requireExact
            ) {
            case .fail(let message):
                throw ControlError.ambiguousService(message)
            case .useFirst(let first, let warning):
                guard case .found(let characteristic, _, _) = findCharacteristic(
                    named: property, on: accessory, serviceID: first.id
                ) else { return nil }
                try Self.validateRowAccess(type: characteristic.characteristicType, property: property, forWrite: forWrite)
                AppLogger.homekit.notice("\(warning, privacy: .public)")
                return (characteristic, warning)
            }
        }
    }

    static func validateRowAccess(type: String, property: String, forWrite: Bool) throws {
        if forWrite && CharacteristicMapper.isSecurityState(CharacteristicMapper.name(for: type)) {
            throw ControlError.characteristicNotWritable(property)
        }
    }

    static func validateControlWrite(type: String, property: String, writable: Bool) throws {
        try validateRowAccess(type: type, property: property, forWrite: true)
        guard writable else { throw ControlError.characteristicNotWritable(property) }
    }

    /// True when `characteristic` is addressed by `name`, given either as its
    /// human-readable name (`power`) or its type UUID.
    private static func characteristic(_ characteristic: HMCharacteristic, matches name: String) -> Bool {
        CharacteristicMapper.name(for: characteristic.characteristicType)
            .localizedCaseInsensitiveCompare(name) == .orderedSame
            || characteristic.characteristicType.localizedCaseInsensitiveCompare(name) == .orderedSame
    }

    /// True when `service` matches every caller-supplied selector. An unset selector
    /// matches everything, so selectors combine with AND.
    ///
    /// `name` also accepts the service's UUID, so a caller that pasted the wrong field
    /// out of the ambiguity error still lands on the right service; `id` matches the
    /// UUID only.
    private func serviceMatches(
        _ service: HMService, type: String?, name: String?, id: String?, index: Int?
    ) -> Bool {
        Self.serviceMatches(
            serviceType: service.serviceType,
            serviceName: service.name,
            serviceUUID: service.uniqueIdentifier.uuidString,
            labelIndex: ServiceDescriptor.labelIndex(of: service),
            type: type, name: name, id: id, index: index
        )
    }

    /// `serviceMatches` over plain values, so the selector rules are unit-testable
    /// (`HMService` has no public initializer).
    nonisolated static func serviceMatches(
        serviceType: String, serviceName: String, serviceUUID: String, labelIndex: Int?,
        type: String?, name: String?, id: String?, index: Int?
    ) -> Bool {
        if let type, serviceType.localizedCaseInsensitiveCompare(type) != .orderedSame {
            return false
        }
        if let id, serviceUUID.localizedCaseInsensitiveCompare(id) != .orderedSame {
            return false
        }
        if let name {
            let matchesName = serviceName.localizedCaseInsensitiveCompare(name) == .orderedSame
            let matchesID = serviceUUID.localizedCaseInsensitiveCompare(name) == .orderedSame
            if !matchesName && !matchesID { return false }
        }
        if let index, labelIndex != index {
            return false
        }
        return true
    }

    /// Find a characteristic on an accessory by human-readable name or UUID.
    ///
    /// The optional `serviceType` / `serviceName` / `serviceID` / `serviceIndex`
    /// selectors narrow the search to one service. Multi-gang switches expose several
    /// services that share a `serviceType`, so `serviceType` alone cannot pick a
    /// channel — `serviceName`, `serviceID`, or `serviceIndex` (ServiceLabelIndex) can.
    ///
    /// Returns `.ambiguous` whenever the surviving matches span more than one service,
    /// rather than silently writing to whichever service happens to come first.
    private func findCharacteristic(
        named name: String,
        on accessory: HMAccessory,
        serviceType: String? = nil,
        serviceName: String? = nil,
        serviceID: String? = nil,
        serviceIndex: Int? = nil,
        requireExact: Bool = false
    ) -> CharacteristicLookup {
        var matches: [(characteristic: HMCharacteristic, humanName: String, service: HMService)] = []

        for service in accessory.services {
            guard serviceMatches(
                service, type: serviceType, name: serviceName, id: serviceID, index: serviceIndex
            ) else { continue }
            for characteristic in service.characteristics
            where Self.characteristic(characteristic, matches: name) {
                matches.append((
                    characteristic,
                    CharacteristicMapper.name(for: characteristic.characteristicType),
                    service
                ))
            }
        }

        guard let first = matches.first else {
            // Distinguish "this accessory has no such characteristic" from "your
            // selectors excluded the service(s) that do have it" — the second one is a
            // fixable mistake and deserves to say so.
            let hadSelector = serviceType != nil || serviceName != nil || serviceID != nil || serviceIndex != nil
            guard hadSelector else { return .notFound }
            let carriers = accessory.services.filter { service in
                service.characteristics.contains { Self.characteristic($0, matches: name) }
            }
            guard !carriers.isEmpty else { return .notFound }
            return .noServiceMatched(carriers.map(ServiceDescriptor.init))
        }

        // With exact resolution each characteristic must be unique. Other callers
        // preserve the first match when multiple rows belong to the same service.
        let distinctServices = Set(matches.map(\.service.uniqueIdentifier))
        guard (requireExact ? matches.count : distinctServices.count) > 1 else {
            return .found(first.characteristic, first.humanName, ServiceDescriptor(first.service))
        }

        var seen: Set<UUID> = []
        let descriptors = matches.compactMap { match -> ServiceDescriptor? in
            guard seen.insert(match.service.uniqueIdentifier).inserted else { return nil }
            return ServiceDescriptor(match.service)
        }
        return .ambiguous(descriptors)
    }
}

// MARK: - HMHomeManagerDelegate

extension HomeKitManager: HMHomeManagerDelegate {
    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in
            homes = manager.homes
            // Before anything can read the filter or default home with the new ids.
            refreshSavedReferences()
            let homeNames = manager.homes.map(\.name)
            AppLogger.homekit.info(
                "HomeKit updated: \(manager.homes.count) home(s) [\(homeNames.joined(separator: ", "))], \(self.totalAccessoryCount) accessory(ies)"
            )

            // Register as delegate for every accessory so we receive real-time value changes.
            // Seed last-known reachability so later delegate callbacks that do not
            // change the value are not logged as reachability_change events.
            var currentAccessoryIDs: Set<String> = []
            for home in manager.homes {
                for accessory in home.accessories {
                    accessory.delegate = self
                    let accessoryID = accessory.uniqueIdentifier.uuidString
                    currentAccessoryIDs.insert(accessoryID)
                    reachability.seed(accessoryID: accessoryID, reachable: accessory.isReachable)
                }
            }
            reachability.retain(accessoryIDs: currentAccessoryIDs)

            if !homesReady {
                homesReady = true
                for continuation in pendingContinuations.values {
                    continuation.resume()
                }
                pendingContinuations.removeAll()
            }

            // Warm cache after initial load and device set changes
            Task { await self.warmCache() }

            // Log the homes update event
            HomeEventLogger.shared.logHomesUpdated(
                homeCount: manager.homes.count,
                accessoryCount: self.totalAccessoryCount,
                homeNames: homeNames
            )

            // Notify macOSBridge (menu bar) of updated state
            NotificationCenter.default.post(
                name: .homeKitStatusDidChange,
                object: nil,
                userInfo: ["ready": self.homesReady, "homeNames": homeNames]
            )
            scheduleMenuDataPush()

            // If homes are present but accessories haven't hydrated yet, keep
            // re-checking so the menu fills in without needing a restart. Guard on
            // !homes.isEmpty so an early "no homes yet" callback doesn't spin the
            // retry for 14s against an empty cache.
            if !self.homes.isEmpty && self.totalAccessoryCount == 0 {
                scheduleAccessoryHydrationRetry()
            }
        }
    }
}

extension Notification.Name {
    static let homeKitStatusDidChange = Notification.Name("HomeKitStatusDidChange")
    static let homeKitMenuDataDidChange = Notification.Name("HomeKitMenuDataDidChange")
    static let webhookCircuitStateDidChange = Notification.Name("WebhookCircuitStateDidChange")
    static let mcpListenerStatusDidChange = Notification.Name("MCPListenerStatusDidChange")
}

// MARK: - HMAccessoryDelegate

extension HomeKitManager: HMAccessoryDelegate {
    /// Called when any characteristic value changes (e.g. a light turned off via the Home app).
    /// Updates the cache immediately so the next MCP/CLI query returns fresh state.
    nonisolated func accessory(
        _ accessory: HMAccessory,
        service: HMService,
        didUpdateValueFor characteristic: HMCharacteristic
    ) {
        Task { @MainActor in
            let name = CharacteristicMapper.name(for: characteristic.characteristicType)
            guard AccessoryModel.isInterestingState(name) else { return }

            let accessoryID = accessory.uniqueIdentifier.uuidString
            let value = CharacteristicMapper.formatValue(
                characteristic.value, for: characteristic.characteristicType
            )

            // Capture previous value before updating the cache
            let previousValue = cache.cachedState(for: accessoryID)?[name]
            let isFirst = isFirstValue(
                characteristic.uniqueIdentifier, of: accessoryID, previous: previousValue)

            // Update the single value in the cache
            var state = cache.cachedState(for: accessoryID) ?? [:]
            state[name] = value
            cache.setValues(for: accessoryID, state: state)
            cache.save()

            // Skip battery events from logging — they fire every 30-60s and flood the log.
            // Cache is already updated above so battery level is still queryable.
            let batteryChars: Set<String> = ["battery_level", "low_battery"]
            guard !batteryChars.contains(name) else {
                scheduleMenuDataPush()
                return
            }

            // During cache warmup, readValue() triggers this delegate for every characteristic.
            // Those are initial reads, not real state changes — skip logging and webhooks.
            guard !isWarmingCache, !isFirst else {
                scheduleMenuDataPush()
                return
            }

            // Skip unchanged values — HomeKit re-broadcasts cached state on hub
            // reconnection and sensor polling. Not real state transitions.
            if let previousValue, previousValue == value {
                AppLogger.homekit.debug("Skipped unchanged: \(accessory.name).\(name) = \(value)")
                scheduleMenuDataPush()
                return
            }

            // Look up which home this accessory belongs to
            let home = findHome(for: accessory)

            // Log the event — include the service category so trigger matching
            // can distinguish primary vs secondary characteristics (e.g. `power`
            // on a lightbulb service vs. a garage door opener service).
            let serviceCategory = CharacteristicMapper.serviceCategory(for: service.serviceType)
            HomeEventLogger.shared.logCharacteristicChange(
                accessoryID: accessoryID,
                accessoryName: accessory.name,
                room: accessory.room?.name,
                service: service.name,
                serviceType: serviceCategory,
                characteristic: name,
                value: value,
                previousValue: previousValue,
                homeName: home?.name,
                homeID: home?.uniqueIdentifier.uuidString
            )

            AppLogger.homekit.debug(
                "[\(home?.name ?? "?")] Live update: \(accessory.name).\(name) = \(value)"
            )
            scheduleMenuDataPush()
        }
    }

    /// Called when an accessory becomes reachable or unreachable (e.g. a Thread
    /// node drops off the mesh). Logged as a `reachability_change` event so
    /// "when did it drop, and did others drop with it?" can be answered later.
    nonisolated func accessoryDidUpdateReachability(_ accessory: HMAccessory) {
        // Capture the value HomeKit is reporting now, before hopping actors.
        let reachable = accessory.isReachable
        Task { @MainActor in
            let accessoryID = accessory.uniqueIdentifier.uuidString
            // HomeKit can repeat the callback without the value changing.
            guard reachability.update(accessoryID: accessoryID, reachable: reachable) else {
                AppLogger.homekit.debug("Skipped unchanged reachability: \(accessory.name) = \(reachable)")
                return
            }

            let home = findHome(for: accessory)
            HomeEventLogger.shared.logReachabilityChange(
                accessoryID: accessoryID,
                accessoryName: accessory.name,
                room: accessory.room?.name,
                reachable: reachable,
                matterNodeID: AccessoryModel.matterNodeIDString(accessory.matterNodeID),
                homeName: home?.name,
                homeID: home?.uniqueIdentifier.uuidString
            )
            AppLogger.homekit.info(
                "[\(home?.name ?? "?")] Reachability: \(accessory.name) \(reachable ? "reachable" : "unreachable")"
            )
            // It may be one that HomeClaw waits for.
            if reachable {
                refreshSavedReferences()
                if recoveredAccessoryIDs.contains(accessoryID) { await warmRecoveredAccessories() }
            }
            scheduleMenuDataPush()
        }
    }
}
