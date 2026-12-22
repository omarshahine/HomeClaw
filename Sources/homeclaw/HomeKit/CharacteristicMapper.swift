import HomeKit

/// Maps HomeKit characteristic type UUIDs to human-readable names and provides
/// value formatting for common characteristic types.
enum CharacteristicMapper {
    /// ServiceLabelIndex characteristic type UUID (used for multi-button accessory disambiguation).
    static let serviceLabelIndexType = "000000CB-0000-1000-8000-0026BB765291"

    // MARK: - Characteristic Type Names

    private static let typeNames: [String: String] = [
        HMCharacteristicTypePowerState: "power",
        HMCharacteristicTypeBrightness: "brightness",
        HMCharacteristicTypeHue: "hue",
        HMCharacteristicTypeSaturation: "saturation",
        HMCharacteristicTypeCurrentTemperature: "current_temperature",
        HMCharacteristicTypeTargetTemperature: "target_temperature",
        HMCharacteristicTypeCurrentHeatingCooling: "current_heating_cooling",
        HMCharacteristicTypeTargetHeatingCooling: "target_heating_cooling",
        // Heater cooler service (Matter thermostats such as the Eve Thermo appear as one).
        HMCharacteristicTypeCurrentHeaterCoolerState: "current_heater_cooler_state",
        HMCharacteristicTypeTargetHeaterCoolerState: "target_heater_cooler_state",
        HMCharacteristicTypeHeatingThreshold: "heating_threshold",
        HMCharacteristicTypeCoolingThreshold: "cooling_threshold",
        HMCharacteristicTypeTemperatureUnits: "temperature_units",
        HMCharacteristicTypeCurrentRelativeHumidity: "current_humidity",
        HMCharacteristicTypeTargetRelativeHumidity: "target_humidity",
        HMCharacteristicTypeCurrentLockMechanismState: "lock_current_state",
        HMCharacteristicTypeTargetLockMechanismState: "lock_target_state",
        HMCharacteristicTypeCurrentSecuritySystemState: "security_system_current_state",
        HMCharacteristicTypeTargetSecuritySystemState: "security_system_target_state",
        HMCharacteristicTypeCurrentDoorState: "current_door_state",
        HMCharacteristicTypeTargetDoorState: "target_door_state",
        HMCharacteristicTypeObstructionDetected: "obstruction_detected",
        HMCharacteristicTypeMotionDetected: "motion_detected",
        HMCharacteristicTypeContactState: "contact_state",
        HMCharacteristicTypeCurrentLightLevel: "current_light_level",
        HMCharacteristicTypeBatteryLevel: "battery_level",
        HMCharacteristicTypeChargingState: "charging_state",
        HMCharacteristicTypeStatusLowBattery: "low_battery",
        HMCharacteristicTypeColorTemperature: "color_temperature",
        HMCharacteristicTypeCurrentPosition: "current_position",
        HMCharacteristicTypeTargetPosition: "target_position",
        HMCharacteristicTypePositionState: "position_state",
        HMCharacteristicTypeName: "name",
        HMCharacteristicTypeIdentify: "identify",
        HMCharacteristicTypeOutletInUse: "outlet_in_use",
        HMCharacteristicTypeCurrentFanState: "current_fan_state",
        HMCharacteristicTypeTargetFanState: "target_fan_state",
        HMCharacteristicTypeRotationDirection: "rotation_direction",
        HMCharacteristicTypeRotationSpeed: "rotation_speed",
        HMCharacteristicTypeSwingMode: "swing_mode",
        HMCharacteristicTypeActive: "active",
        HMCharacteristicTypeCurrentAirPurifierState: "air_purifier_state",
        HMCharacteristicTypeTargetAirPurifierState: "target_air_purifier_state",
        HMCharacteristicTypeAirQuality: "air_quality",
        HMCharacteristicTypeSmokeDetected: "smoke_detected",
        HMCharacteristicTypeCarbonMonoxideDetected: "carbon_monoxide_detected",
        HMCharacteristicTypeCarbonDioxideDetected: "carbon_dioxide_detected",
        HMCharacteristicTypeStatusActive: "status_active",
        HMCharacteristicTypeStatusFault: "status_fault",
        HMCharacteristicTypeStatusTampered: "status_tampered",
        HMCharacteristicTypeInputEvent: "input_event",
        HMCharacteristicTypeOccupancyDetected: "occupancy_detected",
        HMCharacteristicTypeVolume: "volume",
        HMCharacteristicTypeMute: "mute",
        HMCharacteristicTypeLockPhysicalControls: "lock_physical_controls",
        // Accessory Information service. HAP UUIDs spelled out because the matching
        // HMCharacteristicType constants are deprecated in favor of HMAccessory properties.
        "00000020-0000-1000-8000-0026BB765291": "manufacturer",
        "00000021-0000-1000-8000-0026BB765291": "model",
        "00000030-0000-1000-8000-0026BB765291": "serial_number",
        "00000052-0000-1000-8000-0026BB765291": "firmware_version",
        "00000053-0000-1000-8000-0026BB765291": "hardware_version",
        "00000054-0000-1000-8000-0026BB765291": "software_version",
    ]

