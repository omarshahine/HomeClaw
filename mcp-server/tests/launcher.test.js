import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:net';
import { join } from 'node:path';
import test from 'node:test';
import { Client } from '@modelcontextprotocol/sdk/client/index.js';
import { StdioClientTransport } from '@modelcontextprotocol/sdk/client/stdio.js';

for (const scenario of ['bundled launcher', 'plugin launcher', 'legacy app', 'unversioned relay', 'legacy CLI', 'unguarded relay pair']) {
  test(`bundled launcher selects the correct server (${scenario})`, { timeout: 10000 }, async t => {
    const home = await mkdtemp('/tmp/hc-launch-');
    const socketDirectory = join(home, 'Library/Group Containers/group.com.shahine.homeclaw');
    const socketPath = join(socketDirectory, 'homeclaw.sock');
    const cliPath = join(home, 'Test App.app/Contents/MacOS/homeclaw-cli');
    const bundled = scenario === 'bundled launcher';
    const native = bundled || scenario === 'plugin launcher';
    const guardedCLI = scenario !== 'legacy CLI' && scenario !== 'unguarded relay pair';
    const launcherPath = bundled
      ? join(home, 'Test App.app/Contents/Resources/mcp-server.js')
      : join(home, 'launcher.mjs');
    const client = new Client({ name: 'launcher-test', version: '1.0.0' });
    const requests = [];
    const sockets = new Set();
    const server = createServer(socket => {
      sockets.add(socket);
      socket.on('close', () => sockets.delete(socket));
      let data = '';
      socket.on('data', chunk => {
        data += chunk;
        if (!data.includes('\n')) return;
        const request = JSON.parse(data);
        requests.push(request);
        const tools = [{ name: 'native_fixture' }];
        const response = scenario === 'legacy app'
          ? { success: false, error: 'Unknown command: mcp_tools' }
          : { success: true, data: native || scenario === 'unguarded relay pair' ? { relay_version: 1, tools } : tools };
        socket.end(JSON.stringify(response));
      });
    });
    t.after(async () => {
      await client.close();
      for (const socket of sockets) socket.destroy();
      if (server.listening) await new Promise(resolve => server.close(resolve));
      await rm(home, { recursive: true, force: true });
    });

    const bundle = await readFile(new URL('../dist/server.js', import.meta.url), 'utf8');
    const isolatedBundle = bundle
      .replaceAll('/tmp/homeclaw.sock', join(home, 'legacy.sock'))
      .replaceAll('/Applications/HomeClaw.app/Contents/MacOS/homeclaw-cli',
        bundled ? join(home, 'missing-cli') : cliPath);
    assert.notEqual(isolatedBundle, bundle);
    await mkdir(socketDirectory, { recursive: true });
    await mkdir(join(cliPath, '..'), { recursive: true });
    await mkdir(join(launcherPath, '..'), { recursive: true });
    // Mark the app resource as ESM on Node.js versions without syntax detection.
    await writeFile(join(home, 'package.json'), '{"type":"module"}');
    await writeFile(launcherPath, isolatedBundle);
    await writeFile(cliPath, `#!${process.execPath}
const readline = await import('node:readline');
if (process.argv[2] !== 'mcp') process.exit(2);
if (process.argv[3] === '--help') {
  console.log('USAGE: homeclaw-cli${scenario === 'legacy CLI' ? '' : ' mcp'}');
  process.exit(0);
}
if (process.argv[3] === '--relay-capabilities') {
  if (!${guardedCLI}) process.exit(2);
  console.log('migration-preview-guard');
  process.exit(0);
}
readline.createInterface({ input: process.stdin }).on('line', line => {
  const { id, method, params } = JSON.parse(line);
  if (id === undefined) return;
  const result = method === 'initialize'
    ? { protocolVersion: params.protocolVersion, capabilities: { tools: {} },
        serverInfo: { name: 'native-fixture', version: '1.0.0' } }
    : { tools: [{ name: 'native_fixture', inputSchema: { type: 'object' } }] };
  console.log(JSON.stringify({ jsonrpc: '2.0', id, result }));
});
`, { mode: 0o755 });

    server.listen(socketPath);
    await once(server, 'listening');
    await client.connect(new StdioClientTransport({
      command: process.execPath,
      args: [launcherPath],
      env: { HOME: home },
    }));
    const { tools } = await client.listTools();
    if (native) {
      assert.equal(client.getServerVersion().name, 'native-fixture');
      assert.deepEqual(tools.map(tool => tool.name), ['native_fixture']);
    } else {
      assert.equal(client.getServerVersion().name, 'homeclaw');
      assert.ok(tools.some(tool => tool.name === 'homekit_status'));
    }
    if (scenario === 'unguarded relay pair') {
      const reply = await client.callTool({
        name: 'homekit_automations',
        arguments: {
          action: 'migrate_actions', old_accessory: 'Fixture', new_accessories: ['Replacement'],
          apply: true, dry_run: true,
        },
      });
      assert.equal(reply.isError, true);
      assert.match(reply.content[0].text, /apply and dry_run cannot both be true/);
    }
    assert.deepEqual(requests, guardedCLI ? [{ command: 'mcp_tools', args: { include_relay_version: true } }] : []);
  });
}
