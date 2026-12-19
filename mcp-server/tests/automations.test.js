import assert from 'node:assert/strict';
import test from 'node:test';
import { handleAutomations } from '../../lib/handlers/homekit.js';

function fakeSend() {
  const calls = [];
  const send = async (command, args) => { calls.push([command, args]); return { ok: true }; };
  return { calls, send };
}

test('migrate_actions rejects conflicting flags before sending and keeps apply opt-in', async () => {
  const { calls, send } = fakeSend();
  const proposal = { action: 'migrate_actions', old_accessory: 'Source', new_accessories: ['Replacement'] };
  for (const apply of [true, 'true']) {
    await assert.rejects(handleAutomations({ ...proposal, apply, dry_run: true }, send), /cannot both be true/);
  }
  await assert.rejects(handleAutomations({ ...proposal, apply: true, dry_run: 'true' }, send), /must be a boolean/);
  assert.equal(calls.length, 0);

  await handleAutomations(proposal, send);
  await handleAutomations({ ...proposal, dry_run: true }, send);
  await handleAutomations({ ...proposal, apply: true, dry_run: false }, send);
  const selectors = { old_accessory: 'Source', new_accessories: ['Replacement'] };
  assert.deepEqual(calls, [
    ['migrate_automation_actions', selectors],
    ['migrate_automation_actions', { ...selectors, dry_run: true }],
    ['migrate_automation_actions', { ...selectors, apply: 'true', dry_run: false }],
  ]);
});

const base = { action: 'add_condition', id: 'Porch', condition: { accessory: 'Covelight', property: 'power', value: 'true' } };

// #87: every selector key that is present reaches the socket, explicit null
// included, so SocketServer's strict parser can reject it rather than the
// condition silently landing on the first service.
test('add_condition forwards present service selectors, null included', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    ...base,
    condition: { ...base.condition, service_name: 'Table Light', service_id: null, service_index: 2 },
  }, send);
  assert.equal(calls.length, 1);
  const [command, args] = calls[0];
  assert.equal(command, 'add_automation_condition');
  assert.equal(args.service_name, 'Table Light');
  assert.ok(Object.prototype.hasOwnProperty.call(args, 'service_id'));
  assert.equal(args.service_id, null);
  assert.equal(args.service_index, 2);
});

test('add_condition omits selector keys that are absent', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations(base, send);
  const [, args] = calls[0];
  for (const key of ['service_name', 'service_id', 'service_index']) {
    assert.ok(!Object.prototype.hasOwnProperty.call(args, key), key);
  }
});

// Ordered comparisons (#condition-operators): the operator rides the same wire as the
// value so SocketServer parses and validates it against one canonical list. Forwarded
// verbatim (trimmed) rather than pre-mapped here, so a new spelling only has to be added
// in one place.
test('add_condition forwards a comparison operator', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    ...base,
    condition: { accessory: 'Lux Sensor', property: 'current_light_level', value: '30', operator: ' lt ' },
  }, send);
  assert.equal(calls[0][0], 'add_automation_condition');
  assert.equal(calls[0][1].operator, 'lt');
  assert.equal(calls[0][1].value, '30');
});

test('add_condition omits operator when the condition does not set one', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations(base, send);
  assert.ok(!Object.prototype.hasOwnProperty.call(calls[0][1], 'operator'));
});

// null means "not provided" here, in SocketServer and in the app's native handler alike.
test('add_condition treats a null operator as absent', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({ ...base, condition: { ...base.condition, operator: null } }, send);
  assert.ok(!Object.prototype.hasOwnProperty.call(calls[0][1], 'operator'));
});

test('add_condition rejects a non-string or empty operator', async () => {
  for (const operator of ['', '   ', 5, {}]) {
    const { send } = fakeSend();
    await assert.rejects(
      () => handleAutomations({ ...base, condition: { ...base.condition, operator } }, send),
      /operator/,
    );
  }
});

test('create forwards action and condition rows untouched, selectors included', async () => {
  const { calls, send } = fakeSend();
  const actions = [
    { accessory: 'R', property: 'power', value: 'false', service_index: 1 },
    { accessory: 'R', property: 'power', value: 'false', service_index: null },
  ];
  const conditions = [{ accessory: 'R', property: 'power', value: 'true', service_name: 'Table Light' }];
  await handleAutomations({ action: 'create', name: 'T', accessory_id: 'S', actions, conditions }, send);
  const [command, args] = calls[0];
  assert.equal(command, 'create_automation');
  assert.deepEqual(args.actions, actions);
  assert.deepEqual(args.conditions, conditions);
});

