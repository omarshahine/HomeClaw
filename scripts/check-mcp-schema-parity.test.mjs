import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { checkParity, swiftTools } from './check-mcp-schema-parity.mjs';

test('complete canonical descriptors match the reviewed fixture', async () => {
  assert.ok(await checkParity() > 0);
});

for (const [label, mutation] of [
  ['description', tools => { tools[0].description += ' changed'; }],
  ['nested property type', tools => { tools[1].inputSchema.properties.service_index.type = 'string'; }],
  ['action enum', tools => { tools[1].inputSchema.properties.action.enum.push('future_action'); }],
  ['required fields', tools => { tools[1].inputSchema.required = ['accessory_id']; }],
  ['new descriptor field', tools => { tools[0].annotations = { readOnlyHint: true }; }],
  ['removed tool', tools => tools.pop()],
]) {
  test(`rejects fixture drift: ${label}`, async () => {
    const directory = await mkdtemp(join(tmpdir(), 'homeclaw-schema-'));
    try {
      const path = join(directory, 'schemas.json');
      const tools = await swiftTools();
      mutation(tools);
      await writeFile(path, JSON.stringify(tools));
      await assert.rejects(checkParity(path), /fixture drifted/);
    } finally {
      await rm(directory, { recursive: true, force: true });
    }
  });
}

test('parity tests never invoke the live HomeKit dispatcher', async () => {
  const source = await readFile(new URL('../Tests/HomeClawTests/MCPTransportParityTests.swift', import.meta.url), 'utf8');
  assert.doesNotMatch(source, /ToolHandlers\.call\s*\(/,
    'Parity tests must use a recording registry, not live HomeKit operations');
  assert.doesNotMatch(source, /MCPServer\(\)/,
    'Parity transports must receive an explicit non-actuating registry');
});

test('Claude Code only hands stdio to a guarded Swift CLI', async t => {
  const manifest = JSON.parse(await readFile(new URL('../.claude-plugin/plugin.json', import.meta.url), 'utf8'));
  const { command, args } = manifest.mcpServers.homekit;
  const root = fileURLToPath(new URL('..', import.meta.url));
  const dir = await mkdtemp(join(tmpdir(), 'homeclaw plugin '));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const cli = join(dir, 'homeclaw-cli');
  await writeFile(cli, `#!/bin/sh
if [ "$*" = "mcp --relay-capabilities" ]; then
  if read -r line; then exit 5; fi
  echo "$CAPABILITIES"
  exit "$STATUS"
fi
echo "started $*"
cat
`, { mode: 0o700 });
  const run = (capabilities, status = 0, override = cli) => spawnSync(command,
    args.map(arg => arg.replace('${CLAUDE_PLUGIN_ROOT}', root)), {
      env: { ...process.env, HOMECLAW_CLI: override, CAPABILITIES: capabilities, STATUS: String(status) },
      encoding: 'utf8', input: 'initialize\n', timeout: 3000,
    });
  for (const result of [run('', 1), run(''), run('no-migration-preview-guard'), run('migration-preview-guard', 1)]) {
    assert.equal(result.status, 1);
    assert.equal(result.stdout, '');
    assert.match(result.stderr, /update HomeClaw/);
  }
  const relative = run('migration-preview-guard', 0, './homeclaw-cli');
  assert.equal(relative.status, 1);
  assert.match(relative.stderr, /absolute path/);
  const result = run('first\nmigration-preview-guard\nlast');
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.stdout, 'started mcp\ninitialize\n');
});
