import { sendCommand } from '../socket-client.js';
import { validateFreshAccessoryPayload } from '../freshness.js';

/**
 * Maps MCP tool calls to HomeClaw socket commands.
 */

export async function handleStatus() {
  return sendCommand('status');
}

export async function handleAccessories(args, send = sendCommand) {
  const action = args.action || 'list';

  switch (action) {
    case 'list': {
      const socketArgs = {};
      if (args.home_id) socketArgs.home_id = args.home_id;
      if (args.room) socketArgs.room = args.room;
      return send('list_accessories', socketArgs);
    }

    case 'get': {
      if (!args.accessory_id) throw new Error('accessory_id is required for get action');
      const socketArgs = { id: args.accessory_id };
      if (args.home_id) socketArgs.home_id = args.home_id;
      // Skip live characteristic reads when only static metadata is needed.
      if (args.no_refresh) socketArgs.refresh = false;
      const result = await send('get_accessory', socketArgs);
      validateFreshAccessoryPayload(result, { allowStale: args.no_refresh === true });
      return result;
    }

    case 'get_lock_state': {
      for (const key of ['accessory_id', 'home_id', 'service_id']) {
        if (!args[key]) throw new Error(`${key} is required for get_lock_state action`);
      }
      return send('get_lock_state', { id: args.accessory_id, home_id: args.home_id, service_id: args.service_id });
    }

    case 'search': {
      if (!args.query) throw new Error('query is required for search action');
      const socketArgs = { query: args.query };
      if (args.home_id) socketArgs.home_id = args.home_id;
      if (args.category) socketArgs.category = args.category;
      return send('search', socketArgs);
    }

    case 'control': {
      if (!args.accessory_id) throw new Error('accessory_id is required for control action');
      if (!args.characteristic) throw new Error('characteristic is required for control action');
      if (!args.value) throw new Error('value is required for control action');
      if (args.dry_run !== undefined && typeof args.dry_run !== 'boolean') {
        throw new Error('dry_run must be a boolean');
      }
      const socketArgs = {
        id: args.accessory_id,
        characteristic: args.characteristic,
        value: args.value,
      };
      if (args.home_id) socketArgs.home_id = args.home_id;
      if (args.service_type) socketArgs.service_type = args.service_type;
      if (args.service_name) socketArgs.service_name = args.service_name;
      if (args.service_id) socketArgs.service_id = args.service_id;
      if (args.verify === false) socketArgs.verify = 'false';
      if (args.service_index != null) socketArgs.service_index = String(args.service_index);
      if (args.dry_run !== undefined) socketArgs.dry_run = args.dry_run;
      // Older apps ignored dry_run on control. An unknown preview command
      // fails safely on those versions.
      return send(args.dry_run === true ? 'preview_control' : 'control', socketArgs);
    }

    default:
      throw new Error(`Unknown accessories action: ${action}`);
  }
}

export async function handleRooms(args) {
  const socketArgs = {};
  if (args.home_id) socketArgs.home_id = args.home_id;
  return sendCommand('list_rooms', socketArgs);
}

export async function handleScenes(args, send = sendCommand) {
  const action = args.action || 'list';

  switch (action) {
    case 'list': {
      const socketArgs = {};
      if (args.home_id) socketArgs.home_id = args.home_id;
      return send('list_scenes', socketArgs);
    }

    case 'get': {
      if (!args.scene_id) throw new Error('scene_id is required for get action');
      const socketArgs = { id: args.scene_id };
      if (args.home_id) socketArgs.home_id = args.home_id;
      return send('get_scene', socketArgs);
    }

    case 'trigger': {
      if (!args.scene_id) throw new Error('scene_id is required for trigger action');
      const socketArgs = { id: args.scene_id };
      if (args.home_id) socketArgs.home_id = args.home_id;
      return send('trigger_scene', socketArgs);
    }

    case 'update': {
      if (typeof args.scene_id !== 'string' || !args.scene_id.trim()) {
        throw new Error('scene_id is required for update action');
      }
      if (!Array.isArray(args.actions)) throw new Error('actions array is required for update action');
      if (args.home_id !== undefined && (typeof args.home_id !== 'string' || !args.home_id.trim())) {
        throw new Error('home_id must be a non-empty string');
      }
      if (args.dry_run !== undefined && typeof args.dry_run !== 'boolean') {
        throw new Error('dry_run must be a boolean');
      }
      const socketArgs = { id: args.scene_id, actions: args.actions };
      if (args.home_id !== undefined) socketArgs.home = args.home_id;
      if (args.dry_run !== undefined) socketArgs.dry_run = args.dry_run;
      // Older app releases replace the full scene on update_scene. Use a command
      // they do not recognize so a newer MCP bundle cannot accidentally erase actions.
      return send('patch_scene', socketArgs);
    }

    default:
      throw new Error(`Unknown scenes action: ${action}`);
  }
}

