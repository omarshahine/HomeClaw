import AppKit

/// AppKit-based menu bar controller loaded as a plugin bundle from the Catalyst app.
/// Conforms to `iOS2Mac` protocol so the Catalyst host can push HomeKit status and
/// interactive menu data.
///
/// The menu displays rooms, accessories, and scenes for direct control from the
/// menu bar. Accessories are classified as toggleable (lights, switches, fans) or
/// status-only (thermostats, locks, sensors), with appropriate SF Symbols and actions.
@objc(MacOSController)
public class MacOSController: NSObject, iOS2Mac, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var menu: NSMenu?
    @objc public var iOSBridge: (any Mac2iOS)?

    private var currentReady = false
    private var currentHomeNames: [String] = []
    private var menuData: [String: Any]?

    private var menuIsOpen = false
    private var pendingMenuData: [String: Any]?
    private var originalStatusImage: NSImage?
    private var errorRestoreWorkItem: DispatchWorkItem?
    private var persistentWarningActive = false

    public override required init() {
        super.init()
        setupStatusItem()
    }

    // MARK: - iOS2Mac Protocol

    public func updateStatus(ready: Bool, homeNames: [String]) {
        currentReady = ready
        currentHomeNames = homeNames
        // Only rebuild from status if we don't have full menu data yet
        if menuData == nil {
            rebuildMenu()
        }
    }

    public func updateMenuData(_ data: [String: Any]) {
        if menuIsOpen {
            pendingMenuData = data
        } else {
            menuData = data
            rebuildMenu()
        }
    }

    public func showError(message: String) {
        currentReady = false
        currentHomeNames = []
        menuData = nil
        rebuildMenu()
    }

    public func flashError() {
        guard let button = statusItem?.button else { return }

        // Only capture the original icon if not already flashing
        if originalStatusImage == nil {
            originalStatusImage = button.image
        }

        button.image = NSImage(
            systemSymbolName: "exclamationmark.triangle.fill",
            accessibilityDescription: "Error")

        // Cancel any pending restoration and schedule a new one
        errorRestoreWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self, weak button] in
            button?.image = self?.originalStatusImage
            self?.originalStatusImage = nil
        }
        errorRestoreWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: workItem)
    }

    // MARK: - NSMenuDelegate

    public func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        // Pull the freshest snapshot synchronously so the menu that's about to show
        // reflects current HomeKit state — heals a stale/empty menu (e.g. after the
        // app was App-Napped or a push was missed) without waiting for a restart.
        if let fresh = iOSBridge?.currentMenuData(), fresh["ready"] as? Bool == true {
            menuData = fresh
            rebuildMenu()
        }
        iOSBridge?.refreshData()
    }

    public func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        if let pending = pendingMenuData {
            pendingMenuData = nil
            menuData = pending
            rebuildMenu()
        }
    }

    // MARK: - Status Item Setup

    private func setupStatusItem() {
        // Use variableLength — squareLength doesn't render correctly in Mac Catalyst's AppKit bridge
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item

        if let button = item.button {
            button.image = Self.menuBarIcon()
        }

        item.isVisible = true
        menu = NSMenu()
        menu?.autoenablesItems = false
        menu?.delegate = self
        item.menu = menu
        rebuildMenu()
    }

    /// The custom menu bar icon, loaded as a template image from the bundle's
    /// asset catalog so it adapts to light/dark menu bars. Falls back to an SF
    /// Symbol if the asset can't be found.
    private static func menuBarIcon() -> NSImage? {
        if let image = Bundle(for: MacOSController.self)
            .image(forResource: NSImage.Name("MenuBarIcon")) {
            image.isTemplate = true
            image.size = NSSize(width: 18, height: 18)
            return image
        }
        return NSImage(
            systemSymbolName: "house.badge.wifi.fill",
            accessibilityDescription: "HomeClaw")
    }

    // MARK: - Menu Building

    private func rebuildMenu() {
        guard let menu else { return }
        menu.removeAllItems()
        populateMenu(menu, data: menuData, ready: currentReady)
    }

    private func populateMenu(_ menu: NSMenu, data: [String: Any]?, ready: Bool) {
        // Use full menu data if available, otherwise show basic status.
        if let data, data["ready"] as? Bool == true {
            buildInteractiveMenu(from: data, into: menu)
        } else if ready {
            let statusText = currentHomeNames.isEmpty
                ? "Connected"
                : currentHomeNames.joined(separator: ", ")
            let item = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "house.fill", accessibilityDescription: nil)
            menu.addItem(item)
            addAppItems(to: menu)
        } else {
            let item = NSMenuItem(
                title: "Waiting for HomeKit\u{2026}", action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "house", accessibilityDescription: nil)
            menu.addItem(item)
            addAppItems(to: menu)
        }

        addStandardItems(to: menu)
    }

    private func buildInteractiveMenu(from data: [String: Any], into menu: NSMenu) {
        let homes = data["homes"] as? [[String: Any]] ?? []
        let selectedHome = data["selected_home"] as? String ?? "Home"
        let scenes = data["scenes"] as? [[String: Any]] ?? []
        let rooms = data["rooms"] as? [[String: Any]] ?? []

        // Home name or multi-home picker
        if homes.count > 1 {
            let homeItem = NSMenuItem(title: selectedHome, action: nil, keyEquivalent: "")
            homeItem.image = NSImage(
                systemSymbolName: "house.fill", accessibilityDescription: nil)
            let homeSubmenu = NSMenu()
            for home in homes {
                let name = home["name"] as? String ?? "?"
                let id = home["id"] as? String ?? ""
                let isSelected = home["is_selected"] as? Bool ?? false
                let item = NSMenuItem(
                    title: name, action: #selector(selectHome(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = id
                if isSelected { item.state = .on }
                homeSubmenu.addItem(item)
            }
            homeItem.submenu = homeSubmenu
            menu.addItem(homeItem)
        } else {
            let homeItem = NSMenuItem(title: selectedHome, action: nil, keyEquivalent: "")
            homeItem.image = NSImage(
                systemSymbolName: "house.fill", accessibilityDescription: nil)
            menu.addItem(homeItem)
        }

        // Webhook circuit breaker warnings
        if let circuit = data["webhookCircuit"] as? [String: Any],
           let state = circuit["state"] as? String
        {
            menu.addItem(.separator())
            if state == "softOpen" {
                let remaining = circuit["remainingSeconds"] as? Int ?? 0
                let minutes = remaining / 60
                let seconds = remaining % 60
                let title = "Webhook paused (retrying in \(minutes)m \(seconds)s)"
                let item = NSMenuItem(title: title, action: #selector(openSettings), keyEquivalent: "")
                item.target = self
                item.image = NSImage(
                    systemSymbolName: "exclamationmark.triangle.fill",
                    accessibilityDescription: "Webhook paused")
                menu.addItem(item)
                clearPersistentWarningIcon()
            } else if state == "hardOpen" {
                let dropped = circuit["totalDropped"] as? Int ?? 0
                let title = "Webhook disabled (\(dropped) dropped)"
                let item = NSMenuItem(title: title, action: #selector(openSettings), keyEquivalent: "")
                item.target = self
                item.image = NSImage(
                    systemSymbolName: "xmark.octagon.fill",
                    accessibilityDescription: "Webhook disabled")
                menu.addItem(item)
                setPersistentWarningIcon()
            }
        } else {
            clearPersistentWarningIcon()
        }

        // Settings and Launch at Login right below the home selector
        addAppItems(to: menu)

        menu.addItem(.separator())

        // Classify scenes by room scope.
        // - Built-ins (wake_up/sleep/leave/arrive) → always home-level (Apple intent)
        // - Multi-room, unscoped, or missing-room scenes → home-level
        // - Single-room scenes → nested under that room's section
        var homeLevelScenes: [[String: Any]] = []
        var roomScenes: [String: [[String: Any]]] = [:]
        let roomNames = Set(rooms.compactMap { $0["name"] as? String })
        for scene in scenes {
            let type = scene["type"] as? String ?? "user_defined"
            let sceneRooms = scene["rooms"] as? [String] ?? []
            if type != "user_defined" || sceneRooms.count != 1 || !roomNames.contains(sceneRooms[0]) {
                homeLevelScenes.append(scene)
            } else {
                let room = sceneRooms[0]
                roomScenes[room, default: []].append(scene)
            }
        }

        // Top "Scenes" section: home-level only
        if !homeLevelScenes.isEmpty {
            addSectionHeader("Scenes", to: menu)
            for scene in homeLevelScenes {
                addSceneItem(scene, to: menu)
            }
            menu.addItem(.separator())
        }

        // Rooms with accessories, separated by room.
        // Room headers with light sources are toggleable — click to turn all lights on/off.
        // Rooms where all accessories are hidden (cameras-only, etc.) are skipped entirely.
        let lightCategories: Set<String> = ["lightbulb", "switch"]
        for room in rooms {
            let roomName = room["name"] as? String ?? "?"
            let accessories = room["accessories"] as? [[String: Any]] ?? []
            let scenesHere = roomScenes[roomName] ?? []

            // Skip rooms where nothing will be displayed
            let hasVisibleAccessory = accessories.contains(where: { isAccessoryVisible($0) })
            guard hasVisibleAccessory || !scenesHere.isEmpty else { continue }

            menu.addItem(.separator())

            let lights = accessories.filter { acc in
                lightCategories.contains(acc["category"] as? String ?? "")
            }
            if lights.isEmpty {
                addSectionHeader(roomName, to: menu)
            } else {
                let lightIDs = lights.compactMap { $0["id"] as? String }
                let anyOn = lights.contains { acc in
                    (acc["state"] as? [String: String] ?? [:])["power"] == "true"
                }
                addRoomToggleHeader(roomName, lightIDs: lightIDs, anyOn: anyOn, to: menu)
            }

            for accessory in accessories {
                addAccessoryItem(accessory, to: menu)
            }

            for scene in scenesHere {
                addSceneItem(scene, to: menu)
            }
        }

        // Empty-state affordance: HomeKit is ready but no accessory produced a row
        // (e.g. accessories hadn't hydrated when this snapshot was built). Offer an
        // explicit refresh instead of silently showing only scenes.
        let anyAccessoryShown = rooms.contains { room in
            (room["accessories"] as? [[String: Any]] ?? []).contains(where: { isAccessoryVisible($0) })
        }
        if !anyAccessoryShown {
            // Avoid a double rule: the scenes section may already have added a trailing
            // separator (this is the exact late-hydration case — scenes present, no rooms).
            if !(menu.items.last?.isSeparatorItem ?? false) {
                menu.addItem(.separator())
            }
            let item = NSMenuItem(
                title: "No accessories loaded \u{2014} Refresh",
                action: #selector(refreshTapped),
                keyEquivalent: "")
            item.target = self
            item.image = NSImage(
                systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
            menu.addItem(item)
        }
    }

    @objc private func refreshTapped() {
        iOSBridge?.refreshData()
    }

    private func addSceneItem(_ scene: [String: Any], to menu: NSMenu) {
        let name = scene["name"] as? String ?? "?"
        let id = scene["id"] as? String ?? ""
        let type = scene["type"] as? String ?? "user_defined"
        let disabledReason = scene["menu_disabled_reason"] as? String
        let item = NSMenuItem(
            title: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Unnamed Scene" : name,
            action: disabledReason == nil ? #selector(triggerScene(_:)) : nil, keyEquivalent: "")
        item.target = self
        item.isEnabled = disabledReason == nil
        item.toolTip = disabledReason
        item.representedObject = id
        item.image = NSImage(
            systemSymbolName: symbolForSceneType(type),
            accessibilityDescription: nil)
        item.indentationLevel = 1
        menu.addItem(item)
    }

    private func addSectionHeader(_ title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.font: NSFont.boldSystemFont(ofSize: 0)])
        menu.addItem(item)
    }

    private func addRoomToggleHeader(
        _ title: String, lightIDs: [String], anyOn: Bool, to menu: NSMenu
    ) {
        let symbol = anyOn ? "lightbulb.fill" : "lightbulb.slash"
        let item = NSMenuItem(
            title: title,
            action: #selector(toggleRoomLights(_:)),
            keyEquivalent: "")
        item.target = self
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Toggle lights")
        item.representedObject = ["ids": lightIDs, "turnOff": anyOn]
        if anyOn { item.state = .on }
        menu.addItem(item)
    }

    /// Categories that are infrastructure devices — never shown in the menu.
    private static let hiddenCategories: Set<String> = [
        "bridge", "range_extender",
    ]

    /// Whether an accessory will produce a visible menu item.
    /// Mirrors the filtering logic in `addAccessoryItem`.
    private func isAccessoryVisible(_ accessory: [String: Any]) -> Bool {
        let category = accessory["category"] as? String ?? "other"
        guard !Self.hiddenCategories.contains(category) else { return false }
        let state = accessory["state"] as? [String: String] ?? [:]
        let behavior = accessoryBehavior(category: category, state: state)
        if case .statusOnly(let text) = behavior, text.isEmpty { return false }
        return true
    }

    private func addAccessoryItem(_ accessory: [String: Any], to menu: NSMenu) {
        let name = accessory["home_display_name"] as? String ?? accessory["name"] as? String ?? "?"
        let id = accessory["id"] as? String ?? ""
        let category = accessory["category"] as? String ?? "other"
        let reachable = accessory["reachable"] as? Bool ?? false
        let canControl = accessory["homekit_reachable"] as? Bool ?? reachable
        let state = accessory["state"] as? [String: String] ?? [:]

        // Skip infrastructure devices that aren't user-controllable
        guard !Self.hiddenCategories.contains(category) else { return }

        let behavior = accessoryBehavior(category: category, state: state)

        // Skip accessories that have no toggle action and no informational status.
        // This hides cameras, doorbells, speakers, TVs, network devices, and sensors
        // with no readable values — they just take up menu space without providing value.
        if case .statusOnly(let text) = behavior, text.isEmpty {
            return
        }

        switch behavior {
        case .toggle(let isOn):
            let item = NSMenuItem(
                title: name,
                action: canControl ? #selector(toggleAccessory(_:)) : nil,
                keyEquivalent: "")
            item.target = self
            item.representedObject = ["id": id, "category": category]
            item.image = NSImage(
                systemSymbolName: symbolForCategory(category, isOn: isOn),
                accessibilityDescription: nil)
            if isOn { item.state = .on }
            if !canControl { item.isEnabled = false }
            item.indentationLevel = 1
            menu.addItem(item)

            // Brightness as a separate item below the toggle (NSMenu items with
            // submenus don't fire their action on click — they open the submenu)
            if canControl && category == "lightbulb" && isOn {
                let currentBrightness = state["brightness"].flatMap(Int.init)
                let brightnessTitle = currentBrightness.map { "Brightness: \($0)%" } ?? "Brightness"
                let brightnessItem = NSMenuItem(
                    title: brightnessTitle, action: nil, keyEquivalent: "")
                brightnessItem.indentationLevel = 2
                let submenu = NSMenu()
                for level in [25, 50, 75, 100] {
                    let levelItem = NSMenuItem(
                        title: "\(level)%",
                        action: #selector(setBrightness(_:)),
                        keyEquivalent: "")
                    levelItem.target = self
                    levelItem.representedObject = ["id": id, "brightness": level] as [String: Any]
                    if currentBrightness == level { levelItem.state = .on }
                    submenu.addItem(levelItem)
                }
                brightnessItem.submenu = submenu
                menu.addItem(brightnessItem)
            }

        case .statusOnly(let statusText):
            let title = statusText.isEmpty ? name : "\(name) — \(statusText)"
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = NSImage(
                systemSymbolName: symbolForCategory(category, isOn: true),
                accessibilityDescription: nil)
            if !reachable { item.isEnabled = false }
            item.indentationLevel = 1
            menu.addItem(item)
        }
    }

    private func addAppItems(to menu: NSMenu) {
        // Launch at Login
        let launchItem = NSMenuItem(
            title: "Launch at Login",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: "")
        launchItem.target = self
        let isEnabled = iOSBridge?.isLaunchAtLoginEnabled ?? false
        launchItem.image = NSImage(
            systemSymbolName: isEnabled ? "checkmark.circle.fill" : "circle",
            accessibilityDescription: isEnabled ? "Enabled" : "Disabled")
        menu.addItem(launchItem)

        // Settings
        let settingsItem = NSMenuItem(
            title: "Settings\u{2026}",
            action: #selector(openSettings),
            keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let starred = iOSBridge?.hasStarredRepository == true
        let starItem = NSMenuItem(
            title: starred ? "Starred on GitHub" : "Star HomeClaw on GitHub",
            action: starred ? nil : #selector(starRepository),
            keyEquivalent: "")
        starItem.target = self
        starItem.image = NSImage(systemSymbolName: starred ? "star.fill" : "star", accessibilityDescription: nil)
        menu.addItem(starItem)
    }

    private func addStandardItems(to menu: NSMenu) {
        menu.addItem(.separator())

        // Quit
        let quitItem = NSMenuItem(
            title: "Quit HomeClaw",
            action: #selector(quitApp),
            keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Persistent Warning Icon

    private func setPersistentWarningIcon() {
        guard !persistentWarningActive else { return }
        persistentWarningActive = true
        // Cancel any flash restore so it doesn't overwrite our persistent icon
        errorRestoreWorkItem?.cancel()
        errorRestoreWorkItem = nil
        originalStatusImage = nil
        statusItem?.button?.image = NSImage(
            systemSymbolName: "xmark.octagon.fill",
            accessibilityDescription: "Webhook disabled")
    }

    private func clearPersistentWarningIcon() {
        guard persistentWarningActive else { return }
        persistentWarningActive = false
        statusItem?.button?.image = NSImage(
            systemSymbolName: "house.badge.wifi.fill",
            accessibilityDescription: "HomeClaw")
    }

    // MARK: - Accessory Behavior

    private enum AccessoryBehavior {
        case toggle(isOn: Bool)
        case statusOnly(String)
    }

    private func accessoryBehavior(
        category: String, state: [String: String]
    ) -> AccessoryBehavior {
        switch category {
        // Toggleable — user can tap to switch on/off
        case "lightbulb", "switch", "outlet":
            return .toggle(isOn: state["power"] == "true")

        case "fan", "air_purifier", "valve":
            return .toggle(isOn: state["active"] == "1")

        case "window_covering":
            let pos = state["current_position"].flatMap(Int.init) ?? 0
            return .toggle(isOn: pos > 0)

        // Status-only — display current reading, no toggle action
        case "thermostat":
            let temp = state["current_temperature"]
            let mode = state["current_heating_cooling"] ?? "off"
            if let temp, temp != "--" {
                return .statusOnly("\(temp) (\(mode))")
            }
            return .statusOnly(mode != "off" ? mode : "")

        case "lock":
            return .statusOnly(state["lock_current_state"] ?? "unknown")

        case "door", "garage_door":
            return .statusOnly(state["current_door_state"] ?? "unknown")

        case "camera", "doorbell":
            return .statusOnly(state["streaming_status"] ?? "")

        case "security_system":
            return .statusOnly(state["security_system_current_state"] ?? "")

        case "programmable_switch", "speaker", "television", "network":
            return .statusOnly("")

        case "sensor":
            if let temp = state["current_temperature"], temp != "--" { return .statusOnly(temp) }
            if let humidity = state["current_humidity"], humidity != "--" {
                return .statusOnly("\(humidity)% humidity")
            }
            if let motion = state["motion_detected"], motion != "--" {
                return .statusOnly(motion == "true" ? "motion" : "clear")
            }
            if let occupancy = state["occupancy_detected"], occupancy != "--" {
                return .statusOnly(occupancy == "true" ? "occupied" : "clear")
            }
            if let contact = state["contact_state"], contact != "--" {
                return .statusOnly(contact == "0" ? "closed" : "open")
            }
            if let battery = state["battery_level"], battery != "--" {
                return .statusOnly("\(battery)% battery")
            }
            return .statusOnly("")

        // Unknown category — default to status-only to avoid accidental toggling
        default:
            return .statusOnly("")
        }
    }

    // MARK: - SF Symbols

    private func symbolForCategory(_ category: String, isOn: Bool) -> String {
        switch category {
        case "lightbulb": return isOn ? "lightbulb.fill" : "lightbulb.slash"
        case "fan": return isOn ? "fan.fill" : "fan.slash"
        case "outlet": return isOn ? "powerplug.fill" : "powerplug"
        case "switch": return isOn ? "lightswitch.on.fill" : "lightswitch.off"
        case "thermostat": return "thermometer.medium"
        case "lock": return "lock.fill"
        case "garage_door": return "door.garage.closed"
        case "door": return "door.left.hand.closed"
        case "window_covering": return "blinds.vertical.closed"
        case "sensor": return "sensor"
        case "camera": return "video.fill"
        case "doorbell": return "bell.fill"
        case "security_system": return "shield.fill"
        case "air_purifier": return isOn ? "air.purifier.fill" : "air.purifier"
        case "valve": return isOn ? "spigot.fill" : "spigot"
        case "television": return "tv"
        case "speaker": return "hifispeaker.fill"
        case "network": return "network"
        case "programmable_switch": return "button.programmable"
        default: return "square.grid.2x2"
        }
    }

    private func symbolForSceneType(_ type: String) -> String {
        switch type {
        case "wake_up": return "sunrise.fill"
        case "sleep": return "moon.fill"
        case "leave": return "figure.walk"
        case "arrive": return "house.fill"
        default: return "star.fill"
        }
    }

    // MARK: - Actions

    @objc private func toggleAccessory(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let id = info["id"],
              let category = info["category"]
        else { return }

        let isCurrentlyOn = sender.state == .on

        let characteristic: String
        let newValue: String
        switch category {
        case "fan", "air_purifier", "valve":
            characteristic = "active"
            newValue = isCurrentlyOn ? "0" : "1"
        case "window_covering":
            characteristic = "target_position"
            newValue = isCurrentlyOn ? "0" : "100"
        default:
            characteristic = "power"
            newValue = isCurrentlyOn ? "false" : "true"
        }

        iOSBridge?.controlAccessory(id: id, characteristic: characteristic, value: newValue)

        // Optimistically update menuData so the next menu open reflects the toggle
        optimisticallyUpdateState(id: id, characteristic: characteristic, value: newValue)
    }

    @objc private func toggleRoomLights(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let ids = info["ids"] as? [String],
              let turnOff = info["turnOff"] as? Bool
        else { return }

        let newValue = turnOff ? "false" : "true"
        for id in ids {
            iOSBridge?.controlAccessory(id: id, characteristic: "power", value: newValue)
        }

        // Optimistically update menuData so the next menu open reflects the toggle
        // immediately, before the HomeKit state-change callback arrives.
        optimisticallyUpdatePower(ids: ids, newValue: newValue)
    }

    // MARK: - Optimistic State Updates

    /// Patch a single accessory's state in `menuData` so the next menu rebuild
    /// reflects the change before the HomeKit callback arrives.
    private func optimisticallyUpdateState(id: String, characteristic: String, value: String) {
        guard var data = menuData,
              var rooms = data["rooms"] as? [[String: Any]]
        else { return }
        for i in rooms.indices {
            guard var accessories = rooms[i]["accessories"] as? [[String: Any]] else { continue }
            for j in accessories.indices where accessories[j]["id"] as? String == id {
                var state = accessories[j]["state"] as? [String: String] ?? [:]
                state[characteristic] = value
                accessories[j]["state"] = state
                rooms[i]["accessories"] = accessories
                data["rooms"] = rooms
                menuData = data
                // Discard any pending (stale) data so menuDidClose doesn't revert our patch.
                // The next menuWillOpen will fetch fresh state from HomeKit.
                pendingMenuData = nil
                return
            }
        }
    }

    /// Batch-patch power state for multiple accessories (room light toggle).
    private func optimisticallyUpdatePower(ids: [String], newValue: String) {
        guard var data = menuData,
              var rooms = data["rooms"] as? [[String: Any]]
        else { return }
        let idSet = Set(ids)
        var remaining = idSet.count
        for i in rooms.indices where remaining > 0 {
            guard var accessories = rooms[i]["accessories"] as? [[String: Any]] else { continue }
            var modified = false
            for j in accessories.indices {
                if let accId = accessories[j]["id"] as? String, idSet.contains(accId) {
                    var state = accessories[j]["state"] as? [String: String] ?? [:]
                    state["power"] = newValue
                    accessories[j]["state"] = state
                    modified = true
                    remaining -= 1
                }
            }
            if modified { rooms[i]["accessories"] = accessories }
        }
        data["rooms"] = rooms
        menuData = data
        pendingMenuData = nil
    }

    @objc private func setBrightness(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any],
              let id = info["id"] as? String,
              let level = info["brightness"] as? Int
        else { return }

        iOSBridge?.controlAccessory(id: id, characteristic: "brightness", value: "\(level)")
    }

    @objc private func triggerScene(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        iOSBridge?.triggerScene(id: id)
    }

    @objc private func selectHome(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        iOSBridge?.selectHome(id: id)
    }

    @objc private func toggleLaunchAtLogin() {
        guard let bridge = iOSBridge else { return }
        let newValue = !bridge.isLaunchAtLoginEnabled
        bridge.setLaunchAtLogin(newValue)
        rebuildMenu()
    }

    @objc private func openSettings() {
        iOSBridge?.openSettings()
    }

    @objc private func starRepository() {
        iOSBridge?.requestRepositoryStar?()
    }

    #if !APP_STORE
    // Release sets APP_STORE for both bridge and Catalyst host, so shipping
    // binaries contain no GitHub CLI action or account lookup.
    @objc public func githubRepositoryStarStatus(_ completion: @escaping @MainActor (NSNumber?) -> Void) {
        Task { @MainActor in
            let response = await LocalGitHubStar.run(method: "GET")
            completion(response?.status.map { NSNumber(value: $0 == 204) })
        }
    }

    @objc public func starGitHubRepository(_ completion: @escaping @MainActor (Bool) -> Void) {
        Task { @MainActor in completion(await LocalGitHubStar.run(method: "PUT")?.success == true) }
    }
    #endif

    @objc private func quitApp() {
        iOSBridge?.quitApp()
    }
}