    /// Returns a human-readable name for a characteristic type UUID.
    static func name(for characteristicType: String) -> String {
        typeNames[characteristicType] ?? characteristicType
    }

    /// Returns the HMCharacteristicType UUID for a human-readable snake_case name.
    static func characteristicType(forName name: String) -> String? {
        typeNames.first(where: { $0.value == name })?.key
    }

    // MARK: - Writable Characteristics

    /// Characteristic types that can be written to (controlled).
    static let writableTypes: Set<String> = [
        HMCharacteristicTypePowerState,
        HMCharacteristicTypeBrightness,
        HMCharacteristicTypeHue,
        HMCharacteristicTypeSaturation,
        HMCharacteristicTypeTargetTemperature,
        HMCharacteristicTypeTargetHeatingCooling,
        HMCharacteristicTypeTargetHeaterCoolerState,
        HMCharacteristicTypeHeatingThreshold,
        HMCharacteristicTypeCoolingThreshold,
        HMCharacteristicTypeTargetLockMechanismState,
        HMCharacteristicTypeTargetDoorState,
        HMCharacteristicTypeTargetPosition,
        HMCharacteristicTypeColorTemperature,
        HMCharacteristicTypeTargetFanState,
        HMCharacteristicTypeRotationSpeed,
        HMCharacteristicTypeRotationDirection,
        HMCharacteristicTypeSwingMode,
        HMCharacteristicTypeActive,
        HMCharacteristicTypeTargetAirPurifierState,
        HMCharacteristicTypeTargetRelativeHumidity,
        HMCharacteristicTypeVolume,
        HMCharacteristicTypeMute,
        HMCharacteristicTypeIdentify,
    ]

    /// Returns true if the characteristic type is writable.
    static func isWritable(_ characteristicType: String) -> Bool {
        writableTypes.contains(characteristicType)
    }

    // MARK: - Webhook Filtering

    /// Characteristic names (snake_case) that represent commands/controls or static metadata,
    /// not observable state changes. Excluded from webhook trigger lists.
    private static let commandOnlyNames: Set<String> = [
        "target_door_state",
        "target_heating_cooling",
        "target_temperature",
        "target_heater_cooler_state",
        "heating_threshold",
        "cooling_threshold",
        "target_humidity",
        "target_position",
        "target_fan_state",
        "target_air_purifier_state",
        "lock_target_state",
        "temperature_units",
        "identify",
        "name",
        "manufacturer",
        "model",
        "serial_number",
        "firmware_version",
        "hardware_version",
        "software_version",
    ]

    /// Returns true if a characteristic name (snake_case) represents observable state
    /// suitable for webhook notifications, rather than a command/control.
    static func isWebhookRelevant(_ name: String) -> Bool {
        !commandOnlyNames.contains(name)
    }

    // MARK: - Display Names

