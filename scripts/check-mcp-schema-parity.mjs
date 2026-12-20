#!/usr/bin/env node
import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { resolve } from 'node:path';

const root = fileURLToPath(new URL('../', import.meta.url));
export const swiftPath = resolve(root, 'Sources/homeclaw-cli/MCPToolDescriptors.swift');
export const fixturePath = resolve(root, 'Tests/HomeClawTests/Fixtures/mcp-tools.json');
const literalPattern = /static let allToolsJSON: Data = Data\(#"""\n([\s\S]*?)\n    """#\.utf8\)/;

export async function swiftTools() {
  const source = await readFile(swiftPath, 'utf8');
  const literal = source.match(literalPattern);
  assert.ok(literal, 'MCPToolDescriptors must embed readable raw JSON');
  const tools = JSON.parse(literal[1]);
  assert.ok(tools.length > 0);
  assert.equal(new Set(tools.map(tool => tool.name)).size, tools.length, 'Duplicate tool names');
  return tools;
}

export async function checkParity(path = fixturePath) {
  const tools = await swiftTools();
  assert.deepStrictEqual(JSON.parse(await readFile(path, 'utf8')), tools,
    'XCTest fixture drifted from Swift descriptors');
  return tools.length;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv.includes('--write')) {
    await writeFile(fixturePath, JSON.stringify(await swiftTools(), null, 2) + '\n');
  }
  console.log(`MCP schema parity OK: ${await checkParity()} complete Swift/fixture descriptors`);
}
