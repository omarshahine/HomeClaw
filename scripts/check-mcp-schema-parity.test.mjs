import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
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

test('Claude Code launches the bundled Swift server directly', async () => {
  const manifest = JSON.parse(await readFile(new URL('../.claude-plugin/plugin.json', import.meta.url), 'utf8'));
  assert.deepEqual(manifest.mcpServers.homekit, {
    type: 'stdio', command: '/Applications/HomeClaw.app/Contents/MacOS/homeclaw-cli', args: ['mcp'],
  });
});