    /// User-friendly display names for characteristics shown in the settings UI.
    private static let displayNames: [String: String] = [
        "power": "Power",
        "brightness": "Brightness",
        "hue": "Hue",
        "saturation": "Saturation",
        "current_temperature": "Temperature",
        "current_heating_cooling": "Heating/Cooling Mode",
        "current_heater_cooler_state": "Heater/Cooler State",
        "current_humidity": "Humidity",
        "lock_current_state": "Lock Status",
        "current_door_state": "Door Open/Closed",
        "obstruction_detected": "Obstruction Detected",
        "motion_detected": "Motion Detected",
        "contact_state": "Contact Sensor",
        "current_light_level": "Light Level",
        "color_temperature": "Color Temperature",
        "current_position": "Position",
        "position_state": "Position State",
        "outlet_in_use": "Outlet In Use",
        "current_fan_state": "Fan State",
        "rotation_direction": "Rotation Direction",
        "rotation_speed": "Rotation Speed",
        "swing_mode": "Swing Mode",
        "active": "Active",
        "air_purifier_state": "Air Purifier State",
        "air_quality": "Air Quality",
        "smoke_detected": "Smoke Detected",
        "carbon_monoxide_detected": "CO Detected",
        "carbon_dioxide_detected": "CO2 Detected",
        "status_active": "Device Active",
        "status_fault": "Fault Status",
        "status_tampered": "Tampered",
        "input_event": "Button Press",
        "occupancy_detected": "Presence Detected",
        "volume": "Volume",
        "mute": "Muted",
        "lock_physical_controls": "Child Lock",
        "battery_level": "Battery Level",
        "low_battery": "Low Battery",
        "charging_state": "Charging State",
        "temperature_units": "Temperature Units",
    ]

    /// Returns a user-friendly display name for a characteristic snake_case key.
    static func displayName(for key: String) -> String {
        displayNames[key] ?? key.replacingOccurrences(of: "_", with: " ").capitalized
    }

    // MARK: - Category Names

    /// Returns a human-readable category name for an accessory category type.
    static func categoryName(for categoryType: String) -> String {
        switch categoryType {
        case HMAccessoryCategoryTypeLightbulb: return "lightbulb"
        case HMAccessoryCategoryTypeSwitch: return "switch"
        case HMAccessoryCategoryTypeThermostat: return "thermostat"
        case HMAccessoryCategoryTypeDoorLock: return "lock"
        case HMAccessoryCategoryTypeGarageDoorOpener: return "garage_door"
        case HMAccessoryCategoryTypeDoor: return "door"
        case HMAccessoryCategoryTypeFan: return "fan"
        case HMAccessoryCategoryTypeOutlet: return "outlet"
        case HMAccessoryCategoryTypeSensor: return "sensor"
        case HMAccessoryCategoryTypeSecuritySystem: return "security_system"
        case HMAccessoryCategoryTypeProgrammableSwitch: return "programmable_switch"
        case HMAccessoryCategoryTypeWindow: return "window"
        case HMAccessoryCategoryTypeWindowCovering: return "window_covering"
        case HMAccessoryCategoryTypeAirPurifier: return "air_purifier"
        case HMAccessoryCategoryTypeBridge: return "bridge"
        case HMAccessoryCategoryTypeIPCamera: return "camera"
        case HMAccessoryCategoryTypeVideoDoorbell: return "doorbell"
        case HMAccessoryCategoryTypeRangeExtender: return "range_extender"
        case HMAccessoryCategoryTypeAirConditioner: return "air_conditioner"
        case HMAccessoryCategoryTypeAirDehumidifier: return "air_dehumidifier"
        case HMAccessoryCategoryTypeAirHeater: return "air_heater"
        case HMAccessoryCategoryTypeAirHumidifier: return "air_humidifier"
        case HMAccessoryCategoryTypeAudioReceiver: return "audio_receiver"
        case HMAccessoryCategoryTypeFaucet: return "faucet"
        case HMAccessoryCategoryTypeShowerHead: return "shower_head"
        case HMAccessoryCategoryTypeSprinkler: return "sprinkler"
        case HMAccessoryCategoryTypeSpeaker: return "speaker"
        case HMAccessoryCategoryTypeTelevision: return "television"
        case HMAccessoryCategoryTypeTelevisionSetTopBox: return "set_top_box"
        case HMAccessoryCategoryTypeTelevisionStreamingStick: return "streaming_stick"
        case HMAccessoryCategoryTypeWiFiRouter: return "wifi_router"
        default: return "other"
        }
    }

