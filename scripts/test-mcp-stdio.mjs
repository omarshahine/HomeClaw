// Run with the archived homeclaw-cli as the sole argument. Exercise the real
// App Group and stdio transports without disturbing a running HomeClaw app.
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

const command = process.argv[2];
assert(command, 'Expected a path to homeclaw-cli');
const id = String(randomInt(2 ** 46));
const path = join(homedir(), 'Library/Group Containers/group.com.shahine.homeclaw', `mcp-${id}.sock`);
const status = { ready: true, homes: 0, accessories: 0 };
const requests = [];
const listener = createServer(socket => {
  let input = '';
  socket.setEncoding('utf8');
  socket.on('data', chunk => {
    input += chunk;
    if (!input.endsWith('\n')) return;
    const message = JSON.parse(input);
    requests.push(message);
    socket.end(JSON.stringify({ success: true, data: message.command === 'mcp_tools' ? tools : status }) + '\n');
  });
});
// Before the synthetic listener exists the CLI must serve the full local schema.
const offline = new Client({ name: 'homeclaw-offline', version: '1' });
try {
  await offline.connect(new StdioClientTransport({ command, args: ['mcp', '--test-socket-id', id] }));
  assert.deepEqual((await offline.listTools()).tools, tools);
  console.log(`Passed offline tools/list (${tools.length} descriptors)`);
} finally {
  await offline.close();
}
listener.listen(path);
await once(listener, 'listening');
const client = new Client({ name: 'homeclaw-smoke', version: '1' });
try {
  await client.connect(new StdioClientTransport({ command, args: ['mcp', '--test-socket-id', id] }));
  const list = await client.listTools();
  assert.deepEqual(list.tools, tools);
  const reply = await client.callTool({ name: 'homekit_status', arguments: {} });
  assert(!reply.isError);
  assert.deepEqual(JSON.parse(reply.content[0].text), status);
  assert.deepEqual(requests, [
    { command: 'mcp_tools' },
    { command: 'mcp_call', args: { name: 'homekit_status', arguments: {} } },
  ]);
  console.log(`Passed tools/list (${tools.length} descriptors) and tools/call (homekit_status)`);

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