export async function handleDeviceMap(args) {
  const socketArgs = {};
  if (args.home_id) socketArgs.home_id = args.home_id;
  return sendCommand('device_map', socketArgs);
}

// A threshold bound is a numeric string or a JSON number, in the characteristic's native
// units. Both the create and edit_threshold actions accept either, matching the published
// schema, and both refuse a boolean or an empty string rather than passing a value the app
// would only reject later. Defined once so the two actions cannot drift.
function boundArg(key, value) {
  // Callers decide what an explicit null means before reaching here: `create` treats it as an
  // absent bound (an omitted side is unbounded there), while `edit_threshold` refuses it, since
  // there it could be read as "keep the existing bound". Anything else non-numeric is malformed.
  if (typeof value !== 'string' && typeof value !== 'number') {
    throw new Error(`${key} must be a number or numeric string`);
  }
  // JSON parses 9007199254740993 as 9007199254740992, so an integer beyond 2^53 has already
  // moved before it reaches us and would create the range at the wrong endpoint. Such a bound
  // has to arrive as a string, which travels exactly.
  if (typeof value === 'number' && Number.isInteger(value) && !Number.isSafeInteger(value)) {
    throw new Error(`${key} ${value} is too large for a JSON number (it is rounded past 2^53); send it as a numeric string`);
  }
  if (typeof value === 'string' && value.trim() === '') throw new Error(`${key} must not be empty`);
  return String(value).trim();
}