    // MARK: - Service-Based Category Inference

    /// Maps every `HMServiceType*` constant from the HomeKit SDK to a category name.
    /// Built exhaustively from the SDK headers — gaps are visible by comparing against
    /// `HMServiceTypes.h`. Services that don't imply a device category (metadata,
    /// supplementary) are omitted intentionally and listed in the comment below.
    ///
    /// Omitted (supplementary/metadata services, not device categories):
    ///   AccessoryInformation, Battery, FilterMaintenance, InputSource, Label,
    ///   LockManagement
    private static let serviceCategoryMap: [String: String] = [
        // Lighting
        HMServiceTypeLightbulb: "lightbulb",

        // Climate
        HMServiceTypeThermostat: "thermostat",
        HMServiceTypeHeaterCooler: "thermostat",
        HMServiceTypeFan: "fan",
        HMServiceTypeVentilationFan: "fan",
        HMServiceTypeAirPurifier: "air_purifier",
        HMServiceTypeHumidifierDehumidifier: "air_purifier",

        // Locks & doors
        HMServiceTypeLockMechanism: "lock",
        HMServiceTypeGarageDoorOpener: "garage_door",
        HMServiceTypeDoorbell: "doorbell",
        HMServiceTypeDoor: "door",

        // Window coverings
        HMServiceTypeWindowCovering: "window_covering",
        HMServiceTypeWindow: "window",
        HMServiceTypeSlats: "window_covering",

        // Power
        HMServiceTypeOutlet: "outlet",
        HMServiceTypeSwitch: "switch",
        HMServiceTypeStatelessProgrammableSwitch: "programmable_switch",
        HMServiceTypeStatefulProgrammableSwitch: "programmable_switch",

        // Security & cameras
        HMServiceTypeSecuritySystem: "security_system",
        HMServiceTypeCameraControl: "camera",
        HMServiceTypeCameraRTPStreamManagement: "camera",
        // HKSV (HomeKit Secure Video) services — no HMServiceType constants exist for these
        "0000021A-0000-1000-8000-0026BB765291": "camera",  // Camera Operating Mode
        "00000204-0000-1000-8000-0026BB765291": "camera",  // Camera Recording Management

        // Water
        HMServiceTypeIrrigationSystem: "irrigation",
        HMServiceTypeValve: "valve",
        HMServiceTypeFaucet: "faucet",

        // Media
        HMServiceTypeTelevision: "television",
        HMServiceTypeSpeaker: "speaker",
        HMServiceTypeMicrophone: "speaker",

        // Network
        HMServiceTypeWiFiRouter: "network",
        HMServiceTypeWiFiSatellite: "network",

        // Sensors (all map to "sensor")
        HMServiceTypeMotionSensor: "sensor",
        HMServiceTypeContactSensor: "sensor",
        HMServiceTypeTemperatureSensor: "sensor",
        HMServiceTypeHumiditySensor: "sensor",
        HMServiceTypeLeakSensor: "sensor",
        HMServiceTypeSmokeSensor: "sensor",
        HMServiceTypeCarbonMonoxideSensor: "sensor",
        HMServiceTypeCarbonDioxideSensor: "sensor",
        HMServiceTypeLightSensor: "sensor",
        HMServiceTypeOccupancySensor: "sensor",
        HMServiceTypeAirQualitySensor: "sensor",
    ]

