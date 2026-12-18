import Foundation

/// Inject only the HomeKit operation so control requests can be exercised without live devices.
@MainActor
protocol MCPAccessoryControl: Sendable {
    func controlAccessory(
        id: String, characteristic: String, value: String, homeID: String?,
        serviceType: String?, serviceName: String?, serviceID: String?, serviceIndex: Int?,
        dryRun: Bool, verify: Bool
    ) async throws -> [String: Any]
}

extension HomeKitManager: MCPAccessoryControl {}

/// Shared by the local socket relay and the read-only HTTP transport.
/// The existing Node stdio server still sends individual socket commands.
enum ToolHandlers {
    // Generated from lib/schemas.js; reviewed as plain JSON.
    // Check/regenerate: node scripts/check-mcp-schema-parity.mjs [--write]
    static let allToolsJSON: Data = Data(#"""
    [
      {
        "name": "homekit_status",
        "description": "Check HomeClaw status — shows connectivity, home count, and accessory count.",
        "inputSchema": {
          "type": "object",
          "properties": {}
        }
      },
      {
        "name": "homekit_accessories",
        "description": "Manage HomeKit accessories: list all, get details, get_lock_state (read-only current bolt read, six-second read timeout; requires exact home_id, accessory_id and service_id UUIDs; inspect read.succeeded and observed_at, other values are last_known), search by name/room/category, or control (set characteristic values). Returns only accessories visible under the current filter configuration. Defaults to configured home if home_id not specified.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "action": {
              "type": "string",
              "enum": [
                "list",
                "get",
                "get_lock_state",
                "search",
                "control"
              ],
              "description": "Action to perform. Default: list"
            },
            "home_id": {
              "type": "string",
              "description": "Filter by home UUID. Defaults to configured home if not specified."
            },
            "room": {
              "type": "string",
              "description": "Filter by room name (list action only)"
            },
            "accessory_id": {
              "type": "string",
              "description": "Accessory UUID or name (get/control); exact UUID required for get_lock_state"
            },
            "query": {
              "type": "string",
              "description": "Search query — matches name, room, category (search action)"
            },
            "category": {
              "type": "string",
              "description": "Filter by category e.g. lightbulb, lock, thermostat (search action)"
            },
            "characteristic": {
              "type": "string",
              "description": "Characteristic to set e.g. power, brightness, target_temperature (control action)"
            },
            "value": {
              "type": "string",
              "description": "Value to set e.g. true, 75, locked (control action)"
            },
            "service_type": {
              "type": "string",
              "description": "Service TYPE UUID to narrow the target when the characteristic exists on multiple services (control action). Note: every channel of a multi-gang switch shares one service type, so this alone cannot pick a channel — use service_name or service_index for that."
            },
            "service_name": {
              "type": "string",
              "description": "Name or unique UUID of the specific service to write to (control action). This is how you pick one channel of a multi-gang switch. Both values are listed in the ambiguity error and in the get action output."
            },
            "service_id": {
              "type": "string",
              "description": "Unique UUID of the specific service (required for get_lock_state; also used by control). Listed as `service_id` in the ambiguity error and as `id` per service in the get action output. Use this when two services share a name."
            },
            "service_index": {
              "type": "number",
              "description": "Channel number (ServiceLabelIndex) of the specific service to write to, e.g. 1 for the first gang (control action). Listed as `index` in the get action output when the accessory reports one."
            },
            "verify": {
              "type": "boolean",
              "description": "Default true (control action). After writing, a fresh targeted read must confirm the value or the result is write_unconfirmed. A HomeKit write error is write_failed. Check current state before issuing another write. Set false only for accessories whose readback is unreliable; the response then carries verification_skipped: \"disabled\"."
            },
            "no_refresh": {
              "type": "boolean",
              "description": "Skip live characteristic reads and return last-known + static values only (get action). Much faster and avoids per-call slowdowns when reading many accessories in sequence; safe for static metadata like serial number, model, and firmware."
            }
          }
        }
      },
      {
        "name": "homekit_rooms",
        "description": "List HomeKit rooms and their accessories. Defaults to configured home if home_id not specified.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "home_id": {
              "type": "string",
              "description": "Filter by home UUID. Defaults to configured home if not specified."
            }
          }
        }
      },
      {
        "name": "homekit_scenes",
        "description": "List, inspect, trigger, or update HomeKit scenes (action sets). Defaults to configured home if home_id not specified.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "action": {
              "type": "string",
              "enum": [
                "list",
                "get",
                "trigger",
                "update"
              ],
              "description": "Action to perform. Default: list. \"get\" returns scene actions. \"update\" adds or changes the specified actions in place, preserves omitted actions, and rejects the entire request if any target fails to resolve exactly."
            },
            "home_id": {
              "type": "string",
              "description": "Filter by home UUID. Defaults to configured home if not specified."
            },
            "scene_id": {
              "type": "string",
              "description": "Scene UUID or name (get, trigger, or update)."
            },
            "actions": {
              "type": "array",
              "description": "Update merges these actions into the current scene. An empty array leaves the scene unchanged. Pass rows from get or specify an exact target and a string value.",
              "items": {
                "type": "object",
                "required": [
                  "value"
                ],
                "properties": {
                  "accessory_id": {
                    "type": "string",
                    "description": "Exact accessory UUID (preferred)."
                  },
                  "accessory": {
                    "type": "string",
                    "description": "Exact accessory name or UUID when accessory_id is omitted."
                  },
                  "room": {
                    "type": "string",
                    "description": "Room name to disambiguate an accessory name."
                  },
                  "characteristic": {
                    "type": "string",
                    "description": "Characteristic name or type UUID. The property alias is also accepted."
                  },
                  "property": {
                    "type": "string",
                    "description": "Alias for characteristic."
                  },
                  "service_id": {
                    "type": "string",
                    "description": "Service UUID to select a single service."
                  },
                  "service_name": {
                    "type": "string",
                    "description": "Service name to select a single service."
                  },
                  "service_index": {
                    "type": [
                      "integer",
                      "string"
                    ],
                    "description": "One-based service index. Get may return this as a string."
                  },
                  "value": {
                    "type": "string",
                    "description": "Target value. String characteristics preserve the exact text."
                  }
                }
              }
            },
            "dry_run": {
              "type": "boolean",
              "description": "Validate and preview the update without changing the scene."
            }
          }
        }
      },
      {
        "name": "homekit_device_map",
        "description": "Get an LLM-optimized device map organized by home/zone/room with semantic types, auto-generated aliases, controllable characteristics, and state summaries. Use this to understand the full device landscape before controlling devices.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "home_id": {
              "type": "string",
              "description": "Filter by home UUID. Defaults to configured home if not specified."
            }
          }
        }
      },
      {
        "name": "homekit_manage",
        "description": "Manage HomeKit structure: rename accessories or individual services (e.g. the \"Switch 2\" gang of a dual relay), set a switch or outlet's Display As (light/fan), list and manage Home app accessory groups (one tile for several accessories or gangs), assign rooms (with UUID support for duplicate names), create/rename/remove rooms, remove accessories, create/remove zones, and manage zone membership. All actions support dry_run for safe previews.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "action": {
              "type": "string",
              "enum": [
                "rename",
                "set_display_as",
                "remove_accessory",
                "assign_rooms",
                "create_room",
                "rename_room",
                "remove_room",
                "create_zone",
                "remove_zone",
                "add_room_to_zone",
                "remove_room_from_zone",
                "list_groups",
                "create_group",
                "add_to_group",
                "remove_from_group",
                "rename_group",
                "delete_group"
              ],
              "description": "Management action to perform"
            },
            "home_id": {
              "type": "string",
              "description": "Home UUID or name. Defaults to configured home."
            },
            "id": {
              "type": "string",
              "description": "Accessory, room, or zone name/UUID (action-dependent). For rename and set_display_as, may also be a service UUID (the per-service `id` in homekit_accessories get output) to target that one service."
            },
            "new_name": {
              "type": "string",
              "description": "New name for rename actions"
            },
            "display_as": {
              "type": "string",
              "enum": [
                "light",
                "fan",
                "switch",
                "outlet",
                "default"
              ],
              "description": "What a switch or outlet service displays as (set_display_as action), matching the Home app's Display As: light, fan, or the service's own type (switch for a switch service, outlet for an outlet; default also restores it). Only switch and outlet services support this."
            },
            "service_type": {
              "type": "string",
              "description": "Service TYPE UUID to narrow the target service (rename and set_display_as actions). Every channel of a multi-gang switch shares one service type, so use service_name, service_index, or service_id to pick a channel."
            },
            "service_name": {
              "type": "string",
              "description": "Name or unique UUID of the one service to act on (rename and set_display_as actions), e.g. \"Switch 2\". With rename, renames only that service instead of the accessory."
            },
            "service_id": {
              "type": "string",
              "description": "Unique UUID of the one service to act on (rename and set_display_as actions), listed as `id` per service in homekit_accessories get output."
            },
            "service_index": {
              "type": "number",
              "description": "Channel number (ServiceLabelIndex) of the one service to act on, e.g. 2 for the second gang (rename and set_display_as actions). Listed as `index` in homekit_accessories get output when the accessory reports one."
            },
            "name": {
              "type": "string",
              "description": "Name for create actions (create_room, create_zone, create_group)"
            },
            "group": {
              "type": "string",
              "description": "Group name or UUID (add_to_group, remove_from_group, rename_group, delete_group). Groups are listed by list_groups."
            },
            "members": {
              "type": "array",
              "items": {
                "type": "string"
              },
              "description": "Group members (create_group, add_to_group, remove_from_group): accessory names/UUIDs, or service UUIDs (the per-service `id` in homekit_accessories get output) to use one gang of a multi-gang accessory. An accessory with several controllable services is an error listing them."
            },
            "allow_mixed": {
              "type": "boolean",
              "description": "Allow group members of different kinds (create_group, add_to_group). Default false: like the Home app, a group holds one kind (lights with lights; a switch displayed as a light counts as a light). Members must always be a light, switch, outlet, fan, or window covering."
            },
            "room": {
              "type": "string",
              "description": "Room name/UUID (zone membership actions)"
            },
            "zone": {
              "type": "string",
              "description": "Zone name/UUID (zone membership actions)"
            },
            "assignments": {
              "type": "array",
              "items": {
                "type": "object",
                "properties": {
                  "uuid": {
                    "type": "string",
                    "description": "Accessory UUID (preferred for duplicate names)"
                  },
                  "accessory": {
                    "type": "string",
                    "description": "Accessory name (fallback, case-insensitive)"
                  },
                  "room": {
                    "type": "string",
                    "description": "Target room name (created if missing)"
                  }
                },
                "required": [
                  "room"
                ]
              },
              "description": "Array of room assignments (assign_rooms action). Each must have \"room\" plus either \"uuid\" or \"accessory\"."
            },
            "dry_run": {
              "type": "boolean",
              "description": "Preview changes without applying (default: false)"
            }
          },
          "required": [
            "action"
          ]
        }
      },
      {
        "name": "homekit_config",
        "description": "View or update HomeClaw configuration. Set a default home, or configure device filtering to control which accessories are exposed.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "action": {
              "type": "string",
              "enum": [
                "get",
                "set"
              ],
              "description": "Action to perform. Default: get"
            },
            "default_home_id": {
              "type": "string",
              "description": "Home UUID or name to set as active home (set action). All commands operate on the active home."
            },
            "accessory_filter_mode": {
              "type": "string",
              "enum": [
                "all",
                "allowlist"
              ],
              "description": "Filter mode: \"all\" exposes every accessory, \"allowlist\" only exposes selected accessories (set action)."
            },
            "allowed_accessory_ids": {
              "type": "array",
              "items": {
                "type": "string"
              },
              "description": "Array of accessory UUIDs to expose when filter mode is \"allowlist\" (set action)."
            }
          }
        }
      },
      {
        "name": "homekit_automations",
        "description": "Use action=append_event to preview adding one explicit boolean/numeric characteristic event to an existing event automation as an OR alternative under its unchanged predicate. Pass id, accessory_id, characteristic, trigger_value and optional service selectors. Only apply=true with a fresh fingerprint writes. Use action=retarget_event with event_id from get to preview replacing exactly one existing explicit boolean/numeric characteristic event with a new target/value; it preserves unrelated trigger events. Retarget apply requires a fresh fingerprint from the same proposal. Use action=edit_threshold with a current threshold event_id and threshold_min and/or threshold_max in native units; omission preserves the existing bound and absent sides stay absent. Apply requires the exact preview fingerprint. Callback/readback failures report failed/unverified without retry or rollback; HomeKit offers no atomic compare-and-swap or independent iCloud readback. Unsupported event/action payloads are refused. Manage HomeKit automations. List existing automations, inspect their events and linked scenes, create automations triggered by any characteristic change (button presses, motion sensors, contact sensors, occupancy, etc.) or by a time of day (clock or sunrise/sunset), delete automations, or enable/disable them. For characteristic-change triggers use action=create with press_type (buttons) or characteristic+trigger_value (sensors). For a numeric sensor, pass characteristic with threshold_min and/or threshold_max instead of trigger_value to create an ordered threshold trigger (fires at or below, at or above, or within a range); an exact-value trigger on a continuous characteristic such as current_light_level effectively never fires. For time-of-day triggers use action=create_time with the `time` field (HH:MM, sunrise, sunset, or <sun-event>±N). For people arriving or leaving home use action=create_presence with presence_event (arrives, leaves, first_arrives, last_leaves) and optional presence_users (home = anyone in the home, the default; current = only you); e.g. presence_event=arrives with a condition that Vacation Mode power is true means \"when anyone arrives home, only if Vacation Mode is on\". Presence triggers need location turned on for the home in the Home app. All create actions accept the same predicate vocabulary: weekdays, conditions, time_after, time_before, duration_seconds. Use duration_seconds to auto-revert actions after N seconds (e.g. motion-triggered lights or sunset porch lights that turn off after a delay). Use action=migrate_actions with old_accessory and new_accessories to plan replacing an accessory in the action sets automations run (optionally scoped by id): each action set is classified visible_scene (editable in place, but shared with other automations and the scene tile) or hidden (automation-owned; third-party apps cannot write these, so status is unsupported with manual_steps), with status supported/unsupported/blocked, rollback snapshots, removals, additions and issues. It is plan-only unless apply=true, which writes supported visible scenes and verifies them with a re-read. Use action=add_condition to append a characteristic condition (ANDed) to an existing automation in place — the trigger UUID is preserved, so button bindings and Siri references survive. Use action=edit to change an existing automation in place, also preserving the UUID: pass only the fields to change — new_name, time (replaces all trigger events with a time-of-day event), weekdays ([] = every day), conditions (replaces all characteristic conditions; [] removes them), time_after/time_before (replace the whole time window; both [] removes it), duration_seconds or clear_duration. Kinds of conditions you do not pass are kept, including ones HomeClaw cannot decode. Timer automations accept only new_name. edit returns before, planned and changes, and after a real run the re-read automation with verified/mismatches. List/get also surface HMTimerTrigger automations (Apple Home native time automations) and HMCalendarEvent / HMSignificantTimeEvent / HMDurationEvent details on event triggers; result rows include trigger_type (\"button\" | \"characteristic\" | \"threshold\" | \"calendar\" | \"significant_time\" | \"presence\" | \"timer\" | \"orphaned\" | \"unknown\"; \"orphaned\" means the trigger has no event left, usually because the device it watched was removed, so it never fires) and, where applicable, fire_time, fire_date, and duration_seconds. Delete/enable/disable accept any trigger subtype. Note: the predicate-composition features (conditions, time_after/time_before, add_condition) are built on standard HMEventTrigger predicate composition — supported by Apple's HomeKit framework APIs but not yet surfaced in the Home app's Automations tab. They mirror the rule-editor capabilities exposed by third-party HomeKit apps like Controller for HomeKit. Rules created or modified this way execute correctly via HomeKit; use list/get to inspect them since they may not be editable from the Home app.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "action": {
              "type": "string",
              "enum": [
                "list",
                "get",
                "create",
                "create_time",
                "create_presence",
                "delete",
                "enable",
                "disable",
                "add_condition",
                "edit",
                "migrate_actions",
                "append_event",
                "retarget_event",
                "edit_threshold"
              ],
              "description": "Action to perform. Default: list"
            },
            "home_id": {
              "type": "string",
              "description": "Home UUID or name. Defaults to configured home."
            },
            "id": {
              "type": "string",
              "description": "Automation UUID or name (get/delete/enable/disable/add_condition/edit actions; optional filter for migrate_actions)"
            },
            "name": {
              "type": "string",
              "description": "Automation name (create / create_time / create_presence actions)"
            },
            "fingerprint": {
              "type": "string",
              "description": "Fingerprint from a fresh preview of the same append_event, retarget_event or edit_threshold proposal. Required with apply=true; expires on app restart. Detects changes to events, predicate identity, action sets, scheduling and selection. Does not provide atomic compare-and-swap."
            },
            "event_id": {
              "type": "string",
              "description": "Current UUID from an events row returned by get. Required for retarget_event or edit_threshold; never guess by position or reuse after an edit."
            },
            "threshold_min": {
              "type": [
                "string",
                "number"
              ],
              "description": "Finite lower bound in characteristic native units. With action=create it makes the trigger an ordered threshold event (fires at or above this value) instead of an exact-value match, and requires `characteristic`. With action=edit_threshold it sets the new lower bound of an existing range and requires an existing lower bound."
            },
            "threshold_max": {
              "type": [
                "string",
                "number"
              ],
              "description": "Finite upper bound in characteristic native units. With action=create it makes the trigger an ordered threshold event (fires at or below this value) instead of an exact-value match, and requires `characteristic`. With action=edit_threshold it sets the new upper bound of an existing range and requires an existing upper bound. Supply both bounds for a range; with action=create an omitted side is unbounded, while with action=edit_threshold an omitted side keeps its existing bound."
            },
            "service_name": {
              "type": "string",
              "description": "Name or unique UUID of the specific service to write to. This is how you pick one channel of a multi-gang switch. Both values are listed in the ambiguity error and in the get action output."
            },
            "service_id": {
              "type": "string",
              "description": "Unique UUID of the specific service to write to. Listed as `service_id` in the ambiguity error and as `id` per service in the get action output. Use this when two services share a name."
            },
            "new_name": {
              "type": "string",
              "description": "New automation name (edit action). The only field a timer automation (HMTimerTrigger) accepts."
            },
            "accessory_id": {
              "type": "string",
              "description": "Trigger accessory UUID or unambiguous name (create / append_event / retarget_event actions)"
            },
            "time": {
              "type": "string",
              "description": "Time of day the automation fires (create_time action, required). Format: \"HH:MM\" for a wall-clock time (e.g. \"06:30\", \"17:45\"; both fields must be zero-padded two digits — \"6:30\" is rejected), \"sunrise\"/\"sunset\" for sun-relative events, or \"<sun-event>±N\" where N is minutes (e.g. \"sunset-30\", \"sunrise+15\"). Offsets larger than 1440 minutes (24h) are rejected. Implemented as HMCalendarEvent for HH:MM and HMSignificantTimeEvent for sunrise/sunset. All other predicate flags (weekdays, conditions, time_after, time_before, duration_seconds) compose with `time` the same way they do on the create action — `time` is the trigger event, those are the gating predicates. On edit, `time` replaces all of the automation's trigger events (e.g. turns a motion automation into a sunset automation); the previous trigger is reported as replaced_trigger."
            },
            "presence_event": {
              "type": "string",
              "enum": [
                "arrives",
                "leaves",
                "first_arrives",
                "last_leaves",
                "anyone_arrives",
                "anyone_leaves"
              ],
              "description": "Presence trigger event (create_presence action, required). arrives (alias anyone_arrives) = every time someone arrives home; leaves (alias anyone_leaves) = every time someone leaves; first_arrives = the first person arrives while nobody is home; last_leaves = the last person leaves and the home is empty. Implemented as HMPresenceEvent. first_arrives, last_leaves and the anyone_* aliases require presence_users=home."
            },
            "presence_users": {
              "type": "string",
              "enum": [
                "home",
                "current"
              ],
              "description": "Whose presence counts (create_presence action). home (default) = anyone who shares the home; current = only the HomeKit user HomeClaw runs as."
            },
            "scene_id": {
              "type": "string",
              "description": "Scene UUID or name to trigger (create / create_time / create_presence actions). Alternative to actions."
            },
            "actions": {
              "type": "array",
              "items": {
                "type": "object",
                "properties": {
                  "accessory": {
                    "type": "string",
                    "description": "Target accessory UUID (strongly preferred) or name"
                  },
                  "property": {
                    "type": "string",
                    "description": "Characteristic to set (e.g., power, brightness, color_temperature)"
                  },
                  "characteristic": {
                    "type": "string",
                    "description": "Alias for \"property\" — provide one or the other"
                  },
                  "value": {
                    "type": "string",
                    "description": "Target value as string (e.g., \"true\", \"50\", \"344\")"
                  },
                  "room": {
                    "type": "string",
                    "description": "Room name for disambiguation (optional)"
                  },
                  "service_name": {
                    "type": "string",
                    "description": "Name or unique UUID of the specific service to write to. This is how you pick one channel of a multi-gang switch. Both values are listed in the ambiguity error and in the get action output."
                  },
                  "service_id": {
                    "type": "string",
                    "description": "Unique UUID of the specific service to write to. Listed as `service_id` in the ambiguity error and as `id` per service in the get action output. Use this when two services share a name."
                  },
                  "service_index": {
                    "type": "number",
                    "description": "Channel number (ServiceLabelIndex) of the specific service to write to, e.g. 1 for the first gang. Listed as `index` in the get action output when the accessory reports one."
                  }
                },
                "required": [
                  "accessory",
                  "value"
                ],
                "anyOf": [
                  {
                    "required": [
                      "property"
                    ]
                  },
                  {
                    "required": [
                      "characteristic"
                    ]
                  }
                ]
              },
              "description": "Inline actions for the automation (create / create_time / create_presence actions). Alternative to scene_id. Creates a scene named after the automation. Each action sets one characteristic on one accessory. Optional service_name / service_id / service_index pick one service when the property exists on several (e.g. the gangs of a dual relay); scenes get and automations get emit them on exactly those rows. Without one, an ambiguous row uses the first service and the response carries a `warnings` entry naming the candidates."
            },
            "press_type": {
              "type": "number",
              "enum": [
                0,
                1,
                2
              ],
              "description": "Button press type: 0=single (default), 1=double, 2=long press. For button triggers only; mutually exclusive with characteristic. (create action)"
            },
            "characteristic": {
              "type": "string",
              "description": "Characteristic name to trigger on (e.g., motion_detected, contact_state, occupancy_detected, current_temperature, security_system_current_state, security_system_target_state). Alternative to press_type for non-button triggers. (create action)"
            },
            "trigger_value": {
              "type": "string",
              "description": "Explicit value that triggers the automation, for create / append_event / retarget_event. Event append and retarget require a finite boolean/numeric value matching metadata; never defaults to any change. Security states accept 0/stay, 1/away, 2/night, 3/disarmed, and 4/triggered (current state only); both security characteristics are read-only through HomeClaw."
            },
            "service_index": {
              "type": "number",
              "description": "Button index for create, or positive service-label index for append_event or retarget_event. Ambiguous services require a selector."
            },
            "weekdays": {
              "type": "array",
              "items": {
                "type": "number",
                "enum": [
                  1,
                  2,
                  3,
                  4,
                  5,
                  6,
                  7
                ]
              },
              "description": "Restrict the automation to fire only on these weekdays (1=Sun, 2=Mon, ..., 7=Sat). When omitted, characteristic-trigger automations (create) fire every day; time-of-day automations (create_time) auto-fill all 7 days since iOS 15+ marks time-conditional automations without weekday gating as \"unreliable\". Setting time_after/time_before on create with no weekdays also auto-fills all 7 days and sets `weekdays_auto_filled: true` in the response. On edit, weekdays replaces the weekday gate and [] means every day; a time-based result without a gate is auto-filled the same way. (create / create_time / create_presence / edit actions)"
            },
            "conditions": {
              "type": "array",
              "items": {
                "type": "object",
                "properties": {
                  "accessory": {
                    "type": "string",
                    "description": "Condition accessory UUID (preferred) or name"
                  },
                  "property": {
                    "type": "string",
                    "description": "Characteristic name (e.g., contact_state, occupancy_detected, power, current_light_level)"
                  },
                  "characteristic": {
                    "type": "string",
                    "description": "Alias for \"property\" — provide one or the other"
                  },
                  "value": {
                    "type": "string",
                    "description": "Required value as string (e.g., \"true\", \"0\", \"50\"), compared using `operator`. A symbolic prefix (\"<30\") is also accepted and sets the operator for you."
                  },
                  "operator": {
                    "type": "string",
                    "enum": [
                      "==",
                      "!=",
                      "<",
                      "<=",
                      ">",
                      ">=",
                      "eq",
                      "ne",
                      "lt",
                      "lte",
                      "le",
                      "gt",
                      "gte",
                      "ge"
                    ],
                    "description": "Comparison applied to the value. Defaults to \"==\". Ordered comparisons (<, <=, >, >=) need a numeric characteristic and a numeric value; on/off, string and other non-numeric characteristics only support == and !=. This is how a numeric gate is expressed — e.g. current_light_level \"<\" 30 fires only when the room is darker than 30 lux. Mnemonics (eq, ne, lt, lte, le, gt, gte, ge) are accepted."
                  },
                  "room": {
                    "type": "string",
                    "description": "Room name for accessory disambiguation when multiple accessories share a name (optional)"
                  },
                  "service_name": {
                    "type": "string",
                    "description": "Name or unique UUID of the specific service to write to. This is how you pick one channel of a multi-gang switch. Both values are listed in the ambiguity error and in the get action output."
                  },
                  "service_id": {
                    "type": "string",
                    "description": "Unique UUID of the specific service to write to. Listed as `service_id` in the ambiguity error and as `id` per service in the get action output. Use this when two services share a name."
                  },
                  "service_index": {
                    "type": "number",
                    "description": "Channel number (ServiceLabelIndex) of the specific service to write to, e.g. 1 for the first gang. Listed as `index` in the get action output when the accessory reports one."
                  }
                },
                "required": [
                  "accessory",
                  "value"
                ],
                "anyOf": [
                  {
                    "required": [
                      "property"
                    ]
                  },
                  {
                    "required": [
                      "characteristic"
                    ]
                  }
                ]
              },
              "description": "Extra characteristic predicates ANDed into the trigger predicate. The trigger fires only when the trigger event happens AND every condition holds. Example: porch motion (or sunset, on create_time) that only triggers when the front door is closed AND nobody is home. Each condition compares one characteristic against a value (equality by default; ordered comparisons via `operator`) in the home. On edit, conditions replaces every characteristic condition of the automation and [] removes them; time and unrecognized conditions are kept. (create / create_time / create_presence / edit actions) Optional service_name / service_id / service_index pick one service when the property exists on several (e.g. the gangs of a dual relay); scenes get and automations get emit them on exactly those rows. Without one, an ambiguous row uses the first service and the response carries a `warnings` entry naming the candidates."
            },
            "time_after": {
              "type": "array",
              "items": {
                "type": "string"
              },
              "description": "Time predicates normally ANDed into the trigger. A single clock after/before pair whose after time is later than before represents a cross-midnight OR window. Same vocabulary as the `time` field: \"HH:MM\" for a wall-clock time (zero-padded, e.g. \"07:00\") or \"<sunrise|sunset>[±N]\" where N is minutes (e.g., \"sunset-30\", \"sunrise+15\", \"sunset\"). Offsets larger than 1440 minutes are rejected. Combine with time_before for a window (e.g., time_after=[\"07:00\"] + time_before=[\"20:30\"] for \"only during the day\",). On create_time these are gating predicates on top of the `time` trigger event, not the trigger itself. When set without explicit weekdays, HomeClaw auto-fills all 7 days; see the weekdays field. On edit, passing time_after and/or time_before replaces the whole time window (both relations); pass [] for both to remove it. (create / create_time / create_presence / edit actions)"
            },
            "time_before": {
              "type": "array",
              "items": {
                "type": "string"
              },
              "description": "Time predicates normally ANDed into the trigger, except a single cross-midnight clock pair (see time_after). Same format and offset rules as time_after. (create / create_time / create_presence / edit actions)"
            },
            "duration_seconds": {
              "type": "integer",
              "minimum": 1,
              "maximum": 86400,
              "description": "Auto-revert the trigger's actions after this many seconds (1-86400, i.e. up to 24 hours). Implemented as an HMDurationEvent attached to the trigger's endEvents — HomeKit handles the revert natively, no follow-up automation required. Common use cases: motion-triggered lights that should turn off again after a delay (e.g. `duration_seconds: 300` for a 5-minute hold), or sunset porch lights that should turn off after an hour. On edit it replaces the automation's end events. (create / create_time / create_presence / edit actions)"
            },
            "clear_duration": {
              "type": "boolean",
              "description": "Remove the auto-revert (all end events) from an existing automation. Mutually exclusive with duration_seconds. (edit action)"
            },
            "condition": {
              "type": "object",
              "properties": {
                "accessory": {
                  "type": "string",
                  "description": "Condition accessory UUID (preferred) or name"
                },
                "property": {
                  "type": "string",
                  "description": "Characteristic name (e.g., contact_state, occupancy_detected, power, current_light_level)"
                },
                "characteristic": {
                  "type": "string",
                  "description": "Alias for \"property\" — provide one or the other"
                },
                "value": {
                  "type": "string",
                  "description": "Required value as string (e.g., \"true\", \"0\", \"50\"), compared using `operator`. A symbolic prefix (\"<30\") is also accepted and sets the operator for you."
                },
                "operator": {
                  "type": "string",
                  "enum": [
                    "==",
                    "!=",
                    "<",
                    "<=",
                    ">",
                    ">=",
                    "eq",
                    "ne",
                    "lt",
                    "lte",
                    "le",
                    "gt",
                    "gte",
                    "ge"
                  ],
                  "description": "Comparison applied to the value. Defaults to \"==\". Ordered comparisons (<, <=, >, >=) need a numeric characteristic and a numeric value; on/off, string and other non-numeric characteristics only support == and !=. This is how a numeric gate is expressed — e.g. current_light_level \"<\" 30 fires only when the room is darker than 30 lux. Mnemonics (eq, ne, lt, lte, le, gt, gte, ge) are accepted."
                },
                "room": {
                  "type": "string",
                  "description": "Room name for accessory disambiguation when multiple accessories share a name (optional)"
                },
                "service_name": {
                  "type": "string",
                  "description": "Name or unique UUID of the specific service to write to. This is how you pick one channel of a multi-gang switch. Both values are listed in the ambiguity error and in the get action output."
                },
                "service_id": {
                  "type": "string",
                  "description": "Unique UUID of the specific service to write to. Listed as `service_id` in the ambiguity error and as `id` per service in the get action output. Use this when two services share a name."
                },
                "service_index": {
                  "type": "number",
                  "description": "Channel number (ServiceLabelIndex) of the specific service to write to, e.g. 1 for the first gang. Listed as `index` in the get action output when the accessory reports one."
                }
              },
              "required": [
                "accessory",
                "value"
              ],
              "anyOf": [
                {
                  "required": [
                    "property"
                  ]
                },
                {
                  "required": [
                    "characteristic"
                  ]
                }
              ],
              "description": "Single characteristic condition (object — note the singular field name, distinct from the plural `conditions` array used by create / create_time) to append (ANDed) to an existing automation's trigger predicate. To add multiple conditions, call add_condition repeatedly — each call preserves the trigger UUID, so physical button bindings, Siri references, and other UUID-keyed integrations survive every modification. The read-side decoder (list/get) surfaces the new condition automatically. To replace the existing condition set in place, use action=edit with conditions. (add_condition action)"
            },
            "dry_run": {
              "type": "boolean",
              "description": "Preview changes without applying (create/create_time/create_presence/delete/add_condition/edit actions)"
            },
            "old_accessory": {
              "type": "string",
              "description": "Accessory being replaced, by UUID (preferred) or name (migrate_actions action, required). A UUID is accepted even when the accessory is already gone from the home."
            },
            "new_accessories": {
              "type": "array",
              "items": {
                "type": "string"
              },
              "minItems": 1,
              "description": "Replacement accessory UUIDs (preferred) or names (migrate_actions action, required). Each old action is mapped onto every replacement that has the same characteristic type."
            },
            "apply": {
              "type": "boolean",
              "description": "Explicit apply for append_event / retarget_event / edit_threshold (also requires the fresh proposal-bound fingerprint) or migrate_actions. Default false (preview only). migrate_actions never writes hidden automation-owned action sets."
            }
          },
          "required": [
            "action"
          ]
        }
      },
      {
        "name": "homekit_webhook",
        "description": "Manage webhook configuration for pushing HomeKit events to OpenClaw or other services. Actions: setup (configure URL, token, and enable in one step), test (send a test event and show the HTTP response), reset (reset the circuit breaker), status (show webhook health and delivery stats).",
        "inputSchema": {
          "type": "object",
          "properties": {
            "action": {
              "type": "string",
              "enum": [
                "setup",
                "test",
                "reset",
                "status"
              ],
              "description": "Action to perform. Default: status"
            },
            "url": {
              "type": "string",
              "description": "Base gateway URL, e.g. http://127.0.0.1:18789 (setup action). HomeClaw appends /hooks/wake automatically — do NOT include the path."
            },
            "token": {
              "type": "string",
              "description": "Bearer token for webhook authentication (setup action)"
            },
            "enabled": {
              "type": "boolean",
              "description": "Enable or disable the webhook (setup action). Default: true"
            }
          }
        }
      },
      {
        "name": "homekit_events",
        "description": "Get recent HomeKit events — characteristic changes, accessory reachability changes, scene triggers, and accessory control actions. Use to understand what happened recently in the home, including when an accessory became unreachable.",
        "inputSchema": {
          "type": "object",
          "properties": {
            "limit": {
              "type": "number",
              "description": "Maximum number of events to return (default: 100)"
            },
            "since": {
              "type": "string",
              "description": "ISO 8601 timestamp — only return events after this time"
            },
            "type": {
              "type": "string",
              "enum": [
                "characteristic_change",
                "homes_updated",
                "scene_triggered",
                "accessory_controlled",
                "reachability_change"
              ],
              "description": "Filter by event type"
            }
          }
        }
      }
    ]
    """#.utf8)

    static var allToolNames: [String] {
        ((try? JSONSerialization.jsonObject(with: allToolsJSON) as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
    }

    @MainActor static func call(
        name: String, arguments: Data, control: any MCPAccessoryControl = HomeKitManager.shared,
        isHTTP: Bool = false
    ) async -> Data {
        guard allToolNames.contains(name) else { return error("Unknown tool: \(name)") }
        guard let args = (try? JSONSerialization.jsonObject(with: arguments)) as? [String: Any] else {
            return error("Invalid arguments")
        }
        guard validateArguments(args, tool: name) else { return error("Invalid arguments") }

        do {
            let result: Any = try await { () async throws -> Any in
                let hk = HomeKitManager.shared
                switch name {
                case "homekit_status":
                    // Keep local configuration and webhook URLs off HTTP.
                    if !isHTTP { return SocketServer.status() }
                    return ["ready": hk.isReady, "homes": hk.homeCount, "accessories": hk.totalAccessoryCount]
                case "homekit_accessories":
                    switch string(args, "action") ?? "list" {
                    case "list": return try await hk.listAccessories(homeID: string(args, "home_id"), room: string(args, "room"))
                    case "get":
                        guard let id = string(args, "accessory_id") else { throw HomeKitManager.ControlError.invalidArgument("accessory_id is required") }
                        let noRefresh = bool(args, "no_refresh")
                        guard let value = try await hk.getAccessory(id: id, homeID: string(args, "home_id"), refresh: !noRefresh) else { throw HomeKitManager.ControlError.accessoryNotFound(id) }
                        return try freshAccessory(value, noRefresh: noRefresh)
                    case "get_lock_state":
                        guard let id = string(args, "accessory_id"), let home = string(args, "home_id"), let service = string(args, "service_id") else {
                            throw HomeKitManager.ControlError.invalidArgument("accessory_id, home_id and service_id are required")
                        }
                        guard let value = try await hk.getLockState(id: id, homeID: home, serviceID: service) else { throw HomeKitManager.ControlError.accessoryNotFound(id) }
                        return value
                    case "search":
                        guard let query = string(args, "query") else { throw HomeKitManager.ControlError.invalidArgument("query is required") }
                        return await hk.searchAccessories(query: query, category: string(args, "category"), homeID: string(args, "home_id"))
                    case "control":
                        guard let id = string(args, "accessory_id"), let characteristic = string(args, "characteristic"), let value = string(args, "value") else { throw HomeKitManager.ControlError.invalidArgument("accessory_id, characteristic, and value are required") }
                        return try await control.controlAccessory(id: id, characteristic: characteristic, value: value, homeID: string(args, "home_id"), serviceType: string(args, "service_type"), serviceName: string(args, "service_name"), serviceID: string(args, "service_id"), serviceIndex: int(args, "service_index"), dryRun: bool(args, "dry_run"), verify: args["verify"] as? Bool ?? true)
                    default: throw HomeKitManager.ControlError.invalidArgument("unknown accessories action")
                    }
                case "homekit_rooms": return await hk.listRooms(homeID: string(args, "home_id"))
                case "homekit_scenes":
                    switch string(args, "action") ?? "list" {
                    case "list": return await hk.listScenes(homeID: string(args, "home_id"))
                    case "get": guard let id = string(args, "scene_id") else { throw HomeKitManager.ControlError.invalidArgument("scene_id is required") }; return try await hk.getScene(id: id, homeID: string(args, "home_id"))
                    case "trigger": guard let id = string(args, "scene_id") else { throw HomeKitManager.ControlError.invalidArgument("scene_id is required") }; return try await hk.triggerScene(id: id, homeID: string(args, "home_id"))
                    case "update":
                        guard let id = string(args, "scene_id") else {
                            throw HomeKitManager.ControlError.invalidArgument("scene_id is required")
                        }
                        guard let actions = try SocketServer.parseSceneActionRowsArg(args["actions"]) else {
                            throw HomeKitManager.ControlError.invalidArgument("actions array is required")
                        }
                        return try await hk.updateScene(
                            nameOrID: id, homeName: string(args, "home_id"), actions: actions,
                            dryRun: bool(args, "dry_run"), replace: false
                        )
                    default: throw HomeKitManager.ControlError.invalidArgument("unknown scenes action")
                    }
                case "homekit_device_map": return await hk.deviceMap(homeID: string(args, "home_id"))
                case "homekit_manage": return try await manage(args, hk: hk)
                case "homekit_config":
                    switch string(args, "action") ?? "get" {
                    case "get": return await SocketServer.configSummary()
                    case "set":
                        if let home = string(args, "default_home_id") {
                            HomeClawConfig.shared.defaultHomeID = await HomeKitManager.resolvedDefaultHomeID(home)
                        }
                        if let mode = string(args, "accessory_filter_mode") { HomeClawConfig.shared.filterMode = mode }
                        if let ids = args["allowed_accessory_ids"] as? [String] { HomeClawConfig.shared.setAllowedAccessories(ids) }
                        return HomeClawConfig.shared.toDict()
                    default: throw HomeKitManager.ControlError.invalidArgument("unknown config action")
                    }
                case "homekit_events":
                    let since = (string(args, "since")).flatMap { ISO8601DateFormatter().date(from: $0) }
                    let type = string(args, "type").flatMap(HomeEventLogger.EventType.init(rawValue:))
                    return ["events": HomeEventLogger.shared.readEvents(since: since, limit: eventLimit(args), type: type)]
                case "homekit_webhook": return try await webhook(args)
                case "homekit_automations": return try await automations(args, hk: hk)
                default: throw HomeKitManager.ControlError.invalidArgument("unsupported tool")
                }
            }()
            // Count the underlying action here. The socket only sees "mcp_call".
            if !HomeKitManager.isDemoMode, let use = GitHubStarUse.nativeMCP(tool: name, action: string(args, "action"), result: result) {
                GitHubStarPrompt.shared.record(use)
            }
            return json(result)
        } catch let error as AccessoryWriteFailure {
            return json(["error": error.localizedDescription, "error_code": error.code])
        } catch {
            return Self.error(error.localizedDescription)
        }
    }

    /// Shape check for a tool call's arguments. Internal so the bound rules can be tested
    /// directly: `boundText` returning nil is the same answer for "absent" and "invalid", and
    /// only this function distinguishes them.
    static func validateArguments(_ args: [String: Any], tool: String) -> Bool {
        let integerKeys = ["press_type", "service_index", "limit", "duration_seconds"]
        for key in integerKeys where args[key] != nil {
            guard let number = args[key] as? NSNumber, String(cString: number.objCType) != "c", String(cString: number.objCType) != "C", number.doubleValue.rounded() == number.doubleValue else { return false }
        }
        if let press = args["press_type"] as? NSNumber, !(0...2).contains(press.intValue) { return false }
        if let index = args["service_index"] as? NSNumber, index.intValue < 1 { return false }
        if let limit = args["limit"] as? NSNumber, !(1...1000).contains(limit.intValue) { return false }
        if let duration = args["duration_seconds"] as? NSNumber, !(1...86400).contains(duration.intValue) { return false }
        for key in ["dry_run", "verify", "no_refresh", "enabled", "allow_mixed", "clear_duration"] where args[key] != nil { guard args[key] is Bool else { return false } }
        for key in ["home_id", "accessory_id", "room", "query", "category", "characteristic", "value", "service_type", "service_name", "service_id", "scene_id", "id", "name", "new_name", "display_as", "group", "time", "since", "type", "action"] where args[key] != nil { guard args[key] is String else { return false } }
        // Threshold bounds accept a numeric string or a JSON number, which is what the socket
        // and the stdio handler accept. Validation and forwarding read them through the same
        // helper, so a value that passes here cannot be dropped on the way to createAutomation.
        // A JSON null is how a client spells "this bound is absent", matching the socket. The
        // create action then reports no bound, while `edit_threshold` refuses an explicit null
        // for that field (there it could mean "clear this side", which is not supported);
        // `ThresholdRequest` enforces that distinction.
        for key in ["threshold_min", "threshold_max"] where args[key] != nil && !(args[key] is NSNull) {
            guard boundText(args, key) != nil else { return false }
        }
        for key in ["actions", "conditions", "assignments"] where args[key] != nil { guard args[key] is [[String: Any]] || args[key] is [[String: String]] else { return false } }
        for key in ["weekdays", "time_after", "time_before", "members"] where args[key] != nil { guard let values = args[key] as? [Any] else { return false }; if key == "weekdays" { guard values.allSatisfy({ ($0 as? NSNumber).map { String(cString: $0.objCType) != "c" && $0.doubleValue.rounded() == $0.doubleValue && (1...7).contains($0.intValue) } == true }) else { return false } } else { guard values.allSatisfy({ $0 is String }) else { return false } } }
        _ = tool
        return true
    }
    struct FreshnessViolation: LocalizedError { let message: String; var errorDescription: String? { message } }

    /// Enforces the get_accessory freshness contract, as `lib/freshness.js` does
    /// for stdio: a failed live refresh must surface as a tool error, never as a
    /// successful result carrying possibly last-known values, unless the caller
    /// asked for last-known values with `no_refresh: true`.
    static func freshAccessory(_ detail: [String: Any], noRefresh: Bool) throws -> [String: Any] {
        if let message = AccessoryFreshnessContract.violation(in: detail, allowStale: noRefresh) {
            throw FreshnessViolation(message: message)
        }
        return detail
    }

    private static func string(_ args: [String: Any], _ key: String) -> String? { args[key] as? String }

    /// Text form of a threshold bound argument.
    ///
    /// The published schema, the socket and the stdio handler all accept a JSON number here.
    /// `string(_:_:)` returns nil for a number, which would drop a `{threshold_max: 20}` bound
    /// and fail later with "trigger_value is required", so read it through this helper instead.
    /// (This transport does not currently allow mutating `homekit_automations` actions — see
    /// `HTTPToolPolicy.readOnly` — so the helper keeps the handler correct for whenever that
    /// policy is widened, rather than fixing a path reachable today.) A JSON boolean also
    /// bridges as `NSNumber`, so the `objCType` check keeps `true` from becoming a bound of 1.
    static func boundText(_ args: [String: Any], _ key: String) -> String? {
        let text: String
        if let value = args[key] as? String {
            text = value
        } else if let number = args[key] as? NSNumber,
                  String(cString: number.objCType) != "c",
                  String(cString: number.objCType) != "C",
                  number.doubleValue.isFinite {
            text = number.stringValue
        } else {
            return nil
        }
        // Trim here as the socket and stdio handlers do, so a blank bound is refused as
        // malformed rather than reaching the manager and being reported as "not a number".
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func int(_ args: [String: Any], _ key: String) -> Int? {
        if let value = args[key] as? Int { return value }
        guard let number = args[key] as? NSNumber, String(cString: number.objCType) != "c", String(cString: number.objCType) != "C", number.doubleValue.isFinite, number.doubleValue.rounded() == number.doubleValue, number.doubleValue >= Double(Int.min), number.doubleValue <= Double(Int.max) else { return nil }
        return Int(exactly: number.int64Value)
    }
    private static func bool(_ args: [String: Any], _ key: String) -> Bool { args[key] as? Bool ?? false }
    private static func json(_ value: Any) -> Data { SafeJSON.data(withJSONObject: value) ?? Data("{}".utf8) }
    private static func error(_ message: String) -> Data { json(["error": message]) }

    @MainActor private static func manage(_ args: [String: Any], hk: HomeKitManager) async throws -> Any {
        guard let action = string(args, "action") else { throw HomeKitManager.ControlError.invalidArgument("action is required") }
        let home = string(args, "home_id"), id = string(args, "id"), dry = bool(args, "dry_run")
        switch action {
        case "rename": guard let id, let name = string(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("id and new_name are required") }; return try await hk.renameAccessory(id: id, newName: name, homeID: home, serviceType: string(args, "service_type"), serviceName: string(args, "service_name"), serviceID: string(args, "service_id"), serviceIndex: int(args, "service_index"), dryRun: dry)
        case "list_groups": return try await hk.listServiceGroups(homeID: home)
        case "create_group": guard let name = string(args, "name"), let members = args["members"] as? [String], !members.isEmpty else { throw HomeKitManager.ControlError.invalidArgument("name and a non-empty members array are required") }; return try await hk.createServiceGroup(name: name, members: members, allowMixed: bool(args, "allow_mixed"), homeID: home, dryRun: dry)
        case "add_to_group": guard let group = string(args, "group"), let members = args["members"] as? [String], !members.isEmpty else { throw HomeKitManager.ControlError.invalidArgument("group and a non-empty members array are required") }; return try await hk.addToServiceGroup(groupID: group, members: members, allowMixed: bool(args, "allow_mixed"), homeID: home, dryRun: dry)
        case "remove_from_group": guard let group = string(args, "group"), let members = args["members"] as? [String], !members.isEmpty else { throw HomeKitManager.ControlError.invalidArgument("group and a non-empty members array are required") }; return try await hk.removeFromServiceGroup(groupID: group, members: members, homeID: home, dryRun: dry)
        case "rename_group": guard let group = string(args, "group"), let name = string(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("group and new_name are required") }; return try await hk.renameServiceGroup(groupID: group, newName: name, homeID: home, dryRun: dry)
        case "delete_group": guard let group = string(args, "group") else { throw HomeKitManager.ControlError.invalidArgument("group is required") }; return try await hk.removeServiceGroup(groupID: group, homeID: home, dryRun: dry)
        case "set_display_as": guard let id, let displayAs = string(args, "display_as") else { throw HomeKitManager.ControlError.invalidArgument("id and display_as are required") }; return try await hk.setDisplayAs(id: id, displayAs: displayAs, homeID: home, serviceType: string(args, "service_type"), serviceName: string(args, "service_name"), serviceID: string(args, "service_id"), serviceIndex: int(args, "service_index"), dryRun: dry)
        case "remove_accessory": guard let id else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.removeAccessory(id: id, homeID: home, dryRun: dry)
        case "assign_rooms": guard let assignments = args["assignments"] as? [[String: String]] else { throw HomeKitManager.ControlError.invalidArgument("assignments is required") }; return try await hk.assignRooms(homeName: home, assignments: assignments, dryRun: dry)
        case "create_room": guard let name = string(args, "name") else { throw HomeKitManager.ControlError.invalidArgument("name is required") }; return try await hk.createRoom(name: name, homeID: home, dryRun: dry)
        case "rename_room": guard let id, let name = string(args, "new_name") else { throw HomeKitManager.ControlError.invalidArgument("id and new_name are required") }; return try await hk.renameRoom(roomID: id, newName: name, homeID: home, dryRun: dry)
        case "remove_room": guard let id else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.removeRoom(roomID: id, homeID: home, dryRun: dry)
        case "create_zone": guard let name = string(args, "name") else { throw HomeKitManager.ControlError.invalidArgument("name is required") }; return try await hk.createZone(name: name, homeID: home, dryRun: dry)
        case "remove_zone": guard let id else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.removeZone(zoneID: id, homeID: home, dryRun: dry)
        case "add_room_to_zone": guard let room = string(args, "room"), let zone = string(args, "zone") else { throw HomeKitManager.ControlError.invalidArgument("room and zone are required") }; return try await hk.addRoomToZone(roomID: room, zoneID: zone, homeID: home, dryRun: dry)
        case "remove_room_from_zone": guard let room = string(args, "room"), let zone = string(args, "zone") else { throw HomeKitManager.ControlError.invalidArgument("room and zone are required") }; return try await hk.removeRoomFromZone(roomID: room, zoneID: zone, homeID: home, dryRun: dry)
        default: throw HomeKitManager.ControlError.invalidArgument("unknown manage action")
        }
    }

    /// The `operator` of an `add_condition` condition: nil when absent or JSON null
    /// (as in the Node handler), otherwise a known operator or an error.
    static func addConditionComparison(_ condition: [String: Any]) throws -> ConditionComparison? {
        switch ConditionComparison.parseOperatorArg(condition["operator"]) {
        case .absent:
            return nil
        case .comparison(let comparison):
            return comparison
        case .notString, .empty:
            throw HomeKitManager.ControlError.invalidArgument("condition.operator must be a non-empty string when provided")
        case .unknown(let operatorString):
            throw HomeKitManager.ControlError.invalidArgument(
                "Unknown condition.operator '\(operatorString)'. Allowed: "
                    + ConditionComparison.allowedOperatorsDescription + "."
            )
        }
    }

    @MainActor private static func automations(_ args: [String: Any], hk: HomeKitManager) async throws -> Any {
        let action = string(args, "action") ?? "list"
        let home = string(args, "home_id"), dry = bool(args, "dry_run")
        switch action {
        case "list": return await hk.listAutomations(homeID: home)
        case "get": guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.getAutomation(id: id, homeID: home)
        case "delete": guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.deleteAutomation(id: id, homeID: home, dryRun: dry)
        case "enable", "disable": guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }; return try await hk.enableAutomation(id: id, enabled: action == "enable", homeID: home)
        case "add_condition":
            guard let id = string(args, "id"), let condition = args["condition"] as? [String: Any], let accessory = condition["accessory"] as? String, let value = condition["value"] as? String, let property = (condition["property"] as? String) ?? (condition["characteristic"] as? String) else { throw HomeKitManager.ControlError.invalidArgument("id and condition accessory/property/value are required") }
            var serviceSelector: [String: String] = [:]
            for key in HomeKitManager.RowServiceSelector.keys {
                if let selectorValue = try SocketServer.normalizeServiceSelector(condition[key], key: key, label: "condition.\(key)") { serviceSelector[key] = selectorValue }
            }
            // Same comparison vocabulary as the socket and the CLI. This key used to be
            // dropped here while `create`/`edit` honored it, which silently wrote an
            // equality rule for a threshold request — the failure this feature exists
            // to prevent.
            let comparison = try addConditionComparison(condition)
            return try await hk.addAutomationCondition(id: id, accessoryID: accessory, conditionRoom: condition["room"] as? String, property: property, value: value, comparison: comparison, serviceSelector: serviceSelector, homeID: home, dryRun: dry)
        case "migrate_actions":
            // The stdio opt-in is case sensitive. Never promote "TRUE" or 1 to a write.
            var migration = args
            if let text = args["apply"] as? String { migration["apply"] = text == "true" }
            return try await SocketServer.shared.migrateActions(migration, automationID: string(args, "id"))
        case "edit_threshold":
            return try await hk.editAutomationThreshold(CharacteristicEventAppend.ThresholdRequest(args))
        case "append_event", "retarget_event":
            let request = try CharacteristicEventAppend.Request(args, retarget: action == "retarget_event")
            return try await hk.editCharacteristicAutomationEvent(
                id: request.id, accessoryID: request.accessoryID, characteristic: request.characteristic, value: request.value,
                serviceName: request.serviceName, serviceID: request.serviceID, serviceIndex: request.serviceIndex,
                homeID: request.homeID, apply: request.apply, fingerprint: request.fingerprint, replacing: request.replacedEventID)
        case "edit":
            guard let id = string(args, "id") else { throw HomeKitManager.ControlError.invalidArgument("id is required") }
            // Presence decides what changes: an empty weekdays/conditions array clears,
            // and either time_after or time_before replaces the whole time window.
            let conditions = args["conditions"] == nil ? nil : (try SocketServer.parseAccessoryRowsArg(args["conditions"], fieldName: "conditions") ?? [])
            let windowGiven = args["time_after"] != nil || args["time_before"] != nil
            return try await hk.editAutomation(id: id, newName: string(args, "new_name"), time: string(args, "time"), weekdays: args["weekdays"] == nil ? nil : ((args["weekdays"] as? [Int]) ?? []), conditions: conditions, timeConditions: windowGiven ? try parseTimeConditions(args) : nil, durationSeconds: int(args, "duration_seconds"), clearDuration: bool(args, "clear_duration"), homeID: home, dryRun: dry)
        case "create", "create_time", "create_presence":
            guard let name = string(args, "name") else { throw HomeKitManager.ControlError.invalidArgument("name is required") }
            // Same strict row parser as the socket, so service selectors (#87) and a
            // JSON-integer service_index survive instead of failing a [String: String] cast.
            let actions = try SocketServer.parseAccessoryRowsArg(args["actions"], fieldName: "actions")
            let conditions = try SocketServer.parseAccessoryRowsArg(args["conditions"], fieldName: "conditions") ?? []
            let weekdays = (args["weekdays"] as? [Int]) ?? [], timeConditions = try parseTimeConditions(args)
            if action == "create_presence" {
                guard let event = string(args, "presence_event") else { throw HomeKitManager.ControlError.invalidArgument("presence_event is required") }
                if let users = args["presence_users"], !(users is String) {
                    throw SocketError.commandFailed("'presence_users' must be a string: 'home' or 'current'")
                }
                let presence: PresenceSpec
                do { presence = try PresenceSpec.parse(event: event, users: string(args, "presence_users")) } catch let err as PresenceSpec.ParseError { throw HomeKitManager.ControlError.invalidArgument(err.message) }
                // Same strict parser as the socket command, so a malformed predicate
                // (e.g. time_after as a bare string) is refused instead of dropped.
                let parsed: SocketServer.StandaloneCreateArgs
                do { parsed = try SocketServer.parseStandaloneCreateArgs(args) } catch let err as SocketServer.StandaloneCreateArgError { throw HomeKitManager.ControlError.invalidArgument(err.message) }
                return try await hk.createPresenceAutomation(name: name, presence: presence, weekdays: parsed.weekdays, conditions: parsed.conditions, timeConditions: parsed.timeConditions, durationSeconds: parsed.durationSeconds, sceneID: parsed.sceneID, actions: parsed.actions, homeID: home, dryRun: dry)
            }
            if action == "create_time" {
                guard let time = string(args, "time") else { throw HomeKitManager.ControlError.invalidArgument("time is required") }
                return try await hk.createTimeAutomation(name: name, time: time, weekdays: weekdays, conditions: conditions, timeConditions: timeConditions, durationSeconds: int(args, "duration_seconds"), sceneID: string(args, "scene_id"), actions: actions, homeID: home, dryRun: dry)
            }
            guard let accessory = string(args, "accessory_id") else { throw HomeKitManager.ControlError.invalidArgument("accessory_id is required") }
            // Threshold bounds turn the trigger into an ordered range event; the manager
            // rejects a bound plus a trigger_value, and a bound without a characteristic.
            return try await hk.createAutomation(name: name, accessoryID: accessory, pressType: int(args, "press_type") ?? 0, characteristic: string(args, "characteristic"), triggerValue: string(args, "trigger_value"), thresholdMin: boundText(args, "threshold_min"), thresholdMax: boundText(args, "threshold_max"), sceneID: string(args, "scene_id"), actions: actions, serviceIndex: int(args, "service_index"), weekdays: weekdays, conditions: conditions, timeConditions: timeConditions, durationSeconds: int(args, "duration_seconds"), homeID: home, dryRun: dry)
        default: throw HomeKitManager.ControlError.invalidArgument("unknown automations action")
        }
    }

    private static func parseTimeConditions(_ args: [String: Any]) throws -> [TimeCondition] {
        var result: [TimeCondition] = []
        for (key, relation) in [("time_after", TimeCondition.Relation.after), ("time_before", TimeCondition.Relation.before)] {
            for raw in (args[key] as? [String]) ?? [] {
                guard let condition = TimeCondition.parse(raw, relation: relation) else { throw HomeKitManager.ControlError.invalidArgument("invalid time condition: \(raw)") }
                result.append(condition)
            }
        }
        return result
    }

    @MainActor private static func webhook(_ args: [String: Any]) async throws -> Any {
        switch string(args, "action") ?? "status" {
        case "status": return SocketServer.webhookStatus()
        case "reset": return SocketServer.resetWebhook()
        case "setup":
            let config = HomeClawConfig.shared
            config.webhookConfig = try webhookSetup(args, existing: config.webhookConfig)
            if config.webhookConfig?.enabled == true && WebhookCircuitBreaker.shared.state == .hardOpen {
                WebhookCircuitBreaker.shared.fullReset()
            }
            return await setupResult(config.toDict()) { try await SocketServer.testWebhook() }
        case "test": return try await SocketServer.testWebhook()
        default: throw HomeKitManager.ControlError.invalidArgument("unknown webhook action")
        }
    }

    static func eventLimit(_ args: [String: Any]) -> Int {
        int(args, "limit") ?? (args["limit"] as? String).flatMap(Int.init) ?? 100
    }

    @MainActor
    static func setupResult(
        _ setup: [String: Any], probe: @MainActor () async throws -> [String: Any]
    ) async -> [String: Any] {
        let test = (try? await probe()) ?? ["error": "Test failed — HomeClaw may not be running"]
        return ["setup": setup, "test": test]
    }

    static func webhookSetup(
        _ args: [String: Any], existing: HomeClawConfig.WebhookConfig?
    ) throws -> HomeClawConfig.WebhookConfig {
        // Only an omitted field may inherit the saved destination or credential.
        for key in ["url", "token"] where args[key] != nil && !(args[key] is String) {
            throw HomeKitManager.ControlError.invalidArgument("\(key) must be a string")
        }
        guard var url = string(args, "url") ?? existing?.url, !url.isEmpty,
              let token = string(args, "token") ?? existing?.token else {
            throw HomeKitManager.ControlError.invalidArgument("url and token are required")
        }
        if args["url"] != nil {
            for suffix in ["/hooks/wake", "/hooks/agent", "/hooks"] where url.hasSuffix(suffix) {
                url.removeLast(suffix.count)
                break
            }
        }
        guard !url.isEmpty, url == existing?.url || args["token"] is String else {
            throw HomeKitManager.ControlError.invalidArgument("Provide a token when changing the webhook URL")
        }
        return .init(enabled: args["enabled"] as? Bool ?? true, url: url, token: token,
                     events: existing?.events, webhookEndpoint: existing?.webhookEndpoint)
    }
}
