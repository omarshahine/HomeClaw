import Foundation

/// Persistent configuration for the HomeKit helper.
/// Stored as JSON at ~/Library/Application Support/HomeClaw/config.json.
/// This path is sandbox-safe (accessible without special entitlements).
///
/// Migration: If the legacy path (~/.config/homeclaw/config.json) exists
/// and the new path does not, config is automatically migrated on first launch.
final class HomeClawConfig: @unchecked Sendable {
    static let shared = HomeClawConfig()

    private let configDir: URL
    private let configFile: URL
    private var config: ConfigData
    /// Copies of configuration files that could not be read, newest last. Reported until deleted.
    private var unreadableBackups: [String] = []
    /// Set when an unreadable file could not be copied. Saving would destroy the only copy.
    private var savingIsBlocked = false
    /// The contents of `config.json` when HomeClaw last read or wrote it. Nil if there was no file.
    private var knownFileContents: Data?
    /// What HomeKit reported last. Nil until HomeKit has loaded.
    private var liveReferences: [LiveReference]?
    /// Every saved id that matches nothing in HomeKit now, whether or not it is in use.
    private var allUnresolvedReferences: [UnresolvedReference] = []
    /// When each home, by id, was first seen with accessories. Starts again if it becomes empty.
    private var homesFilledSince: [String: SuspendingClock.Instant] = [:]
    /// Saved homes, accessories and scenes that match nothing in HomeKit now. The allow list
    /// counts only while it is in use: in mode `all` its accessories are not hidden.
    var unresolvedReferences: [UnresolvedReference] {
        allUnresolvedReferences.filter { $0.setting != .allowedAccessory || filterMode == "allowlist" }
    }

    struct WebhookConfig: Codable, Sendable {
        var enabled: Bool
        var url: String
        var token: String
        var events: [String]?  // nil = all events; or subset of event type strings
        var webhookEndpoint: String?  // default: "/hooks/homeclaw"
    }

    /// A webhook trigger rule. When an event matches the conditions, a webhook is fired.
    ///
    /// Match types:
    /// - `accessory`: matches a specific accessory by UUID
    /// - `scene`: matches when a specific scene is triggered (by name or UUID)
    /// - `characteristic`: matches any accessory with a characteristic reaching a value
    ///
    /// When `characteristic` and `value` are set alongside `accessoryID`,
    /// both conditions must match (AND logic).
    struct WebhookTrigger: Codable, Equatable, Sendable, Identifiable {
        var id: String                 // Unique trigger ID (UUID string)
        var label: String              // Human-readable label, e.g. "Front door unlocked"
        var enabled: Bool

        // Match conditions (at least one of these must be set)
        var accessoryID: String?       // Match specific accessory UUID
        var accessoryType: String?     // Match semantic type: lighting, door_lock, etc.
        var sceneName: String?         // Match scene trigger by name
        var sceneID: String?           // Match scene trigger by UUID
        var characteristic: String?    // Match characteristic name, e.g. "lock_target_state"
        var value: String?             // Match characteristic value, e.g. "unlocked"

        // Optional custom webhook message (falls back to auto-generated)
        var message: String?

        // Delivery options
        var action: String?            // Deprecated (mapped webhooks handle routing)
        var wakeMode: String?          // "now" or "next-heartbeat" (default)

        // Legacy agent fields — retained for config compat, not used in delivery.
        // Routing is now handled by OpenClaw's hooks.mappings config.
        var agentPrompt: String?
        var agentId: String?
        var agentName: String?
        var agentDeliver: Bool?        // Still used: marks trigger as critical for circuit breaker

        /// Creates a new trigger with a generated ID.
        static func create(label: String) -> WebhookTrigger {
            WebhookTrigger(id: UUID().uuidString, label: label, enabled: true)
        }
    }

    struct EventLogConfig: Codable, Sendable {
        var enabled: Bool?           // nil = true (default on)
        var maxSizeMB: Int?          // nil = 50 MB default
        var maxBackups: Int?         // nil = 3 backups default

        static let defaultMaxSizeMB = 50
        static let defaultMaxBackups = 3
    }