    /// Priority order for category resolution when multiple services are present.
    /// More specific device types are checked first (e.g., a thermostat with a
    /// temperature sensor should be classified as "thermostat", not "sensor").
    private static let categoryPriority: [String] = [
        "lightbulb", "thermostat", "lock", "garage_door", "doorbell",
        "door", "window_covering", "window", "outlet", "fan",
        "air_purifier", "security_system", "television", "irrigation",
        "valve", "faucet", "camera", "speaker", "network",
        "switch", "programmable_switch", "sensor",
    ]

    /// Returns the service category for a single HMService type string (e.g. "lightbulb", "garage_door").
    /// Returns nil for unknown or supplementary service types.
    static func serviceCategory(for serviceType: String) -> String? {
        serviceCategoryMap[serviceType]
    }

    /// Returns the best category name for an accessory, falling back to service-based
    /// inference when the manufacturer-provided category is generic ("other").
    ///
    /// Many accessories (especially bridged ones from Aqara, SmartThings, Lutron, etc.)
    /// report a generic category type even though their services correctly describe
    /// their capabilities. This method checks the accessory's services as a fallback.
    static func inferredCategoryName(for accessory: HMAccessory) -> String {
        let category = categoryName(for: accessory.category.categoryType)
        if category != "other" {
            return category
        }

        // Collect candidate categories from all services
        var candidates = Set<String>()
        for service in accessory.services {
            if let cat = serviceCategoryMap[service.serviceType] {
                candidates.insert(cat)
            }
        }

        // Return the highest-priority match
        for cat in categoryPriority {
            if candidates.contains(cat) {
                return cat
            }
        }

        return "other"
    }

    // MARK: - Value Formatting

    static func isCelsiusTemperature(_ characteristicType: String) -> Bool {
        switch characteristicType {
        case HMCharacteristicTypeCurrentTemperature, HMCharacteristicTypeTargetTemperature,
             HMCharacteristicTypeHeatingThreshold, HMCharacteristicTypeCoolingThreshold:
            return true
        default:
            return false
        }
    }

    /// Formats a characteristic value for display, handling enums like door/lock states.
    /// Temperature values are converted to the configured unit (F/C).
    static func formatValue(
        _ value: Any?, for characteristicType: String, config: HomeClawConfig? = nil
    ) -> String {
        guard let value else { return "--" }
        if isCelsiusTemperature(characteristicType), let number = value as? NSNumber {
            return (config ?? .shared).formatTemperature(number.doubleValue)
        }

        if let modes = hvacModes[characteristicType], let number = value as? Int {
            return modes[number] ?? String(number)
        }

        switch characteristicType {
        case HMCharacteristicTypeCurrentLockMechanismState,
             HMCharacteristicTypeTargetLockMechanismState:
            if let intVal = value as? Int {
                switch intVal {
                case HMCharacteristicValueLockMechanismState.unsecured.rawValue: return "unlocked"
                case HMCharacteristicValueLockMechanismState.secured.rawValue: return "locked"
                case HMCharacteristicValueLockMechanismState.jammed.rawValue: return "jammed"
                case HMCharacteristicValueLockMechanismState.unknown.rawValue: return "unknown"
                default: return "\(intVal)"
                }
            }

        case HMCharacteristicTypeCurrentDoorState,
             HMCharacteristicTypeTargetDoorState:
            if let intVal = value as? Int {
                switch intVal {
                case HMCharacteristicValueDoorState.open.rawValue: return "open"
                case HMCharacteristicValueDoorState.closed.rawValue: return "closed"
                case HMCharacteristicValueDoorState.opening.rawValue: return "opening"
                case HMCharacteristicValueDoorState.closing.rawValue: return "closing"
                case HMCharacteristicValueDoorState.stopped.rawValue: return "stopped"
                default: return "\(intVal)"
                }
            }

        case HMCharacteristicTypeInputEvent:
            if let intVal = value as? Int {
                switch intVal {
                case 0: return "single_press"
                case 1: return "double_press"
                case 2: return "long_press"
                default: return "press_\(intVal)"
                }
            }

        case HMCharacteristicTypePowerState,
             HMCharacteristicTypeObstructionDetected,
             HMCharacteristicTypeMotionDetected,
             HMCharacteristicTypeOccupancyDetected,
             HMCharacteristicTypeStatusActive,
             HMCharacteristicTypeOutletInUse,
             HMCharacteristicTypeMute:
            if let boolVal = value as? Bool {
                return boolVal ? "true" : "false"
            }

        default:
            break
        }

        return "\(value)"
    }