test('edit forwards only the fields given, empty arrays included', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({ action: 'edit', id: 'Porch', weekdays: [], conditions: [], time_after: ['sunset-30'] }, send);
  const [command, args] = calls[0];
  assert.equal(command, 'edit_automation');
  assert.deepEqual(args.weekdays, []);
  assert.deepEqual(args.conditions, []);
  assert.deepEqual(args.time_after, ['sunset-30']);
  for (const key of ['new_name', 'time', 'time_before', 'duration_seconds', 'clear_duration', 'dry_run']) {
    assert.ok(!Object.prototype.hasOwnProperty.call(args, key), key);
  }
});

test('edit forwards rename, time, duration and dry_run', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({ action: 'edit', id: 'Porch', new_name: 'Porch at dusk', time: 'sunset', duration_seconds: 600, dry_run: true }, send);
  const [, args] = calls[0];
  assert.equal(args.new_name, 'Porch at dusk');
  assert.equal(args.time, 'sunset');
  assert.equal(args.duration_seconds, '600');
  assert.equal(args.dry_run, 'true');
});

test('edit rejects a call without changes, and duration together with clear_duration', async () => {
  const { send } = fakeSend();
  await assert.rejects(handleAutomations({ action: 'edit', id: 'Porch' }, send), /at least one of/);
  await assert.rejects(
    handleAutomations({ action: 'edit', id: 'Porch', duration_seconds: 60, clear_duration: true }, send),
    /either duration_seconds or clear_duration/,
  );
  await assert.rejects(handleAutomations({ action: 'edit', id: '  ', new_name: 'x' }, send), /id is required/);
});

// create/edit carry the operator on the conditions array itself, so a threshold gate is
// expressible through the batch form and not only through add_condition.
test('create forwards conditions rows with an operator intact', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    action: 'create',
    name: 'Guest Bath Motion Lights',
    accessory_id: 'A1B2C3D4-0000-0000-0000-000000000001',
    characteristic: 'occupancy_detected',
    trigger_value: 'true',
    actions: [{ accessory: 'Guest Bath Vanity', property: 'power', value: 'true' }],
    conditions: [{ accessory: 'Lux Sensor', property: 'current_light_level', value: '30', operator: 'lt' }],
  }, send);
  assert.equal(calls[0][0], 'create_automation');
  assert.deepEqual(calls[0][1].conditions, [
    { accessory: 'Lux Sensor', property: 'current_light_level', value: '30', operator: 'lt' },
  ]);
});

// Create-time thresholds: a numeric sensor automation is only useful as an ordered
// trigger, so the create action accepts bounds in place of an exact trigger_value.
test('create forwards threshold bounds and omits trigger_value', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    action: 'create',
    name: 'Dark Room',
    accessory_id: 'FP300',
    characteristic: 'current_light_level',
    threshold_max: 20,
    actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
  }, send);
  assert.equal(calls[0][0], 'create_automation');
  assert.equal(calls[0][1].characteristic, 'current_light_level');
  assert.equal(calls[0][1].threshold_max, '20');
  assert.ok(!Object.prototype.hasOwnProperty.call(calls[0][1], 'trigger_value'));
});

test('create forwards a two-sided range', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    action: 'create',
    name: 'Hallway Dim',
    accessory_id: 'FP300',
    characteristic: 'current_light_level',
    threshold_min: '20',
    threshold_max: '100',
    actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
  }, send);
  assert.equal(calls[0][1].threshold_min, '20');
  assert.equal(calls[0][1].threshold_max, '100');
});

test('create refuses a value and bounds together', async () => {
  const { send } = fakeSend();
  await assert.rejects(() => handleAutomations({
    action: 'create',
    name: 'Dark Room',
    accessory_id: 'FP300',
    characteristic: 'current_light_level',
    trigger_value: '20',
    threshold_max: '20',
    actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
  }, send), /cannot be combined/);
});

test('create refuses bounds without a characteristic', async () => {
  const { send } = fakeSend();
  await assert.rejects(() => handleAutomations({
    action: 'create',
    name: 'Kitchen Button',
    accessory_id: 'WXKG11LM',
    threshold_max: '20',
    actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
  }, send), /require characteristic/);
});

test('create still requires a value when no bound is given', async () => {
  const { send } = fakeSend();
  await assert.rejects(() => handleAutomations({
    action: 'create',
    name: 'Dark Room',
    accessory_id: 'FP300',
    characteristic: 'current_light_level',
    actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
  }, send), /trigger_value is required/);
});

test('create refuses a bound that is not a string or number', async () => {
  // A JSON boolean or object must not reach the socket as a bound: `true` would otherwise
  // become a bound of 1 once it crossed into the app as text.
  const { send } = fakeSend();
  for (const bad of [true, ['20'], { min: 20 }]) {
    await assert.rejects(() => handleAutomations({
      action: 'create',
      name: 'Dark Room',
      accessory_id: 'FP300',
      characteristic: 'current_light_level',
      threshold_max: bad,
      actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
    }, send), /threshold_max must be a number or numeric string/);
  }
});