    struct ConfigData: Codable {
        var configVersion: Int?             // nil = v1 (legacy full URL); 2 = base URL
        var defaultHomeID: String?
        var accessoryFilterMode: String?    // "all" (default) or "allowlist"
        var allowedAccessoryIDs: [String]?  // UUIDs of allowed accessories
        var temperatureUnit: String?        // "F" or "C" (nil = auto-detect from locale)
        var webhook: WebhookConfig?
        var eventLog: EventLogConfig?
        var webhookTriggers: [WebhookTrigger]?
        /// Details for finding the ids above again after HomeKit changes them,
        /// keyed by `SavedReferenceResolver.Request.storageKey`.
        var savedReferences: [String: SavedReferenceDetails]?
    }

    /// Sandbox-safe config directory under Application Support.
    static var configDirectory: URL {
        if let isolated = UIRegressionEnvironment.configDirectory { return isolated }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("HomeClaw")
    }

    init(directory: URL? = nil) {
        configDir = directory ?? Self.configDirectory
        configFile = configDir.appendingPathComponent("config.json")

        // Migrate from legacy path if needed
        if directory == nil && !UIRegressionEnvironment.enabled { Self.migrateIfNeeded(to: configDir) }

        // Load existing config or start with defaults
        do {
            let contents = try Data(contentsOf: configFile)
            knownFileContents = contents
            config = try JSONDecoder().decode(ConfigData.self, from: contents)
        } catch CocoaError.fileReadNoSuchFile {
            config = ConfigData()
        } catch {
            // Anything else, such as a folder that cannot be opened, may hide saved settings.
            config = ConfigData()
            savingIsBlocked = !Self.backUpUnreadableFile(configFile)
            // The user may have limited what is exposed. Expose nothing until they choose again.
            config.accessoryFilterMode = "allowlist"
        }
        unreadableBackups = ((try? FileManager.default.contentsOfDirectory(atPath: configDir.path)) ?? [])
            .filter { $0.hasPrefix(Self.unreadablePrefix) }.sorted()

        // Migrate v1 → v2: strip /hooks/wake or /hooks/agent suffix from webhook URL
        // so the stored URL is a base URL and endpoint paths are constructed in code.
        if (config.configVersion ?? 1) < 2 {
            if var webhook = config.webhook, !webhook.url.isEmpty {
                let suffixes = ["/hooks/wake", "/hooks/agent", "/hooks/homeclaw"]
                for suffix in suffixes where webhook.url.hasSuffix(suffix) {
                    webhook.url = String(webhook.url.dropLast(suffix.count))
                    break
                }
                config.webhook = webhook
            }
            config.configVersion = 2
            save()
        }
    }

    private static let unreadablePrefix = "config.unreadable-"

    private static func backUpUnreadableFile(_ file: URL) -> Bool {
        let time = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let backup = file.deletingLastPathComponent()
            .appendingPathComponent("\(unreadablePrefix)\(time)-\(UUID().uuidString.prefix(8)).json")
        do {
            try FileManager.default.copyItem(at: file, to: backup)
            AppLogger.app.error("config.json could not be read. A copy was kept as \(backup.lastPathComponent)")
            return true
        } catch {
            AppLogger.app.error("config.json could not be read or copied: \(error.localizedDescription)")
            return false
        }
    }

    /// Problems with the configuration that change what HomeClaw does, for status and config output.
    var warnings: [[String: String]] {
        var result: [[String: String]] = []
        func add(_ code: String, _ message: String) { result.append(["code": code, "message": message]) }
        if savingIsBlocked {
            add("config_unreadable", "config.json could not be read or copied. HomeClaw started with default "
                + "settings and exposed no accessory. Changes made now are lost when HomeClaw quits. Repair or move "
                + "the file, then restart HomeClaw.")
        }
        if let backup = unreadableBackups.last {
            add("config_unreadable", "config.json could not be read, so HomeClaw started with default settings and "
                + "exposed no accessory. The old file was kept next to it as \(backup). Choose your settings again, "
                + "then delete that file and restart HomeClaw to clear this message.")
        }
        if filterMode == "allowlist" {
            let saved = config.allowedAccessoryIDs ?? []
            if saved.isEmpty {
                add("empty_allow_list", "No accessory is exposed: the filter mode is allowlist and no accessory is "
                    + "selected. Select accessories, or set the filter mode to all.")
            } else if Set(unresolvedReferences.filter { $0.setting == .allowedAccessory }.map(\.id)).isSuperset(of: saved) {
                let waiting = waitingAccessories.count
                if waiting > 0 {
                    add("waiting_allow_list", "No accessory is exposed yet: HomeClaw waits for the serial numbers of "
                        + "selected accessories (\(waiting)), to confirm that they are the same ones. This can take a few "
                        + "minutes after the Mac restarts, or until the accessories are reachable.")
                } else {
                    add("stale_allow_list", "No accessory is exposed: none of the selected accessories was found in "
                        + "HomeKit. Select them again, or set the filter mode to all.")
                }
            }
        }
        return result
    }

