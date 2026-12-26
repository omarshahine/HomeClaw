// Pass the archived homeclaw-cli to exercise its App Group transport, or
// pass the debug SwiftPM executable followed by --swiftpm for an unsigned smoke test.
// Both modes exercise the real stdio transport against an isolated listener.
import assert from 'node:assert/strict';
import { randomInt } from 'node:crypto';
import { once } from 'node:events';
import { createServer } from 'node:net';
import { copyFile, mkdir, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { homedir, tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';
import tools from '../Tests/HomeClawTests/Fixtures/mcp-tools.json' with { type: 'json' };

const [command, mode, ...extra] = process.argv.slice(2);
assert(command && (!mode || mode === '--swiftpm') && extra.length === 0,
  'Usage: node scripts/test-mcp-stdio.mjs <homeclaw-cli> [--swiftpm]');
const id = String(randomInt(2 ** 46));
const path = mode === '--swiftpm'
  ? `/tmp/homeclaw-mcp-${process.getuid()}-${id}.sock`
  : join(homedir(), 'Library/Group Containers/group.com.shahine.homeclaw', `mcp-${id}.sock`);
const status = { ready: true, homes: 0, accessories: 0 };
const energy = { observed_at: '2026-10-01T12:00:00.000Z', endpoints: [{ endpoint: 1, on: true, active_power_w: 0 }] };
const requests = [];
const timeout = { timeout: 5000 };
const listener = createServer(socket => {
  let input = '';
  socket.setEncoding('utf8');
  socket.on('data', chunk => {
    input += chunk;
    if (!input.endsWith('\n')) return;
    const message = JSON.parse(input);
    requests.push(message);
    const data = message.command === 'mcp_tools' ? tools
      : message.args?.arguments?.action === 'get_energy' ? energy : status;
    socket.end(JSON.stringify({ success: true, data }) + '\n');
  });
});
// Before the synthetic listener exists the CLI must serve the full local schema.
const offline = new Client({ name: 'homeclaw-offline', version: '1' });
try {
  await offline.connect(new StdioClientTransport({ command, args: ['mcp', '--test-socket-id', id] }), timeout);
  assert.deepEqual((await offline.listTools({}, timeout)).tools, tools);
  console.log(`Passed offline tools/list (${tools.length} descriptors)`);
} finally {
  await offline.close();
}
listener.listen(path);
await once(listener, 'listening');
const client = new Client({ name: 'homeclaw-smoke', version: '1' });
try {
  await client.connect(new StdioClientTransport({ command, args: ['mcp', '--test-socket-id', id] }), timeout);
  const list = await client.listTools({}, timeout);
  assert.deepEqual(list.tools, tools);
  const reply = await client.callTool({ name: 'homekit_status', arguments: {} }, undefined, timeout);
  assert(!reply.isError);
  assert.deepEqual(JSON.parse(reply.content[0].text), status);
  assert.deepEqual(requests, [
    { command: 'mcp_tools' },
    { command: 'mcp_call', args: { name: 'homekit_status', arguments: {} } },
  ]);
  console.log(`Passed tools/list (${tools.length} descriptors) and tools/call (homekit_status)`);

  const readEnergy = { name: 'homekit_accessories', arguments: { action: 'get_energy', accessory_id: 'Desk Plug' } };
  const reading = await client.callTool(readEnergy, undefined, timeout);
  assert(!reading.isError);
  assert.deepEqual(requests.at(-1), { command: 'mcp_call', args: readEnergy });
  assert.deepEqual(JSON.parse(reading.content[0].text), energy);
  console.log('Passed get_energy relay with an on plug drawing zero watts');

  const deleteAutomation = dryRun => ({
    name: 'homekit_automations',
    arguments: { action: 'delete', automation_id: 'fixture', dry_run: dryRun },
  });
  const beforeDelete = requests.length;
  for (const value of ['true', 'false']) {
    const reply = await client.callTool(deleteAutomation(value), undefined, timeout);
    assert(!reply.isError);
  }
  const rejected = await client.callTool(deleteAutomation('TRUE'), undefined, timeout);
  assert.equal(rejected.isError, true);
  assert.deepEqual(requests.slice(beforeDelete), ['true', 'false'].map(value => ({
    command: 'mcp_call', args: deleteAutomation(value),
  })));
  console.log('Passed legacy automation delete dry_run relay and rejection');

  if (command.endsWith('.app/Contents/MacOS/homeclaw-cli')) {
    // Keep the shipped shim's arguments fixed. Its temporary sibling adds
    // the isolated socket selector before executing the real signed CLI.
    const stage = await mkdtemp(join(tmpdir(), 'homeclaw-stdio-'));
    const legacy = new Client({ name: 'homeclaw-legacy', version: '1' });
    try {
      const shim = join(stage, 'Resources/mcp-server.js');
      await mkdir(join(stage, 'Resources'));
      await mkdir(join(stage, 'MacOS'));
      await copyFile(resolve(dirname(command), '../Resources/mcp-server.js'), shim);
      await writeFile(join(stage, 'MacOS/homeclaw-cli'), `#!/bin/sh
set -eu
[ "$#" = 1 ] && [ "$1" = mcp ] || exit 1
exec "$SMOKE_CLI" mcp --test-socket-id "$SMOKE_SOCKET_ID"
`, { mode: 0o700 });
      const before = requests.length;
      await legacy.connect(new StdioClientTransport({
        command: process.execPath, args: [shim],
        env: { SMOKE_CLI: resolve(command), SMOKE_SOCKET_ID: id },
      }), { timeout: 5000 });
      const list = await legacy.listTools({}, { timeout: 5000 });
      assert.deepEqual(list.tools, tools);
      assert.deepEqual(requests.slice(before), [{ command: 'mcp_tools' }]);
      console.log(`Passed isolated legacy launch, initialize and tools/list (${list.tools.length} Swift tools)`);
    } finally {
      await legacy.close();
      await rm(stage, { recursive: true, force: true });
    }
  }
} finally {
  listener.close();
  await client.close();
}
