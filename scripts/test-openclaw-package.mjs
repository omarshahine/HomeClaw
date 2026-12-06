import test from 'node:test';
import assert from 'node:assert/strict';
import { cpSync, mkdtempSync, readFileSync, rmSync, symlinkSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const require = createRequire(import.meta.url);
const tar = createRequire(require.resolve('npm/package.json'))('tar');
const manifest = JSON.parse(readFileSync(join(root, 'openclaw/openclaw.plugin.json')));

async function loadAndRegister(entry) {
  const { default: plugin } = await import(pathToFileURL(entry));
  assert.equal(plugin.id, 'homeclaw');
  const tools = [];
  // Registration only: never execute any tool or contact a live gateway.
  plugin.register({ pluginConfig: { binDir: '/nonexistent-homeclaw-test' }, registerTool: tool => tools.push(tool.name) });
  assert.deepEqual(tools.sort(), [...manifest.contracts.tools].sort());
}

test('packed and app-copied plugins register against the real host SDK without bundling it', async t => {
  const scratch = mkdtempSync(join(tmpdir(), 'homeclaw-host-load-'));
  t.after(() => rmSync(scratch, { recursive: true, force: true }));
  // The host supplies openclaw/plugin-sdk and typebox; neither package is
  // copied into the plugin artifact. This emulates host module resolution.
  symlinkSync(join(root, 'node_modules'), join(scratch, 'node_modules'), 'dir');
  const packed = spawnSync('npm', ['pack', '--ignore-scripts', '--json', '--pack-destination', scratch], {
    cwd: join(root, 'openclaw'), encoding: 'utf8', timeout: 30000,
  });
  assert.ifError(packed.error);
  assert.equal(packed.status, 0, packed.stderr);
  const info = JSON.parse(packed.stdout)[0];
  assert.ok(info.files.every(file => !file.path.includes('node_modules/')));
  await tar.x({ file: join(scratch, info.filename), cwd: scratch });
  const pkg = JSON.parse(readFileSync(join(scratch, 'package/package.json')));
  assert.equal(pkg.dependencies?.openclaw, undefined);
  assert.ok(pkg.peerDependencies.openclaw);
  await loadAndRegister(join(scratch, 'package/dist/index.js'));

  // Match project.yml's plugin copy set, checking the production packaging
  // contract as well as npm's files allowlist.
  const project = readFileSync(join(root, 'project.yml'), 'utf8');
  const destination = join(scratch, 'app/Contents/Resources/openclaw');
  for (const name of ['openclaw.plugin.json', 'package.json', 'src', 'skills', 'dist']) {
    assert.ok(project.includes(`\${OPENCLAW}/${name}`));
    cpSync(join(root, 'openclaw', name), join(destination, name), { recursive: true });
  }
  await loadAndRegister(join(destination, 'dist/index.js'));
  assert.ok(require.resolve('openclaw/plugin-sdk/plugin-entry').startsWith(join(root, 'node_modules/openclaw/')));
});