    /// Security states are numeric enums, including when used as trigger or condition operands.
    static func isSecurityState(_ name: String) -> Bool {
        name == "security_system_current_state" || name == "security_system_target_state"
    }

    static func securityStateValue(_ raw: String, property: String) -> NSNumber? {
        guard isSecurityState(property) else { return nil }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let names = ["stay": 0, "away": 1, "night": 2, "disarmed": 3, "triggered": 4]
        guard let value = names[token] ?? Int(token),
              (0...(property == "security_system_current_state" ? 4 : 3)).contains(value) else { return nil }
        return NSNumber(value: value)
    }

    static func isHeaterCoolerState(_ characteristicType: String?) -> Bool {
        characteristicType == HMCharacteristicTypeCurrentHeaterCoolerState
            || characteristicType == HMCharacteristicTypeTargetHeaterCoolerState
    }

    static let hvacModes: [String: [Int: String]] = [
        HMCharacteristicTypeCurrentHeatingCooling: [
            HMCharacteristicValueCurrentHeatingCooling.off.rawValue: "off",
            HMCharacteristicValueCurrentHeatingCooling.heat.rawValue: "heat",
            HMCharacteristicValueCurrentHeatingCooling.cool.rawValue: "cool",
        ],
        HMCharacteristicTypeTargetHeatingCooling: [
            HMCharacteristicValueHeatingCooling.off.rawValue: "off",
            HMCharacteristicValueHeatingCooling.heat.rawValue: "heat",
            HMCharacteristicValueHeatingCooling.cool.rawValue: "cool",
            HMCharacteristicValueHeatingCooling.auto.rawValue: "auto",
        ],
        HMCharacteristicTypeCurrentHeaterCoolerState: [
            HMCharacteristicValueCurrentHeaterCoolerState.inactive.rawValue: "inactive",
            HMCharacteristicValueCurrentHeaterCoolerState.idle.rawValue: "idle",
            HMCharacteristicValueCurrentHeaterCoolerState.heating.rawValue: "heating",
            HMCharacteristicValueCurrentHeaterCoolerState.cooling.rawValue: "cooling",
        ],
        HMCharacteristicTypeTargetHeaterCoolerState: [
            HMCharacteristicValueTargetHeaterCoolerState.automatic.rawValue: "auto",
            HMCharacteristicValueTargetHeaterCoolerState.heat.rawValue: "heat",
            HMCharacteristicValueTargetHeaterCoolerState.cool.rawValue: "cool",
        ],
    ]