    var defaultHomeID: String? {
        get { config.defaultHomeID }
        set {
            config.defaultHomeID = newValue
            reconcileReferences()
            save()
        }
    }

    var filterMode: String {
        get { config.accessoryFilterMode ?? "all" }
        set {
            config.accessoryFilterMode = newValue
            save()
        }
    }

    var allowedIDs: Set<String>? {
        guard let ids = config.allowedAccessoryIDs, !ids.isEmpty else { return nil }
        return Set(ids)
    }

    func setAllowedAccessories(_ ids: [String]) {
        config.allowedAccessoryIDs = ids.isEmpty ? nil : ids
        reconcileReferences()
        // A waiting id and the only accessory that it may be are one selection. Keep the accessory, so
        // that removing it later is enough to hide it.
        let allowed = Set(config.allowedAccessoryIDs ?? [])
        let double = Set(waitingAccessories.filter { $0.candidateID.map(allowed.contains) ?? false }.map(\.id))
        if !double.isEmpty {
            config.allowedAccessoryIDs?.removeAll(where: double.contains)
            reconcileReferences()
        }
        save()
    }

    /// One accessory in a list where the user selects what is exposed.
    struct AllowListRow {
        let id: String
        var isAllowed: Bool
        /// Saved ids that this accessory probably had. It is selected, but not exposed before it is confirmed.
        var waitingIDs: [String] = []
        /// The user switched it. That replaces what was saved, and needs no confirmation.
        var isChosen = false

        var isWaiting: Bool { isAllowed && !isChosen && !waitingIDs.isEmpty }

        /// Call this after the list was saved, so that a later save does not repeat this choice.
        mutating func didSave() {
            if isChosen { waitingIDs = [] }
            isChosen = false
        }
    }

    /// Saves what the user switched, on top of the current selection: that can have changed after the
    /// list was read. `removing` are saved ids without a row that the user deselected as well.
    /// `allStartSelected`: the list was read while nothing was saved, so it showed every row as selected.
    func setAllowedAccessories(
        _ rows: [AllowListRow], removing: Set<String> = [], allStartSelected: Bool = false
    ) {
        let saved = config.allowedAccessoryIDs ?? []
        let chosen = rows.filter(\.isChosen)
        let switchedOff = Set(chosen.filter { !$0.isAllowed }.map(\.id))
        // One that was switched off must not be exposed when its serial number arrives, so also remove
        // each waiting id that it may be. Switching one on does not end the wait for another one.
        let hidden = waitingAccessories.filter { reference in
            let key = SavedReferenceResolver.Request(kind: .accessory, id: reference.id).storageKey
            let possible = (config.savedReferences?[key]?.lookalikeIDs ?? []) + [reference.candidateID].compactMap { $0 }
            return possible.contains(where: switchedOff.contains)
        }.map(\.id)
        let removed = removing.union(switchedOff).union(hidden).union(chosen.flatMap(\.waitingIDs))
        let kept = saved.filter { !removed.contains($0) }
        // The rows that start selected are part of the selection too, unless a client saved one meanwhile.
        // An empty list alone does not mean that: a client can have cleared it.
        let selected = (allStartSelected && saved.isEmpty ? rows : chosen).filter { $0.isAllowed && !$0.isWaiting }.map(\.id)
        setAllowedAccessories(kept + selected.filter { !kept.contains($0) })
    }

    /// Selected accessories that are not exposed yet, because HomeClaw waits for a serial number.
    var waitingAccessories: [UnresolvedReference] {
        allUnresolvedReferences.filter { $0.setting == .allowedAccessory && $0.isWaiting }
    }

