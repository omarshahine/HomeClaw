import { auditDirectory } from './audit-dependencies.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync, rmSync, symlinkSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const require = createRequire(import.meta.url);
const npmManifest = require.resolve('npm/package.json');
const npm = fileURLToPath(new URL('bin/npm-cli.js', pathToFileURL(npmManifest)));
const tar = createRequire(npmManifest)('tar');
const { parse } = require('yaml');
const manifest = JSON.parse(readFileSync(join(root, 'openclaw/openclaw.plugin.json')));

function copyApp(script, products, projectDir) {
  const contents = join(products, 'HomeClaw.app/Contents');
  mkdirSync(join(contents, 'MacOS'), { recursive: true });
  mkdirSync(join(contents, 'Resources'), { recursive: true });
  writeFileSync(join(contents, 'Resources/mcp-server.js'), 'stale');
  const result = spawnSync('bash', ['-e', '-c', script], {
    cwd: root, encoding: 'utf8', timeout: 60000,
    env: { ...process.env, PROJECT_DIR: projectDir, TARGET_TEMP_DIR: products, BUILT_PRODUCTS_DIR: products,
      PRODUCT_NAME: 'HomeClaw', BUILD_DIR: join(products, 'build'), CONFIGURATION: 'Debug' },
  });
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  const entries = readdirSync(contents, { recursive: true });
  assert.deepEqual(readFileSync(join(contents, 'Resources/mcp-server.js')), readFileSync(join(root, 'Resources/mcp-server.js')));
  assert.ok(!entries.includes('Resources/openclaw/dist/dist'));
  assert.ok(entries.every(entry => !entry.split(/[\\/]/).includes('node_modules')), 'App copy bundled node_modules');
  return join(contents, 'Resources/openclaw');
}

function installRuntimeDependencies(directory, label) {
  // A cold cache needs registry access. Use the repository's pinned npm and
  // allow time for a registry retry without unbounding the packaging test.
  const install = preference => spawnSync(process.execPath, [npm, 'install', preference, '--omit=dev',
    '--legacy-peer-deps', '--ignore-scripts', '--no-audit', '--no-fund', '--package-lock'], {
    cwd: directory, encoding: 'utf8', timeout: 120000,
  });
  let result = install('--prefer-offline');
  // npm still resolves omitted dev dependencies, so a stale @openclaw/ai cache
  // entry beside a fresh openclaw one fails. Refresh the metadata once.
  if (/^npm error code ETARGET$/m.test(result.stderr)) result = install('--prefer-online');
  assert.ifError(result.error);
  assert.equal(result.status, 0, result.stderr);
  auditDirectory({
    directory, label, runtime: true, npmCommand: [process.execPath, npm],
    flags: ['--legacy-peer-deps'],
  });
  // Only the host SDK is supplied by the host. Plugin dependencies must
  // resolve from the install above.
  mkdirSync(join(directory, 'node_modules'), { recursive: true });
  symlinkSync(join(root, 'node_modules/openclaw'), join(directory, 'node_modules/openclaw'), 'dir');
}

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
  // The production copy phase compiles in its project directory. Stage sources
  // separately from the artifacts so build dependencies cannot mask missing
  // runtime dependencies.
  const projectDir = join(scratch, 'source');
  const pluginDir = join(projectDir, 'openclaw');
  const source = join(root, 'openclaw');
  cpSync(source, pluginDir, {
    recursive: true,
    filter: path => path !== join(source, 'node_modules') && path !== join(source, 'dist'),
  });
  cpSync(join(root, 'Resources/mcp-server.js'), join(projectDir, 'Resources/mcp-server.js'));
  symlinkSync(join(root, 'node_modules'), join(projectDir, 'node_modules'), 'dir');
  const project = parse(readFileSync(join(root, 'project.yml'), 'utf8'));
  const script = project.targets.HomeClaw.postBuildScripts.find(step => step.name === 'Bundle CLI + Resources')?.script;
  assert.equal(typeof script, 'string');
  copyApp(script, join(scratch, 'app'), projectDir);
  const destination = copyApp(script, join(scratch, 'app'), projectDir);

  const packed = spawnSync('npm', ['pack', '--ignore-scripts', '--json', '--pack-destination', scratch], {
    cwd: pluginDir, encoding: 'utf8', timeout: 30000,
  });
  assert.ifError(packed.error);
  assert.equal(packed.status, 0, packed.stderr);
  const info = JSON.parse(packed.stdout)[0];
  assert.ok(info.files.every(file => !file.path.includes('node_modules/')));
  await tar.x({ file: join(scratch, info.filename), cwd: scratch });
  const pkg = JSON.parse(readFileSync(join(scratch, 'package/package.json')));
  assert.equal(pkg.dependencies?.openclaw, undefined);
  assert.ok(pkg.peerDependencies.openclaw);
  installRuntimeDependencies(join(scratch, 'package'), 'Packed OpenClaw plugin');
  await loadAndRegister(join(scratch, 'package/dist/index.js'));

  installRuntimeDependencies(destination, 'App-copied OpenClaw plugin');
  await loadAndRegister(join(destination, 'dist/index.js'));
  // Prove the inspection catches host dependencies added by the build script.
  const leakingScript = script + '\nmkdir -p "${APP}/Resources/openclaw/node_modules"\n';
  assert.throws(() => copyApp(leakingScript, join(scratch, 'leaking-app'), projectDir), /App copy bundled node_modules/);
});

test('legacy launcher runs only its sibling Swift CLI and preserves stdio and exit status', t => {
  const app = mkdtempSync(join(tmpdir(), 'HomeClaw compatibility '));
  t.after(() => rmSync(app, { recursive: true, force: true }));
  const shim = join(app, 'Contents/Resources/mcp-server.js');
  cpSync(join(root, 'Resources/mcp-server.js'), shim);
  mkdirSync(join(app, 'Contents/MacOS'));
  writeFileSync(join(app, 'Contents/MacOS/homeclaw-cli'), `#!/bin/sh
[ "$#" = 1 ] && [ "$1" = mcp ] || exit 1
cat
echo diagnostic >&2
exit 42
`, { mode: 0o700 });
  const link = join(app, 'elsewhere/Resources/mcp-server.js');
  mkdirSync(join(app, 'elsewhere/Resources'), { recursive: true });
  symlinkSync(shim, link);
  const result = spawnSync(process.execPath, [link], {
    input: 'initialize\ntools/list\n', encoding: 'utf8', timeout: 5000,
  });
  assert.equal(result.status, 42, result.stderr);
  assert.equal(result.stdout, 'initialize\ntools/list\n');
  assert.equal(result.stderr, 'diagnostic\n');
});

test('legacy launcher reports a missing CLI without a stack trace', t => {
  const app = mkdtempSync(join(tmpdir(), 'HomeClaw incomplete '));
  t.after(() => rmSync(app, { recursive: true, force: true }));
  const shim = join(app, 'Contents/Resources/mcp-server.js');
  cpSync(join(root, 'Resources/mcp-server.js'), shim);
  const result = spawnSync(process.execPath, [shim], { encoding: 'utf8', timeout: 5000 });
  assert.equal(result.status, 1);
  assert.equal(result.stdout, '');
  assert.match(result.stderr.trim(), /^[^\n]*reinstall HomeClaw\.$/);
});