export async function handleAutomations(args, send = sendCommand) {
  const action = args.action || 'list';

  switch (action) {
    case 'list': {
      const socketArgs = {};
      if (args.home_id) socketArgs.home_id = args.home_id;
      return send('list_automations', socketArgs);
    }

    case 'get': {
      if (!args.id) throw new Error('id is required for get action');
      const socketArgs = { id: args.id };
      if (args.home_id) socketArgs.home_id = args.home_id;
      return send('get_automation', socketArgs);
    }

    case 'create_time': {
      if (!args.name) throw new Error('name is required for create_time action');
      if (!args.time || typeof args.time !== 'string' || args.time.trim() === '') {
        throw new Error("time is required for create_time action. Use 'HH:MM' (e.g. '06:30'), 'sunrise', 'sunset', or '<sun-event>±<minutes>' (e.g. 'sunset-30').");
      }
      if (!args.scene_id && (!args.actions || args.actions.length === 0)) {
        throw new Error('Either scene_id or actions array is required for create_time action');
      }
      const socketArgs = {
        name: args.name,
        time: args.time,
      };
      if (args.scene_id) socketArgs.scene_id = args.scene_id;
      if (args.actions) socketArgs.actions = args.actions;
      if (Array.isArray(args.weekdays) && args.weekdays.length > 0) {
        socketArgs.weekdays = args.weekdays;
      }
      if (Array.isArray(args.conditions) && args.conditions.length > 0) {
        socketArgs.conditions = args.conditions;
      }
      if (Array.isArray(args.time_after) && args.time_after.length > 0) {
        socketArgs.time_after = args.time_after;
      }
      if (Array.isArray(args.time_before) && args.time_before.length > 0) {
        socketArgs.time_before = args.time_before;
      }
      if (args.duration_seconds != null) {
        const d = args.duration_seconds;
        if (!Number.isInteger(d) || d < 1 || d > 86400) {
          throw new Error('duration_seconds must be an integer between 1 and 86400 (24 hours)');
        }
        socketArgs.duration_seconds = String(d);
      }
      if (args.home_id) socketArgs.home_id = args.home_id;
      // Accept actual booleans (MCP schema-compliant) and the common stringified
      // form `"true"`. We deliberately do NOT use loose truthy coercion (`if
      // (args.dry_run)`) because that flips the string `"false"` to truthy and
      // would silently real-apply when the caller wanted a dry-run preview. Any
      // value other than the boolean `true` or the exact string `"true"` is
      // ignored — a string `"false"`, missing key, or unrecognized type all fall
      // through to a real apply, which matches the schema-default of `false`.
      if (args.dry_run === true || args.dry_run === 'true') socketArgs.dry_run = 'true';
      return send('create_time_automation', socketArgs);
    }

    case 'create_presence': {
      if (!args.name) throw new Error('name is required for create_presence action');
      if (!args.presence_event || typeof args.presence_event !== 'string' || args.presence_event.trim() === '') {
        throw new Error('presence_event is required for create_presence action. Use arrives, leaves, first_arrives, or last_leaves.');
      }
      if (!args.scene_id && (!args.actions || args.actions.length === 0)) {
        throw new Error('Either scene_id or actions array is required for create_presence action');
      }
      // Event/users vocabulary (aliases, the current-user rules) is validated once,
      // in SocketServer's PresenceSpec, so a new spelling only has to land there.
      const socketArgs = {
        name: args.name,
        presence_event: args.presence_event,
      };
      if (args.presence_users != null) socketArgs.presence_users = args.presence_users;
      if (args.scene_id) socketArgs.scene_id = args.scene_id;
      if (args.actions) socketArgs.actions = args.actions;
      // Forward every supplied predicate, not just well-formed arrays: a malformed
      // value (e.g. time_after: "sunset") must reach SocketServer's strict parser
      // and be refused, rather than vanish and widen when the automation can fire.
      for (const key of ['weekdays', 'conditions', 'time_after', 'time_before']) {
        const value = args[key];
        if (value == null) continue;
        if (Array.isArray(value) && value.length === 0) continue;
        socketArgs[key] = value;
      }
      if (args.duration_seconds != null) {
        const d = args.duration_seconds;
        if (!Number.isInteger(d) || d < 1 || d > 86400) {
          throw new Error('duration_seconds must be an integer between 1 and 86400 (24 hours)');
        }
        socketArgs.duration_seconds = String(d);
      }
      if (args.home_id) socketArgs.home_id = args.home_id;
      // See create_time above for why we accept the stringified `"true"` too.
      if (args.dry_run === true || args.dry_run === 'true') socketArgs.dry_run = 'true';
      return send('create_presence_automation', socketArgs);
    }

    case 'create': {
      if (!args.name) throw new Error('name is required for create action');
      if (!args.accessory_id) throw new Error('accessory_id is required for create action');
      if (!args.scene_id && (!args.actions || args.actions.length === 0)) {
        throw new Error('Either scene_id or actions array is required for create action');
      }
      const socketArgs = {
        name: args.name,
        accessory_id: args.accessory_id,
      };
      if (args.characteristic) {
        const thresholdBounds = [args.threshold_min, args.threshold_max].filter(v => v != null);
        if (thresholdBounds.length > 0) {
          if (args.trigger_value != null) {
            throw new Error('trigger_value cannot be combined with threshold_min/threshold_max: a threshold trigger replaces the exact-value event');
          }
          socketArgs.characteristic = args.characteristic;
          // Bounds are numbers in the characteristic's native units; the socket accepts a
          // numeric string and the app validates them against the characteristic metadata.
          for (const key of ['threshold_min', 'threshold_max']) {
            // A null bound means "absent" for create, as the socket and native server treat it:
            // there is no existing bound a null could be asking to clear.
            if (args[key] == null) continue;
            socketArgs[key] = boundArg(key, args[key]);
          }
        } else {
          if (args.trigger_value == null) throw new Error('trigger_value is required when characteristic is set, unless threshold_min and/or threshold_max are given');
          socketArgs.characteristic = args.characteristic;
          socketArgs.trigger_value = args.trigger_value;
        }
      } else {
        if (args.threshold_min != null || args.threshold_max != null) {
          throw new Error('threshold_min/threshold_max require characteristic');
        }
        socketArgs.press_type = String(args.press_type ?? 0);
      }
      if (args.scene_id) socketArgs.scene_id = args.scene_id;
      if (args.actions) socketArgs.actions = args.actions;
      if (args.service_index != null) socketArgs.service_index = String(args.service_index);
      if (Array.isArray(args.weekdays) && args.weekdays.length > 0) {
        socketArgs.weekdays = args.weekdays;
      }
      if (Array.isArray(args.conditions) && args.conditions.length > 0) {
        // Pass through; HomeKitManager validates each entry's accessory + characteristic
        // and rejects malformed shapes via ControlError.invalidArgument.
        socketArgs.conditions = args.conditions;
      }
      if (Array.isArray(args.time_after) && args.time_after.length > 0) {
        socketArgs.time_after = args.time_after;
      }
      if (Array.isArray(args.time_before) && args.time_before.length > 0) {
        socketArgs.time_before = args.time_before;
      }
      if (args.duration_seconds != null) {
        const d = args.duration_seconds;
        if (!Number.isInteger(d) || d < 1 || d > 86400) {
          throw new Error('duration_seconds must be an integer between 1 and 86400 (24 hours)');
        }
        socketArgs.duration_seconds = String(d);
      }
      if (args.home_id) socketArgs.home_id = args.home_id;
      // See create_time above for why we accept the stringified `"true"` too.
      if (args.dry_run === true || args.dry_run === 'true') socketArgs.dry_run = 'true';
      return send('create_automation', socketArgs);
    }

    case 'delete': {
      if (!args.id) throw new Error('id is required for delete action');
      const socketArgs = { id: args.id };
      if (args.home_id) socketArgs.home_id = args.home_id;
      if (args.dry_run === true || args.dry_run === 'true') socketArgs.dry_run = 'true';
      return send('delete_automation', socketArgs);
    }

    case 'enable':
    case 'disable': {
      if (!args.id) throw new Error('id is required for enable/disable action');
      const socketArgs = {
        id: args.id,
        enabled: String(action === 'enable'),
      };
      if (args.home_id) socketArgs.home_id = args.home_id;
      return send('enable_automation', socketArgs);
    }

    case 'add_condition': {
      // Modify-in-place verb: appends a single characteristic condition to an existing
      // automation's trigger predicate. Uses the singular `condition` object (vs the
      // plural `conditions` array on `create`) so the wire shape advertises that this
      // is a single-step append, not a bulk replace.
      // Symmetric whitespace-trim rejection across all required string args
      // — matches the CLI `validate()` and the SocketServer-side guard so the same
      // input fails the same way at every layer. `id` was previously checked with
      // truthy `if (!args.id)` which let whitespace-only strings through; tightened
      // to the same `typeof + trim()` shape as accessory/property/value below.
      if (typeof args.id !== 'string' || args.id.trim() === '') {
        throw new Error('id is required for add_condition action (must be a non-empty string)');
      }
      if (!args.condition || typeof args.condition !== 'object') {
        throw new Error('condition object is required for add_condition action');
      }
      const { accessory, value, room } = args.condition;
      // 'characteristic' is a documented alias for 'property' (issue #76) —
      // normalize here so the socket layer sees the canonical key.
      const property = args.condition.property ?? args.condition.characteristic;
      if (typeof accessory !== 'string' || accessory.trim() === '') {
        throw new Error('condition.accessory is required (must be a non-empty string)');
      }
      if (typeof property !== 'string' || property.trim() === '') {
        throw new Error('condition.property is required (must be a non-empty string; "characteristic" is accepted as an alias)');
      }
      if (typeof value !== 'string' || value.trim() === '') {
        throw new Error('condition.value must be a non-empty string');
      }
      if (room != null && (typeof room !== 'string' || room.trim() === '')) {
        throw new Error('condition.room must be a non-empty string when provided');
      }
      const conditionOperator = args.condition.operator;
      if (conditionOperator != null && (typeof conditionOperator !== 'string' || conditionOperator.trim() === '')) {
        throw new Error('condition.operator must be a non-empty string when provided');
      }
      const socketArgs = {
        id: args.id,
        accessory,
        property,
        value,
      };
      // Comparison operator (`<`, `<=`, `>`, `>=`, `==`, `!=`, or the lt/lte/gt/gte
      // mnemonics). Validated for spelling in SocketServer, which owns the single
      // canonical list; forwarding verbatim keeps one source of truth.
      if (conditionOperator) socketArgs.operator = conditionOperator.trim();
      // `room` is forwarded to SocketServer / HomeKitManager.addAutomationCondition
      // as a name-scope disambiguator, matching the pattern used by create /
      // create-time conditions when multiple accessories share a name across rooms.
      if (room) socketArgs.room = room;
      // Optional service selectors (#87). Forward every key that is present,
      // explicit null included, so SocketServer's strict parser rejects a malformed
      // selector instead of the condition silently landing on the first service.
      for (const key of ['service_name', 'service_id', 'service_index']) {
        if (Object.prototype.hasOwnProperty.call(args.condition, key)) socketArgs[key] = args.condition[key];
      }
      if (args.home_id) socketArgs.home_id = args.home_id;
      // See create_time above for why we accept the stringified `"true"` too.
      if (args.dry_run === true || args.dry_run === 'true') socketArgs.dry_run = 'true';
      return send('add_automation_condition', socketArgs);
    }

    case 'edit_threshold': {
      const socketArgs = {};
      for (const key of ['id', 'event_id']) {
        if (typeof args[key] !== 'string' || args[key].trim() === '') throw new Error(`${key} must be a non-empty string`);
        socketArgs[key] = args[key].trim();
      }
      // Same rule and the same helper as create: a bound is a numeric string or a number, and
      // an explicitly null bound is refused rather than treated as "leave this side alone".
      for (const key of ['threshold_min', 'threshold_max']) {
        if (!Object.prototype.hasOwnProperty.call(args, key)) continue;
        socketArgs[key] = boundArg(key, args[key]);
      }
      for (const key of ['home_id', 'fingerprint']) {
        if (!Object.prototype.hasOwnProperty.call(args, key)) continue;
        if (typeof args[key] !== 'string' || args[key].trim() === '') throw new Error(`${key} must be a non-empty string`);
        socketArgs[key] = args[key].trim();
      }
      if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(socketArgs.event_id)) {
        throw new Error('event_id must be a current threshold event UUID from automations get');
      }
      if (!socketArgs.threshold_min && !socketArgs.threshold_max) throw new Error('Supply threshold_min and/or threshold_max');
      for (const key of ['apply', 'dry_run']) {
        if (!Object.prototype.hasOwnProperty.call(args, key)) continue;
        if (typeof args[key] !== 'boolean') throw new Error(`${key} must be a JSON boolean`);
        socketArgs[key] = args[key];
      }
      socketArgs.apply = socketArgs.apply === true;
      if (socketArgs.apply && socketArgs.dry_run) throw new Error('apply and dry_run cannot both be true');
      if (socketArgs.apply && !socketArgs.fingerprint) throw new Error('apply requires a fresh preview fingerprint');
      return send('edit_automation_threshold', socketArgs);
    }

    case 'append_event':
    case 'retarget_event': {
      const retarget = action === 'retarget_event';
      const socketArgs = {};
      if (retarget) {
        const id = typeof args.event_id === 'string' ? args.event_id.trim() : '';
        if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(id)) throw new Error('event_id must be a current event UUID from automations get');
        socketArgs.event_id = id;
      } else if (Object.prototype.hasOwnProperty.call(args, 'event_id')) {
        throw new Error('event_id is accepted only for retarget-event');
      }
      for (const key of ['id', 'accessory_id', 'characteristic', 'trigger_value']) {
        if (typeof args[key] !== 'string' || args[key].trim() === '') throw new Error(`${key} must be a non-empty string`);
        socketArgs[key] = args[key].trim();
      }
      for (const key of ['home_id', 'service_name', 'service_id', 'fingerprint']) {
        if (!Object.prototype.hasOwnProperty.call(args, key)) continue;
        if (typeof args[key] !== 'string' || args[key].trim() === '') throw new Error(`${key} must be a non-empty string`);
        socketArgs[key] = args[key].trim();
      }
      if (Object.prototype.hasOwnProperty.call(args, 'service_index')) socketArgs.service_index = args.service_index;
      if (Object.prototype.hasOwnProperty.call(args, 'apply') && typeof args.apply !== 'boolean') throw new Error('apply must be a JSON boolean');
      socketArgs.apply = args.apply === true;
      if (Object.prototype.hasOwnProperty.call(args, 'dry_run')) {
        if (typeof args.dry_run !== 'boolean') throw new Error('dry_run must be a JSON boolean');
        if (args.dry_run && socketArgs.apply) throw new Error('apply and dry_run cannot both be true');
        socketArgs.dry_run = args.dry_run;
      }
      if (socketArgs.apply && !socketArgs.fingerprint) throw new Error('apply requires a fresh preview fingerprint');
      return send(retarget ? 'retarget_automation_event' : 'append_automation_event', socketArgs);
    }

    case 'edit': {
      // Modify-in-place verb that preserves the trigger UUID. Presence decides what
      // changes, so absent and empty arrays are forwarded differently: `weekdays: []`
      // means every day, `conditions: []` removes the characteristic conditions, and
      // either time_after or time_before replaces the whole time window.
      if (typeof args.id !== 'string' || args.id.trim() === '') {
        throw new Error('id is required for edit action (must be a non-empty string)');
      }
      const socketArgs = { id: args.id };
      if (args.new_name != null) {
        if (typeof args.new_name !== 'string' || args.new_name.trim() === '') {
          throw new Error('new_name must be a non-empty string when provided');
        }
        socketArgs.new_name = args.new_name;
      }
      if (args.time != null) socketArgs.time = args.time;
      for (const key of ['weekdays', 'conditions', 'time_after', 'time_before']) {
        if (args[key] == null) continue;
        if (!Array.isArray(args[key])) throw new Error(`${key} must be an array`);
        socketArgs[key] = args[key];
      }
      const clearDuration = args.clear_duration === true || args.clear_duration === 'true';
      if (args.duration_seconds != null) {
        if (clearDuration) throw new Error('Pass either duration_seconds or clear_duration, not both');
        const d = args.duration_seconds;
        if (!Number.isInteger(d) || d < 1 || d > 86400) {
          throw new Error('duration_seconds must be an integer between 1 and 86400 (24 hours)');
        }
        socketArgs.duration_seconds = String(d);
      }
      if (clearDuration) socketArgs.clear_duration = 'true';
      const editKeys = ['new_name', 'time', 'weekdays', 'conditions', 'time_after', 'time_before', 'duration_seconds', 'clear_duration'];
      if (!editKeys.some((key) => Object.prototype.hasOwnProperty.call(socketArgs, key))) {
        throw new Error(`edit needs at least one of: ${editKeys.join(', ')}`);
      }
      if (args.home_id) socketArgs.home_id = args.home_id;
      // See create_time above for why we accept the stringified `"true"` too.
      if (args.dry_run === true || args.dry_run === 'true') socketArgs.dry_run = 'true';
      return send('edit_automation', socketArgs);
    }

    case 'migrate_actions': {
      // Plan-only unless apply === true. Hidden automation-owned action sets are
      // never written (Apple-only entitlement); they return manual_steps instead.
      if (typeof args.old_accessory !== 'string' || args.old_accessory.trim() === '') {
        throw new Error('old_accessory is required for migrate_actions (must be a non-empty string)');
      }
      if (!Array.isArray(args.new_accessories) || args.new_accessories.length === 0
        || args.new_accessories.some((a) => typeof a !== 'string' || a.trim() === '')) {
        throw new Error('new_accessories is required for migrate_actions (non-empty array of non-empty strings)');
      }
      if (args.dry_run !== undefined && typeof args.dry_run !== 'boolean') {
        throw new Error('dry_run must be a boolean');
      }
      const apply = args.apply === true || args.apply === 'true';
      if (apply && args.dry_run) throw new Error('apply and dry_run cannot both be true');
      const socketArgs = {
        old_accessory: args.old_accessory.trim(),
        new_accessories: args.new_accessories.map((a) => a.trim()),
      };
      if (args.id) socketArgs.automation_id = args.id;
      if (args.home_id) socketArgs.home_id = args.home_id;
      if (apply) socketArgs.apply = 'true';
      if (args.dry_run !== undefined) socketArgs.dry_run = args.dry_run;
      return send('migrate_automation_actions', socketArgs);
    }

    default:
      throw new Error(`Unknown automations action: ${action}`);
  }
}