    /// By trigger id, the accessory that a waiting trigger is probably for.
    var waitingTriggerCandidates: [String: String] {
        Dictionary(allUnresolvedReferences.compactMap { reference in
            guard let trigger = reference.triggerID, let candidate = reference.candidateID else { return nil }
            return (trigger, candidate)
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Triggers that wait for a serial number, for accessories of the home with this name.
    func waitingTriggerIDs(home: String) -> [String] {
        allUnresolvedReferences.filter { $0.isWaiting && $0.details?.home == home }.compactMap(\.triggerID)
    }

    /// Removes allowed ids that match no accessory now. Those that wait for a serial number are kept.
    func removeUnresolvedAllowedAccessories() {
        let unresolved = Set(allUnresolvedReferences.filter { $0.setting == .allowedAccessory && !$0.isWaiting }.map(\.id))
        setAllowedAccessories((config.allowedAccessoryIDs ?? []).filter { !unresolved.contains($0) })
    }

    // MARK: - Saved HomeKit references

    /// Finds saved ids again after HomeKit changed them, and refreshes the saved details
    /// of the ids that still match. Returns the accessories that the allow list exposes again or that a
    /// trigger is for again.
    @discardableResult
    func updateLiveReferences(_ live: [LiveReference], now: SuspendingClock.Instant = .now) -> Set<String> {
        // No homes means HomeKit has not loaded, not that every saved id is gone.
        guard live.contains(where: { $0.kind == .home }) else { return [] }
        liveReferences = live
        let filled = Set(live.filter { $0.kind == .accessory }.compactMap(\.details.homeID))
        homesFilledSince = Dictionary(uniqueKeysWithValues: filled.map { ($0, homesFilledSince[$0] ?? now) })
        // HomeKit does not say when a home is complete. Give it 5 minutes from its first accessory.
        // Until then a missing accessory may still be loading, so it does not count as removed.
        let settled = homesFilledSince.filter { now - $0.value >= .seconds(300) }
        let before = (config.defaultHomeID, config.allowedAccessoryIDs, config.webhookTriggers)
        // Settings also shows why an id is unresolved, and which accessory it may be.
        func unresolvedStates() -> [[String?]] { allUnresolvedReferences.map { [$0.id, $0.reason.rawValue, $0.candidateID] } }
        let statesBefore = unresolvedStates()
        defer {
            if before != (config.defaultHomeID, config.allowedAccessoryIDs, config.webhookTriggers)
                || statesBefore != unresolvedStates() {
                NotificationCenter.default.post(name: .savedReferencesDidRecover, object: self)
            }
        }
        guard reconcileReferences(settledHomes: Set(settled.keys)) else { return [] }
        var recovered = filterMode == "allowlist" ? Set(config.allowedAccessoryIDs ?? []).subtracting(before.1 ?? []) : []
        recovered.formUnion(Set((config.webhookTriggers ?? []).compactMap(\.accessoryID))
            .subtracting((before.2 ?? []).compactMap(\.accessoryID)))
        // No user asked for this save, so it must not replace an edit made by hand.
        guard (try? Data(contentsOf: configFile)) == knownFileContents else {
            AppLogger.app.warning("config.json changed on disk. HomeClaw did not save refreshed HomeKit ids over it")
            return recovered
        }
        save()
        return recovered
    }

    /// Ids of the accessories that may be a saved one: the ones with its home and name. HomeClaw
    /// must know their serial numbers. Those of saved accessories that are not found yet are first.
    func accessoriesNeedingSerial() -> [String] {
        struct Name: Hashable { let home, name: String }
        let live = (liveReferences ?? []).filter { $0.kind == .accessory }
        let found = Set(live.map { SavedReferenceResolver.Request(kind: .accessory, id: $0.id).storageKey })
        var isFound: [Name: Bool] = [:]
        for (key, details) in config.savedReferences ?? [:] where key.hasPrefix("\(SavedReferenceKind.accessory.rawValue):") {
            let name = Name(home: details.home, name: details.name)
            isFound[name] = isFound[name] != false && found.contains(key)
        }
        let wanted = live.map { (id: $0.id, isFound: isFound[Name(home: $0.details.home, name: $0.details.name)]) }
        return wanted.filter { $0.isFound == false }.map(\.id) + wanted.filter { $0.isFound == true }.map(\.id)
    }

    /// Returns whether `config` changed. Unresolved ids and their details are kept as they are.
    @discardableResult
    private func reconcileReferences(settledHomes: Set<String> = []) -> Bool {
        guard let liveReferences else { return false }
        typealias Request = SavedReferenceResolver.Request
        var uses: [(setting: UnresolvedReference.Setting, request: Request, triggerID: String?)] = []
        if let id = config.defaultHomeID, !id.isEmpty {
            uses.append((.defaultHome, Request(kind: .home, id: id), nil))
        }
        for id in config.allowedAccessoryIDs ?? [] {
            uses.append((.allowedAccessory, Request(kind: .accessory, id: id), nil))
        }
        for trigger in config.webhookTriggers ?? [] {
            if let id = trigger.accessoryID, !id.isEmpty {
                uses.append((.webhookTrigger, Request(kind: .accessory, id: id), trigger.id))
            }
            if let id = trigger.sceneID, !id.isEmpty {
                uses.append((.webhookTrigger, Request(kind: .scene, id: id), trigger.id))
            }
        }

        let saved = config.savedReferences ?? [:]
        let outcomes = SavedReferenceResolver.resolve(Set(uses.map(\.request)), saved: saved, live: liveReferences, settledHomes: settledHomes)
        func currentID(_ kind: SavedReferenceKind, _ id: String) -> String {
            if case .found(let current, _)? = outcomes[Request(kind: kind, id: id)] { return current }
            return id
        }

        var updated: [String: SavedReferenceDetails] = [:]
        for (request, outcome) in outcomes {
            switch outcome {
            case .found(let id, var details):
                let key = Request(kind: request.kind, id: id).storageKey
                if let other = updated[key] {
                    // Two saved ids became one. The entry that already had this id knows more.
                    let lookalikes = Set(other.lookalikeIDs + details.lookalikeIDs).sorted()
                    let seenTogether = Set((other.seenTogetherIDs ?? []) + (details.seenTogetherIDs ?? [])).sorted()
                    if request.storageKey != key { details = other }
                    details.lookalikeIDs = lookalikes
                    details.seenTogetherIDs = seenTogether.isEmpty ? nil : seenTogether
                }
                updated[key] = details
            case .unresolved(_, let details, _): updated[request.storageKey] = details
            }
        }
        let home = config.defaultHomeID.map { currentID(.home, $0) }
        var seen: Set<String> = []
        let allowed = config.allowedAccessoryIDs?.map { currentID(.accessory, $0) }.filter { seen.insert($0).inserted }
        let triggers = config.webhookTriggers?.map { trigger in
            var trigger = trigger
            trigger.accessoryID = trigger.accessoryID.map { currentID(.accessory, $0) }
            trigger.sceneID = trigger.sceneID.map { currentID(.scene, $0) }
            return trigger
        }

        let unresolved = uses.compactMap { use -> UnresolvedReference? in
            guard case .unresolved(let reason, _, let candidate)? = outcomes[use.request] else { return nil }
            return UnresolvedReference(
                setting: use.setting, kind: use.request.kind, id: use.request.id, reason: reason,
                details: saved[use.request.storageKey], triggerID: use.triggerID,
                candidateID: candidate)
        }
        if unresolved != allUnresolvedReferences {
            AppLogger.app.warning("Saved HomeKit references that match nothing now: \(unresolved.count)")
            allUnresolvedReferences = unresolved
        }

        guard home != config.defaultHomeID || allowed != config.allowedAccessoryIDs
            || triggers != config.webhookTriggers || updated != saved
        else { return false }
        config.defaultHomeID = home
        config.allowedAccessoryIDs = allowed
        config.webhookTriggers = triggers
        config.savedReferences = updated.isEmpty ? nil : updated
        return true
    }

    /// Temperature display unit: "F" or "C".
    /// Auto-detected from system locale when not explicitly set.
    var temperatureUnit: String {
        get {
            if let explicit = config.temperatureUnit {
                return explicit
            }
            // Auto-detect: US, Liberia, and Myanmar use Fahrenheit
            return Locale.current.measurementSystem == .us ? "F" : "C"
        }
        set {
            let unit = newValue.uppercased()
            config.temperatureUnit = (unit == "F" || unit == "C") ? unit : nil
            save()
        }
    }

    /// Whether temperatures should display in Fahrenheit.
    var useFahrenheit: Bool { temperatureUnit == "F" }

    /// The effective webhook endpoint path (defaults to /hooks/homeclaw).
    var effectiveEndpoint: String {
        webhookConfig?.webhookEndpoint ?? "/hooks/homeclaw"
    }

    /// Webhook configuration for pushing events to OpenClaw or other services.
    var webhookConfig: WebhookConfig? {
        get { config.webhook }
        set {
            config.webhook = newValue
            save()
        }
    }

    /// Event log configuration (size limits, backup count).
    var eventLogConfig: EventLogConfig {
        get { config.eventLog ?? EventLogConfig() }
        set {
            config.eventLog = newValue
            save()
        }
    }

    /// Whether event logging is enabled.
    var eventLogEnabled: Bool {
        get { eventLogConfig.enabled ?? true }
        set {
            var cfg = eventLogConfig
            cfg.enabled = newValue
            eventLogConfig = cfg
        }
    }

    /// Maximum event log file size in megabytes.
    var eventLogMaxSizeMB: Int {
        get { eventLogConfig.maxSizeMB ?? EventLogConfig.defaultMaxSizeMB }
        set {
            var cfg = eventLogConfig
            cfg.maxSizeMB = max(1, newValue)
            eventLogConfig = cfg
        }
    }

    /// Number of rotated backup files to keep.
    var eventLogMaxBackups: Int {
        get { eventLogConfig.maxBackups ?? EventLogConfig.defaultMaxBackups }
        set {
            var cfg = eventLogConfig
            cfg.maxBackups = max(0, min(10, newValue))
            eventLogConfig = cfg
        }
    }

    /// Webhook triggers — rules that fire webhooks on matching events.
    var webhookTriggers: [WebhookTrigger] {
        get { config.webhookTriggers ?? [] }
        set {
            config.webhookTriggers = newValue.isEmpty ? nil : newValue
            reconcileReferences()
            save()
        }
    }

    func addWebhookTrigger(_ trigger: WebhookTrigger) {
        var triggers = webhookTriggers
        triggers.append(trigger)
        webhookTriggers = triggers
    }

    func removeWebhookTrigger(id: String) {
        webhookTriggers = webhookTriggers.filter { $0.id != id }
    }

    /// Changes one trigger. `refresh` runs before the trigger is read, so a HomeKit id that it
    /// recovers is not replaced by the old one. Returns nil when no trigger has this id.
    func updateWebhookTrigger(
        id: String, refresh: () -> Void, change: (inout WebhookTrigger) -> Void
    ) -> WebhookTrigger? {
        refresh()
        guard var trigger = webhookTriggers.first(where: { $0.id == id }) else { return nil }
        change(&trigger)
        updateWebhookTrigger(trigger)
        return trigger
    }

    func updateWebhookTrigger(_ trigger: WebhookTrigger) {
        var triggers = webhookTriggers
        if let idx = triggers.firstIndex(where: { $0.id == trigger.id }) {
            triggers[idx] = trigger
            webhookTriggers = triggers
        }
    }

    /// Converts Celsius to the configured display unit and formats with unit suffix.
    func formatTemperature(_ celsius: Double) -> String {
        if useFahrenheit {
            let fahrenheit = celsius * 9.0 / 5.0 + 32.0
            return String(format: "%.0f°F", fahrenheit)
        } else {
            return String(format: "%.1f°C", celsius)
        }
    }

    @MainActor func toDict() -> [String: Any] {
        var dict: [String: Any] = [:]
        if let id = config.defaultHomeID {
            dict["default_home_id"] = id
        }
        dict["accessory_filter_mode"] = filterMode
        if let ids = config.allowedAccessoryIDs, !ids.isEmpty {
            dict["allowed_accessory_ids"] = ids
        }
        dict["config_warnings"] = warnings
        dict["unresolved_references"] = unresolvedReferences.map(\.dictionary)
        dict["temperature_unit"] = temperatureUnit
        if let webhook = config.webhook {
            var whDict: [String: Any] = [
                "enabled": webhook.enabled,
                "url": webhook.url,
            ]
            // Show masked token for verification (first 4 + last 4 chars)
            if !webhook.token.isEmpty {
                let t = webhook.token
                if t.count > 8 {
                    whDict["token"] = "\(t.prefix(4))...\(t.suffix(4))"
                } else {
                    whDict["token"] = "****"
                }
            }
            whDict["webhook_endpoint"] = effectiveEndpoint
            if let events = webhook.events, !events.isEmpty {
                whDict["events"] = events
            }
            // Include circuit breaker state for scriptable health checks
            let cb = WebhookCircuitBreaker.shared
            whDict["circuit"] = cb.state.rawValue
            whDict["consecutive_failures"] = cb.consecutiveFailures
            whDict["total_delivered"] = cb.totalDeliveredCount
            whDict["total_dropped"] = cb.totalDroppedCount
            if let status = cb.lastHTTPStatus { whDict["last_http_status"] = status }
            let formatter = ISO8601DateFormatter()
            if let d = cb.lastSuccessDate { whDict["last_delivery"] = formatter.string(from: d) }
            if let d = cb.lastFailureDate { whDict["last_failure"] = formatter.string(from: d) }
            dict["webhook"] = whDict
        }
        dict["event_log"] = [
            "enabled": eventLogEnabled,
            "max_size_mb": eventLogMaxSizeMB,
            "max_backups": eventLogMaxBackups,
        ] as [String: Any]
        return dict
    }

    /// Migrates config from legacy ~/.config/homeclaw/ to new Application Support path.
    private static func migrateIfNeeded(to newDir: URL) {
        let fm = FileManager.default
        let legacyDir = URL(fileURLWithPath: AppConfig.realHomeDirectory).appendingPathComponent(".config/homeclaw")
        let legacyConfig = legacyDir.appendingPathComponent("config.json")
        let newConfig = newDir.appendingPathComponent("config.json")

        guard fm.fileExists(atPath: legacyConfig.path),
              !fm.fileExists(atPath: newConfig.path)
        else { return }

        do {
            try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
            try fm.copyItem(at: legacyConfig, to: newConfig)

            // Also migrate cache.json if it exists
            let legacyCache = legacyDir.appendingPathComponent("cache.json")
            let newCache = newDir.appendingPathComponent("cache.json")
            if fm.fileExists(atPath: legacyCache.path), !fm.fileExists(atPath: newCache.path) {
                try fm.copyItem(at: legacyCache, to: newCache)
            }
        } catch {
            // Migration is best-effort; new defaults will be created
        }
    }

    private func save() {
        guard !savingIsBlocked else { return }
        do {
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(config)
            try data.write(to: configFile, options: .atomic)
            knownFileContents = data
        } catch {
            // Log but don't crash
        }
    }
}

extension Notification.Name {
    /// Saved HomeKit ids were replaced by the current ones. Views that hold saved ids read them again.
    static let savedReferencesDidRecover = Notification.Name("SavedReferencesDidRecover")
}

/// What the Webhook tab shows as selected, by HomeKit id.
struct WebhookTriggerSelection: Equatable {
    var sceneIDs: Set<String> = []
    /// Accessories with a trigger for any change.
    var accessoryIDs: Set<String> = []
    /// Triggers for one characteristic, as "accessoryID:characteristic".
    var characteristics: Set<String> = []
    /// "now" or "next-heartbeat", by scene id, accessory id or characteristic key.
    var wakeModes: [String: String] = [:]

    /// - Parameter candidates: By trigger id, the accessory to show for a trigger that waits for it.
    init(_ triggers: [HomeClawConfig.WebhookTrigger], candidates: [String: String] = [:]) {
        for trigger in triggers {
            let mode = trigger.wakeMode ?? "next-heartbeat"
            if let id = trigger.sceneID, !id.isEmpty {
                sceneIDs.insert(id)
                wakeModes[id] = mode
            }
            guard let id = candidates[trigger.id] ?? trigger.accessoryID, !id.isEmpty else { continue }
            if let characteristic = trigger.characteristic, !characteristic.isEmpty {
                characteristics.insert("\(id):\(characteristic)")
                wakeModes["\(id):\(characteristic)"] = mode
            } else {
                accessoryIDs.insert(id)
                wakeModes[id] = mode
            }
        }
    }
}

private struct LenientDetails: Decodable {
    let details: SavedReferenceDetails?
    init(from decoder: Decoder) { details = try? SavedReferenceDetails(from: decoder) }
}

private extension KeyedDecodingContainer {
    /// The generated decoder of `ConfigData` calls this for `savedReferences`. The details only
    /// help to find ids again, so a bad entry is left out instead of making the file unreadable.
    func decodeIfPresent(
        _: [String: SavedReferenceDetails].Type, forKey key: Key
    ) throws -> [String: SavedReferenceDetails]? {
        return (try? decodeIfPresent([String: LenientDetails].self, forKey: key))?.compactMapValues(\.details)
    }
}