test('create refuses an empty bound', async () => {
  const { send } = fakeSend();
  await assert.rejects(() => handleAutomations({
    action: 'create',
    name: 'Dark Room',
    accessory_id: 'FP300',
    characteristic: 'current_light_level',
    threshold_min: '   ',
    actions: [{ accessory: 'Lamp', property: 'power', value: 'true' }],
  }, send), /threshold_min must not be empty/);
});

test('edit forwards conditions rows with an operator intact', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    action: 'edit',
    id: 'Guest Bath Motion Lights',
    conditions: [{ accessory: 'Lux Sensor', property: 'current_light_level', value: '30', operator: '<=' }],
  }, send);
  assert.equal(calls[0][0], 'edit_automation');
  assert.equal(calls[0][1].conditions[0].operator, '<=');
});

const append = { action: 'append_event', id: 'Rule', accessory_id: 'PIR', characteristic: 'motion_detected', trigger_value: 'true' };
test('append_event previews by default and preserves explicit value', async () => {
  const {calls,send} = fakeSend();
  await handleAutomations(append, send);
  assert.deepEqual(calls, [['append_automation_event', {id:'Rule', accessory_id:'PIR', characteristic:'motion_detected', trigger_value:'true', apply:false}]]);
});
test('append_event applies only with boolean consent and fresh fingerprint', async () => {
  const {calls,send} = fakeSend();
  await handleAutomations({...append, apply:true, fingerprint:'fresh', service_name:'Presence', service_id:'id', service_index:2, home_id:'home'}, send);
  assert.equal(calls[0][1].apply,true);
  assert.equal(calls[0][1].fingerprint,'fresh');
  assert.equal(calls[0][1].service_index,2);
});
test('append_event rejects missing value, malformed consent and conflicting preview without sending', async () => {
  for (const patch of [{trigger_value:undefined},{trigger_value:''},{trigger_value:null},{apply:true},{apply:'true'},{apply:1},{apply:true,fingerprint:'ok',dry_run:true},{fingerprint:null}]) {
    const {calls,send} = fakeSend();
    await assert.rejects(handleAutomations({...append,...patch},send));
    assert.equal(calls.length,0);
  }
});
test('append_event forwards malformed service index for strict shared server rejection', async () => {
  const {calls,send} = fakeSend();
  await handleAutomations({...append,service_index:null},send);
  assert.equal(calls[0][1].service_index,null);
});

const eventUUID = '43AF1FB2-C5B9-454F-B673-686C165C7CAB';
test('retarget_event forwards exact event UUID and previews by default', async () => {
  const {calls,send} = fakeSend();
  await handleAutomations({...append,action:'retarget_event',event_id:eventUUID},send);
  assert.equal(calls[0][0],'retarget_automation_event');
  assert.equal(calls[0][1].event_id,eventUUID);
  assert.equal(calls[0][1].apply,false);
  assert.equal(calls[0][1].trigger_value,append.trigger_value);
  await handleAutomations({...append,action:'retarget_event',event_id:eventUUID,apply:true,fingerprint:'precise'},send);
  assert.equal(calls[1][1].fingerprint,'precise');
});
test('retarget_event rejects missing/ambiguous selectors and malformed apply before sending', async () => {
  const {calls,send} = fakeSend();
  for (const patch of [{event_id:undefined},{event_id:null},{event_id:'first'},{apply:1},{apply:true},{apply:true,fingerprint:'ok',dry_run:true}]) {
    await assert.rejects(handleAutomations({...append,action:'retarget_event',event_id:eventUUID,...patch},send));
  }
  await assert.rejects(handleAutomations({...append,event_id:eventUUID},send));
  assert.equal(calls.length,0);
});

// Presence triggers: create_presence forwards the event/users pair verbatim so
// SocketServer's PresenceSpec owns the vocabulary, plus the shared predicates.
test('create_presence forwards presence fields, conditions and dry_run', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    action: 'create_presence',
    name: 'Welcome Home',
    presence_event: 'anyone_arrives',
    presence_users: 'home',
    actions: [{ accessory: 'Vacation Water Mode', property: 'power', value: 'false' }],
    conditions: [{ accessory: 'Vacation Water Mode', property: 'power', value: 'true' }],
    dry_run: true,
  }, send);
  assert.equal(calls.length, 1);
  const [command, args] = calls[0];
  assert.equal(command, 'create_presence_automation');
  assert.equal(args.presence_event, 'anyone_arrives');
  assert.equal(args.presence_users, 'home');
  assert.equal(args.conditions.length, 1);
  assert.equal(args.dry_run, 'true');
});