export async function handleEvents(args) {
  const socketArgs = {};
  if (args.limit) socketArgs.limit = String(args.limit);
  if (args.since) socketArgs.since = args.since;
  if (args.type) socketArgs.type = args.type;
  return sendCommand('events', socketArgs);
}

export async function handleWebhook(args) {
  const action = args.action || 'status';

  switch (action) {
    case 'setup': {
      const socketArgs = {};
      if (args.url) {
        // Auto-strip common suffixes the user might accidentally include
        let url = args.url;
        for (const suffix of ['/hooks/wake', '/hooks/agent', '/hooks']) {
          if (url.endsWith(suffix)) {
            url = url.slice(0, -suffix.length);
            break;
          }
        }
        socketArgs.url = url;
      }
      if (args.token) socketArgs.token = args.token;
      socketArgs.enabled = String(args.enabled !== false); // default true
      const result = await sendCommand('set_webhook', socketArgs);

      // Auto-test the connection after setup
      try {
        const testResult = await sendCommand('webhook_test');
        return { setup: result, test: testResult };
      } catch {
        return { setup: result, test: { error: 'Test failed — HomeClaw may not be running' } };
      }
    }

    case 'test':
      return sendCommand('webhook_test');

    case 'reset':
      return sendCommand('webhook_reset');

    case 'status': {
      const status = await sendCommand('status');
      // Return just the webhook portion
      return status.webhook || { enabled: false };
    }

    default:
      throw new Error(`Unknown webhook action: ${action}`);
  }
}

