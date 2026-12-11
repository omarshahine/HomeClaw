#!/usr/bin/env node
// Guards the write path for create-time numeric threshold triggers.
//
// The unit tests cover the bound vocabulary (`AutomationThreshold`) and the CLI's
// translation of an operator prefix into explicit bounds, and `swift test` covers the CLI
// end to end. The last step — handing a range to HomeKit — cannot be unit tested:
// `HMCharacteristic` cannot be constructed in a test, and the Catalyst suite runs unsigned
// without real accessories. Reverting `createAutomation` to `HMCharacteristicEvent` would
// therefore leave every test green while the feature silently did nothing, because an
// equality event on a continuous sensor never fires. This check reads the source instead.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { resolve } from 'node:path';

const root = fileURLToPath(new URL('../', import.meta.url));
const managerPath = resolve(root, 'Sources/homeclaw/HomeKit/HomeKitManager.swift');
const socketPath = resolve(root, 'Sources/homeclaw/HomeKit/SocketServer.swift');
const cliPath = resolve(root, 'Sources/homeclaw-cli/Commands/AutomationsCommand.swift');
const toolHandlersPath = resolve(root, 'Sources/homeclaw/MCP/ToolHandlers.swift');
const schemaPath = resolve(root, 'lib/schemas.js');

export async function checkThresholdTriggerCreate() {
  const manager = await readFile(managerPath, 'utf8');

  // 1. The create path must actually build a threshold range event. Match the constructor
  //    inside `createAutomation` only, so a stray use elsewhere cannot satisfy this.
  const createAutomation = manager.slice(
    manager.indexOf('func createAutomation('),
    manager.indexOf('func createTimeAutomation(')
  );
  assert.ok(createAutomation.length > 0, 'could not locate createAutomation in HomeKitManager');
  assert.match(
    createAutomation,
    /HMCharacteristicThresholdRangeEvent\s*\(\s*characteristic:/,
    'createAutomation must build HMCharacteristicThresholdRangeEvent for threshold triggers'
  );
  assert.match(
    createAutomation,
    /case let \.threshold\(range\)/,
    'createAutomation must switch on the threshold trigger spec when building its event'
  );
  assert.match(
    createAutomation,
    /Self\.thresholdBounds\([\s\S]{0,400}?min: thresholdMin[\s\S]{0,400}?max: thresholdMax/,
    'the live create path must validate bounds through Self.thresholdBounds'
  );
  // The notification refusal moved into `thresholdBounds`; without this the live path could
  // construct the range event for a characteristic HomeKit would then raise on.
  assert.match(
    createAutomation,
    /supportsEventNotification: triggerChar\.properties\.contains\(HMCharacteristicPropertySupportsEventNotification\)/,
    'the live create path must pass the event-notification property into thresholdBounds'
  );
  // The demo branch validates and normalizes through its own helper, so the demo call is
  // asserted separately rather than assumed to cover the live path (or vice versa).
  assert.match(
    createAutomation,
    /Self\.demoThresholdBounds\(\s*min: thresholdMin, max: thresholdMax/,
    'the demo create path must validate bounds through Self.demoThresholdBounds'
  );
  // 2. A threshold create must never also write an equality event, which would mean the
  //    range was silently dropped. Counting matters: the equality branch legitimately
  //    builds one, so a second construction (or a revert to binding the raw NSValue) is what
  //    this catches. A negative match on one exact spelling missed both, because the
  //    variable the old code bound was named `triggerNSValue`, not `triggerValue`.
  const equalityEvents = createAutomation.match(/HMCharacteristicEvent\(\s*characteristic: triggerChar/g) ?? [];
  assert.equal(
    equalityEvents.length,
    1,
    'createAutomation must build exactly one HMCharacteristicEvent, in the equality branch'
  );
  assert.ok(
    !/triggerNSValue/.test(createAutomation),
    'createAutomation still binds a raw NSValue for the trigger value'
  );

  // 3. The socket must accept and forward both bounds as strings.
  const socket = await readFile(socketPath, 'utf8');
  for (const key of ['threshold_min', 'threshold_max']) {
    assert.ok(socket.includes(`args["${key}"]`), `SocketServer does not read '${key}'`);
  }
  assert.match(
    socket,
    /createAutomation\([\s\S]{0,600}?thresholdMin: thresholdMin[\s\S]{0,200}?thresholdMax: thresholdMax/,
    'SocketServer must forward thresholdMin/thresholdMax into createAutomation'
  );

  // 4. The native MCP handler is a separate create entry point from the socket: it must
  //    forward the bounds through `boundText`, which accepts the JSON number the schema
  //    allows. Reading them with `string(args:)` compiles fine and drops every numeric bound,
  //    so the helper call is what is asserted here. The HTTP transport does not currently
  //    allow mutating automations actions, so this pins the handler for when it does.
  const toolHandlers = await readFile(toolHandlersPath, 'utf8');
  assert.match(
    toolHandlers,
    /hk\.createAutomation\([\s\S]{0,400}?thresholdMin: boundText\(args, "threshold_min"\), thresholdMax: boundText\(args, "threshold_max"\)/,
    'the native MCP create handler must forward threshold_min/threshold_max through boundText'
  );

  // 5. The CLI must declare both flags and resolve a comparison prefix locally, so the
  //    socket contract stays "bare value or explicit bounds".
  const cli = await readFile(cliPath, 'utf8');
  for (const flag of ['trigger-min', 'trigger-max']) {
    assert.ok(cli.includes(`customLong("${flag}")`), `CLI does not declare --${flag}`);
  }
  assert.match(
    cli,
    /RowJSON\.splitComparisonPrefix\(value\)/,
    'CLI must resolve the comparison prefix on --trigger-value'
  );
  assert.ok(
    cli.includes('threshold_min') && cli.includes('threshold_max'),
    'CLI must send explicit threshold_min/threshold_max socket args'
  );

  // 6. The published schema must offer the fields for create, or a caller is blocked
  //    before our validation can speak.
  const { tools } = await import(pathToFileURL(schemaPath).href);
  const automations = tools.find(tool => tool.name === 'homekit_automations');
  assert.ok(automations, 'homekit_automations tool missing from lib/schemas.js');
  for (const key of ['threshold_min', 'threshold_max']) {
    const property = automations.inputSchema.properties[key];
    assert.ok(property, `schema is missing '${key}'`);
    assert.match(property.description, /create/, `schema '${key}' does not describe the create action`);
  }
  // The description already mentioned `threshold_min` for edit_threshold, so matching the bare
  // field name proved nothing. This pins the create sentence instead.
  assert.match(
    automations.description,
    /with threshold_min and\/or threshold_max instead of trigger_value to create an ordered threshold trigger/,
    'tool description does not document creating a threshold trigger'
  );

  return true;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    await checkThresholdTriggerCreate();
    console.log('Threshold trigger create wiring OK (app event, socket args, CLI flags, schema)');
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