    static func namedHVACMode(_ raw: String, characteristicType: String) -> Int? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name: String
        switch (characteristicType, token) {
        case (HMCharacteristicTypeCurrentHeaterCoolerState, "heat"): name = "heating"
        case (HMCharacteristicTypeCurrentHeaterCoolerState, "cool"): name = "cooling"
        case (HMCharacteristicTypeTargetHeaterCoolerState, "automatic"): name = "auto"
        default: name = token
        }
        return hvacModes[characteristicType]?.first(where: { $0.value == name })?.key
    }

    static func hvacStateValue(_ raw: String, characteristicType: String) -> Int? {
        if let number = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           !isHeaterCoolerState(characteristicType) || hvacModes[characteristicType]?[number] != nil {
            return number
        }
        return namedHVACMode(raw, characteristicType: characteristicType)
    }

    private static let enumMaximums: [String: Int] = [
        "temperature_units": 1,
        "lock_current_state": 3, "lock_target_state": 1,
        "current_door_state": 4, "target_door_state": 1,
        "contact_state": 1, "charging_state": 2, "low_battery": 1,
        "position_state": 2, "current_fan_state": 2, "target_fan_state": 1,
        "rotation_direction": 1, "swing_mode": 1, "active": 1,
        "air_purifier_state": 2, "target_air_purifier_state": 1, "air_quality": 5,
        "smoke_detected": 1, "carbon_monoxide_detected": 1, "carbon_dioxide_detected": 1,
        "status_fault": 1, "status_tampered": 1, "input_event": 2, "occupancy_detected": 1,
        "lock_physical_controls": 1,
    ]

    static func allowsInteger(
        _ value: NSNumber, characteristicType: String?, validValues: [NSNumber]? = nil,
        minimum: NSNumber? = nil, maximum: NSNumber? = nil
    ) -> Bool {
        if let validValues, !validValues.isEmpty {
            return validValues.contains { value.compare($0) == .orderedSame }
        }
        if minimum != nil || maximum != nil {
            return minimum.map { value.compare($0) != .orderedAscending } != false
                && maximum.map { value.compare($0) != .orderedDescending } != false
        }
        guard let characteristicType else { return true }
        if let modes = hvacModes[characteristicType] {
            return modes[value.intValue] != nil
        }
        if let maximum = enumMaximums[name(for: characteristicType)] {
            return (0...maximum).contains(value.intValue)
        }
        return true
    }

    /// Parses a string value into the appropriate type for writing to a characteristic.
    static func parseValue(_ stringValue: String, for characteristic: HMCharacteristic) -> Any? {
        let property = name(for: characteristic.characteristicType)
        if isSecurityState(property) {
            return securityStateValue(stringValue, property: property)
        }
        return parseValue(
            stringValue,
            format: characteristic.metadata?.format,
            characteristicType: characteristic.characteristicType,
            validValues: characteristic.metadata?.validValues,
            minimum: characteristic.metadata?.minimumValue,
            maximum: characteristic.metadata?.maximumValue
        )
    }

    /// Demo accessories supply a synthetic format but use the live value parser.
    static func parseValue(
        _ raw: String,
        format: String?,
        characteristicType: String? = nil,
        validValues: [NSNumber]? = nil,
        minimum: NSNumber? = nil,
        maximum: NSNumber? = nil
    ) -> Any? {
        func allows(_ value: NSNumber) -> Bool {
            allowsInteger(value, characteristicType: characteristicType, validValues: validValues,
                          minimum: minimum, maximum: maximum)
        }

        let stringValue = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let characteristicType, hvacModes[characteristicType] != nil {
            guard let state = Int(stringValue) ?? namedHVACMode(stringValue, characteristicType: characteristicType),
                  allows(NSNumber(value: state)) else { return nil }
            return state
        }

        // Boolean types
        if format == HMCharacteristicMetadataFormatBool {
            switch stringValue.lowercased() {
            case "true", "on", "1", "yes": return true
            case "false", "off", "0", "no": return false
            default: return nil
            }
        }

        // Integer types
        if format == HMCharacteristicMetadataFormatInt
            || format == HMCharacteristicMetadataFormatUInt8
            || format == HMCharacteristicMetadataFormatUInt16
            || format == HMCharacteristicMetadataFormatUInt32
            || format == HMCharacteristicMetadataFormatUInt64
        {
            let value: Int? = switch stringValue.lowercased() {
            case "locked", "secured": HMCharacteristicValueTargetLockMechanismState.secured.rawValue
            case "unlocked", "unsecured": HMCharacteristicValueTargetLockMechanismState.unsecured.rawValue
            case "open": HMCharacteristicValueDoorState.open.rawValue
            case "closed": HMCharacteristicValueDoorState.closed.rawValue
            case "off": 0
            case "heat": 1
            case "cool": 2
            case "auto": 3
            default: Int(stringValue)
            }
            if let value {
                return allows(NSNumber(value: value)) ? value : nil
            }
            if format == HMCharacteristicMetadataFormatUInt64, let value = UInt64(stringValue),
               allows(NSNumber(value: value)) {
                return value
            }
            return nil
        }

        // Float types
        if format == HMCharacteristicMetadataFormatFloat {
            return Float(stringValue)
        }

        return raw
    }
}