function requireMembers(args, action) {
  if (!Array.isArray(args.members) || args.members.length === 0 || !args.members.every((m) => typeof m === 'string' && m.trim())) {
    throw new Error(`members must be a non-empty array of accessory names/UUIDs or service UUIDs for ${action}`);
  }
}

/** Copies the service selectors that pick one service of a multi-service accessory. */
function addServiceSelectors(socketArgs, args) {
  if (args.service_type) socketArgs.service_type = args.service_type;
  if (args.service_name) socketArgs.service_name = args.service_name;
  if (args.service_id) socketArgs.service_id = args.service_id;
  if (args.service_index != null) socketArgs.service_index = String(args.service_index);
}

export async function handleManage(args, send = sendCommand) {
  const action = args.action;
  if (!action) throw new Error('action is required');

  // A non-boolean dry_run ("yes", "1") would reach the socket as a string, which
  // reads as false there: a requested preview would become a real change. Reject it.
  for (const key of ['dry_run', 'allow_mixed']) {
    if (args[key] !== undefined && typeof args[key] !== 'boolean') {
      throw new Error(`${key} must be a boolean (true or false), got ${JSON.stringify(args[key])}`);
    }
  }
  const dryRun = args.dry_run ?? false;
  const homeID = args.home_id;

  switch (action) {
    case 'rename': {
      if (!args.id) throw new Error('id is required for rename');
      if (!args.new_name) throw new Error('new_name is required for rename');
      const socketArgs = { id: args.id, new_name: args.new_name, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      addServiceSelectors(socketArgs, args);
      return send('rename', socketArgs);
    }

    case 'list_groups': {
      const socketArgs = {};
      if (homeID) socketArgs.home_id = homeID;
      return send('list_groups', socketArgs);
    }

    case 'create_group': {
      if (!args.name) throw new Error('name is required for create_group');
      requireMembers(args, 'create_group');
      const socketArgs = { name: args.name, members: args.members, allow_mixed: args.allow_mixed ?? false, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('create_group', socketArgs);
    }

    case 'add_to_group':
    case 'remove_from_group': {
      if (!args.group) throw new Error(`group is required for ${action}`);
      requireMembers(args, action);
      const socketArgs = { group: args.group, members: args.members, dry_run: dryRun };
      if (action === 'add_to_group') socketArgs.allow_mixed = args.allow_mixed ?? false;
      if (homeID) socketArgs.home_id = homeID;
      return send(action, socketArgs);
    }

    case 'rename_group': {
      if (!args.group) throw new Error('group is required for rename_group');
      if (!args.new_name) throw new Error('new_name is required for rename_group');
      const socketArgs = { group: args.group, new_name: args.new_name, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('rename_group', socketArgs);
    }

    case 'delete_group': {
      if (!args.group) throw new Error('group is required for delete_group');
      const socketArgs = { group: args.group, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('delete_group', socketArgs);
    }

    case 'set_display_as': {
      if (!args.id) throw new Error('id is required for set_display_as');
      if (!args.display_as) throw new Error('display_as is required for set_display_as');
      const socketArgs = { id: args.id, display_as: args.display_as, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      addServiceSelectors(socketArgs, args);
      return send('set_display_as', socketArgs);
    }

    case 'assign_rooms': {
      if (!args.assignments || !Array.isArray(args.assignments) || args.assignments.length === 0) {
        throw new Error('assignments array is required for assign_rooms');
      }
      const socketArgs = { assignments: args.assignments, dry_run: dryRun };
      if (homeID) socketArgs.home = homeID;
      return send('assign_rooms', socketArgs);
    }

    case 'remove_accessory': {
      if (!args.id) throw new Error('id is required for remove_accessory');
      const socketArgs = { id: args.id, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('remove_accessory', socketArgs);
    }

    case 'create_room': {
      if (!args.name) throw new Error('name is required for create_room');
      const socketArgs = { name: args.name, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('create_room', socketArgs);
    }

    case 'rename_room': {
      if (!args.id) throw new Error('id is required for rename_room');
      if (!args.new_name) throw new Error('new_name is required for rename_room');
      const socketArgs = { id: args.id, new_name: args.new_name, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('rename_room', socketArgs);
    }

    case 'rename_scene': {
      if (!args.id) throw new Error('id is required for rename_scene');
      if (!args.new_name) throw new Error('new_name is required for rename_scene');
      const socketArgs = { id: args.id, new_name: args.new_name, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('rename_scene', socketArgs);
    }

    case 'remove_room': {
      if (!args.id) throw new Error('id is required for remove_room');
      const socketArgs = { id: args.id, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('remove_room', socketArgs);
    }

    case 'create_zone': {
      if (!args.name) throw new Error('name is required for create_zone');
      const socketArgs = { name: args.name, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('create_zone', socketArgs);
    }

    case 'remove_zone': {
      if (!args.id) throw new Error('id is required for remove_zone');
      const socketArgs = { id: args.id, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('remove_zone', socketArgs);
    }

    case 'add_room_to_zone': {
      if (!args.room) throw new Error('room is required for add_room_to_zone');
      if (!args.zone) throw new Error('zone is required for add_room_to_zone');
      const socketArgs = { room: args.room, zone: args.zone, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('add_room_to_zone', socketArgs);
    }

    case 'remove_room_from_zone': {
      if (!args.room) throw new Error('room is required for remove_room_from_zone');
      if (!args.zone) throw new Error('zone is required for remove_room_from_zone');
      const socketArgs = { room: args.room, zone: args.zone, dry_run: dryRun };
      if (homeID) socketArgs.home_id = homeID;
      return send('remove_room_from_zone', socketArgs);
    }

    default:
      throw new Error(`Unknown manage action: ${action}`);
  }
}

export async function handleConfig(args) {
  const action = args.action || 'get';

  switch (action) {
    case 'get':
      return sendCommand('get_config');

    case 'set': {
      const socketArgs = {};
      if (args.default_home_id === '' || args.default_home_id === 'none') {
        socketArgs.default_home_id = '';
      } else if (args.default_home_id) {
        socketArgs.default_home_id = args.default_home_id;
      }
      if (args.accessory_filter_mode) {
        socketArgs.accessory_filter_mode = args.accessory_filter_mode;
      }
      if (args.allowed_accessory_ids && args.allowed_accessory_ids.length > 0) {
        socketArgs.allowed_accessory_ids = args.allowed_accessory_ids;
      }
      return sendCommand('set_config', socketArgs);
    }

    default:
      throw new Error(`Unknown config action: ${action}`);
  }
}
