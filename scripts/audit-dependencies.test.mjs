import assert from 'node:assert/strict';
import test from 'node:test';
import {
  auditDirectory, developmentAdvisories, parseAudit, reportDevelopmentAdvisories, requireCleanRuntime,
} from './audit-dependencies.mjs';

const path = 'node_modules/fixture';
const url = 'https://github.com/advisories/GHSA-test-test-test';
const finding = { name: 'fixture', severity: 'low', nodes: [path],
  via: [{ name: 'fixture', severity: 'low', url }] };
const findings = { fixture: finding };
const lockPackages = { '': {}, [path]: { dev: true } };

function output(vulnerabilities = findings) {
  const low = Object.keys(vulnerabilities).length;
  return { status: Number(low > 0), stdout: JSON.stringify({
    auditReportVersion: 2, vulnerabilities,
    metadata: { vulnerabilities: { info: 0, low, moderate: 0, high: 0, critical: 0, total: low } },
  }) };
}

test('a runtime finding at even low severity blocks the gate', () => {
  const fakeAudit = `
    if (!process.argv.includes('--omit=dev')) process.exit(2);
    process.stdout.write(${JSON.stringify(output().stdout)});
    process.exitCode = 1;
  `;
  assert.throws(() => auditDirectory({
    directory: process.cwd(), label: 'Artifact', runtime: true,
    npmCommand: [process.execPath, '-e', fakeAudit, '--'],
  }), /Artifact: runtime audit findings: fixture/);
});

test('a clean audit passes', () => {
  const clean = parseAudit(output({}), 'Fixture');
  requireCleanRuntime(clean, 'Fixture');
  assert.deepEqual(developmentAdvisories(clean, lockPackages), []);
});

test('an exclusively development path warns and passes', () => {
  const rows = developmentAdvisories(parseAudit(output(), 'Fixture'), lockPackages);
  assert.deepEqual(rows, [{ name: 'fixture', severity: 'low', url }]);
  const messages = [];
  reportDevelopmentAdvisories(rows, undefined, value => messages.push(value));
  assert.match(messages[0], /^::warning::/);
  assert.ok(messages[1].includes(url));
});

test('a mixed finding blocks even when another installation is development-only', () => {
  const runtimePath = 'node_modules/consumer/node_modules/fixture';
  const mixed = { fixture: { ...finding, nodes: [path, runtimePath] } };
  assert.throws(() => developmentAdvisories(parseAudit(output(mixed), 'Fixture'),
    { ...lockPackages, [runtimePath]: {} }), /Cannot classify fixture/);
});

test('missing, optional-only and dev-optional paths cannot be waived', () => {
  for (const entry of [undefined, { optional: true }, { devOptional: true }]) {
    assert.throws(() => developmentAdvisories(findings, { '': {}, [path]: entry }), /Cannot classify fixture/);
  }
});

test('propagated advisories do not repeat in the summary and must reach a direct finding', () => {
  const propagated = { name: 'tool', severity: 'low', nodes: ['node_modules/tool'], via: ['fixture'] };
  const packages = { ...lockPackages, 'node_modules/tool': { dev: true } };
  assert.equal(developmentAdvisories(parseAudit(output({ ...findings, tool: propagated }), 'Fixture'), packages).length, 1);
  const cycle = { tool: { ...propagated, via: ['tool'] } };
  assert.throws(() => developmentAdvisories(parseAudit(output(cycle), 'Fixture'), packages), /Missing advisory/);
});

test('audit transport errors and broken reports fail closed', () => {
  for (const bad of [
    { status: 0, stdout: '' },
    { status: 0, stdout: 'not JSON' },
    { status: 0, stdout: '{}' },
    { status: 1, stdout: '{"error":{"code":"E503"}}' },
    { ...output({}), stderr: 'npm warn audit registry unavailable' },
    { ...output({}), status: 1 },
    { ...output(), status: 0 },
    { ...output(), error: new Error('unreadable') },
    output({ fixture: { ...finding, via: ['missing'] } }),
    output({ fixture: { ...finding, nodes: [] } }),
  ]) assert.throws(() => parseAudit(bad, 'Fixture'), /audit failed or returned invalid JSON/);
});