test('create_presence omits presence_users when absent', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({ action: 'create_presence', name: 'Bye', presence_event: 'last_leaves', scene_id: 'Away' }, send);
  assert.ok(!Object.prototype.hasOwnProperty.call(calls[0][1], 'presence_users'));
  assert.equal(calls[0][1].scene_id, 'Away');
});

test('create_presence requires presence_event and an action source', async () => {
  const { send } = fakeSend();
  await assert.rejects(handleAutomations({ action: 'create_presence', name: 'X', scene_id: 'S' }, send), /presence_event is required/);
  await assert.rejects(handleAutomations({ action: 'create_presence', name: 'X', presence_event: 'arrives' }, send), /scene_id or actions/);
});

// Greptile #206: a malformed predicate must reach the strict socket parser, not vanish.
test('create_presence forwards malformed predicates so the socket can refuse them', async () => {
  const { calls, send } = fakeSend();
  await handleAutomations({
    action: 'create_presence', name: 'X', presence_event: 'arrives', scene_id: 'S',
    time_after: 'sunset', weekdays: 'mon', conditions: { accessory: 'A' }, time_before: [],
  }, send);
  const [, args] = calls[0];
  assert.equal(args.time_after, 'sunset');
  assert.equal(args.weekdays, 'mon');
  assert.deepEqual(args.conditions, { accessory: 'A' });
  assert.ok(!Object.prototype.hasOwnProperty.call(args, 'time_before'), 'empty arrays still mean "none"');
});

test('edit_threshold preserves one-sided bounds and needs explicit consent and fingerprint', async () => {
  const { calls, send } = fakeSend();
  const event = '2adcaccc-2341-4a38-acfe-3179489b0ba3';
  const proposal = { action: 'edit_threshold', id: 'Humidity', event_id: event, threshold_max: '45', home_id: 'Demo' };
  await handleAutomations(proposal, send);
  await handleAutomations({ ...proposal, apply: true, fingerprint: 'preview' }, send);
  assert.deepEqual(calls, [
    ['edit_automation_threshold', { id: 'Humidity', event_id: event, home_id: 'Demo', threshold_max: '45', apply: false }],
    ['edit_automation_threshold', { id: 'Humidity', event_id: event, home_id: 'Demo', threshold_max: '45', fingerprint: 'preview', apply: true }],
  ]);
  // `threshold_max: 45` used to be refused here while create accepted it; both take a number
  // or a numeric string now, matching the schema, so only genuinely malformed bounds fail.
  // An explicitly null bound is malformed, not "leave this side alone": it must not silently
  // produce a preview that keeps the existing bound.
  for (const invalid of [
    // A JSON integer past 2^53 is already rounded by the time we see it, so it must arrive as
    // a string or the range is created at the wrong endpoint.
    { threshold_max: 9007199254740993 },
    { threshold_max: null }, { threshold_max: undefined }, { threshold_max: true },
    { threshold_max: '   ' },
    { event_id: 'first' }, { apply: true },
    { apply: 'true' }, { apply: true, fingerprint: 'preview', dry_run: true },
  ]) await assert.rejects(handleAutomations({ ...proposal, ...invalid }, send));
  assert.equal(calls.length, 2);
});

test('edit_threshold forwards a numeric bound as its numeric string', async () => {
  const { calls, send } = fakeSend();
  const event = '2adcaccc-2341-4a38-acfe-3179489b0ba3';
  await handleAutomations({ action: 'edit_threshold', id: 'Humidity', event_id: event, threshold_min: 30, threshold_max: 45 }, send);
  assert.deepEqual(calls[0][1].threshold_min, '30');
  assert.deepEqual(calls[0][1].threshold_max, '45');
});

test('overnight window preserves the two clock bounds for create and edit previews', async () => {
  const { calls, send } = fakeSend();
  const time = { time_after: ['21:00'], time_before: ['08:00'], dry_run: true };
  await handleAutomations({ action: 'create', name: 'Overnight humidity',
    accessory_id: 'Humidity sensor', characteristic: 'current_humidity', trigger_value: '45', scene_id: 'Humidifier', ...time }, send);
  await handleAutomations({ action: 'edit', id: 'Overnight humidity', ...time }, send);
  assert.equal(calls.length, 2);
  for (const [, args] of calls) {
    assert.deepEqual(args.time_after, ['21:00']);
    assert.deepEqual(args.time_before, ['08:00']);
  }
  assert.equal(calls[0][1].dry_run, 'true');
  assert.equal(calls[1][1].dry_run, 'true');
});
