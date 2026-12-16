import test from 'node:test';
import assert from 'node:assert/strict';
import { auditViolations } from './audit-dependencies.mjs';

function fixture() {
  return {
    now: new Date('2026-12-06T00:00:00Z'),
    policy: { expires: '2027-01-04T23:59:59Z', advisories: ['GHSA-fixture'], paths: { 'node_modules/npm/node_modules/tar': ['node_modules/npm/node_modules/pacote'] } },
    manifest: { devDependencies: { npm: 'fixture' } },
    plugin: { devDependencies: { openclaw: 'fixture' }, peerDependencies: { openclaw: '*' } },
    explanation: [{ name: 'tar', dev: true, location: 'node_modules/npm/node_modules/tar', dependents: [{ from: { location: 'node_modules/npm/node_modules/pacote' } }] }],
    report: { vulnerabilities: {
      tar: { nodes: ['node_modules/npm/node_modules/tar'], via: [{ name: 'tar', url: 'https://github.com/advisories/GHSA-fixture' }] },
      npm: { nodes: ['node_modules/npm'], via: ['tar'] },
      openclaw: { nodes: ['node_modules/openclaw'], via: ['npm'] },
    } },
  };
}

test('only enumerated advisories and their tool meta-findings are covered', () => {
  assert.deepEqual(auditViolations(fixture()), []);
});

function fullToolchainFixture() {
  const input = fixture();
  const { vulnerabilities } = input.report;
  input.policy.paths['node_modules/tar'] = ['node_modules/openclaw'];
  input.explanation.push({
    name: 'tar', dev: true, location: 'node_modules/tar',
    dependents: [{ from: { location: 'node_modules/openclaw' } }],
  });
  vulnerabilities.tar.nodes.push('node_modules/tar');
  for (const name of ['libnpmdiff', 'node-gyp', 'pacote']) {
    vulnerabilities[name] = { nodes: ['node_modules/npm/node_modules/' + name], via: ['tar'] };
  }
  vulnerabilities.npm.via = ['libnpmdiff', 'node-gyp', 'pacote'];
  vulnerabilities.openclaw.via = ['npm', 'tar'];
  return input;
}

test('covers both tar paths and their transitive tool findings', () => {
  assert.deepEqual(auditViolations(fullToolchainFixture()), []);
});

test('covers indirect findings regardless of the order they are visited', () => {
  const input = fullToolchainFixture();
  input.report.vulnerabilities.libnpmdiff.via = ['pacote'];
  assert.deepEqual(auditViolations(input), []);
});

test('rejects a meta-finding at an unlisted node and anything depending on it', () => {
  const input = fullToolchainFixture();
  input.report.vulnerabilities.pacote.nodes.push('node_modules/other/node_modules/pacote');
  assert.deepEqual(auditViolations(input).sort(), [
    'Unexcepted audit finding: npm',
    'Unexcepted audit finding: openclaw',
    'Unexcepted audit finding: pacote',
  ]);
});

for (const [label, change] of [
  ['expiry', f => { f.now = new Date('2027-01-05T00:00:00Z'); }],
  ['new tar advisory', f => { f.report.vulnerabilities.tar.via.push({ name: 'tar', url: 'https://github.com/advisories/GHSA-new' }); }],
  ['other vulnerability', f => { f.report.vulnerabilities.ws = { nodes: ['node_modules/ws'], via: [] }; }],
  ['other meta-finding', f => { f.report.vulnerabilities.npm.via.push('ws'); }],
  ['other tar location', f => { f.report.vulnerabilities.tar.nodes.push('node_modules/other/node_modules/tar'); }],
  ['other consumer', f => { f.explanation[0].dependents.push({ from: { location: 'node_modules/other' } }); }],
  ['runtime tar', f => { f.explanation[0].dev = false; }],
  ['runtime host declaration', f => { f.plugin.dependencies = { openclaw: '*' }; }],
  ['runtime npm declaration', f => { f.manifest.dependencies = { npm: '*' }; }],
  ['missing host peer', f => { delete f.plugin.peerDependencies; }],
  ['audit error', f => { f.report.error = { code: 'NETWORK' }; }],
]) {
  test(`rejects ${label}`, () => {
    const input = fixture();
    change(input);
    assert.ok(auditViolations(input).length > 0);
  });
}

function scopedFixture() {
  const input = fixture();
  input.policy.advisories = [];
  input.policy.scopedAdvisories = [{
    advisories: ['GHSA-fixture'], added: '2026-12-05T00:00:00Z',
    reviewBy: '2026-12-22T23:59:59Z', paths: ['node_modules/npm/node_modules/tar'],
    reason: 'Development-only archive tooling is absent from runtime artifacts.',
    upgradeBlocker: 'The fixed major version breaks the pinned consumer stream API.',
  }];
  return input;
}

test('dated scoped exceptions cover only their named advisories and paths', () => {
  assert.deepEqual(auditViolations(scopedFixture()), []);
});

for (const [label, change] of [
  ['review date reached', f => { f.now = new Date('2026-12-23T00:00:00Z'); }],
  ['future added date', f => { f.policy.scopedAdvisories[0].added = '2026-12-07T00:00:00Z'; }],
  ['invalid date', f => { f.policy.scopedAdvisories[0].reviewBy = 'invalid'; }],
  ['global expiry extension', f => { f.policy.scopedAdvisories[0].reviewBy = '2027-02-01T00:00:00Z'; }],
  ['missing rationale', f => { delete f.policy.scopedAdvisories[0].reason; }],
  ['missing blocker', f => { delete f.policy.scopedAdvisories[0].upgradeBlocker; }],
  ['unknown path', f => { f.policy.scopedAdvisories[0].paths.push('node_modules/other/node_modules/tar'); }],
  ['uncovered node', f => {
    f.policy.paths['node_modules/tar'] = ['node_modules/openclaw'];
    f.policy.scopedAdvisories[0].paths = ['node_modules/tar'];
  }],
  ['unnamed advisory', f => { f.report.vulnerabilities.tar.via.push({ name: 'tar', url: 'https://github.com/advisories/GHSA-other' }); }],
  ['runtime consumer', f => { f.explanation[0].dev = false; }],
  ['malformed entries', f => { f.policy.scopedAdvisories = {}; }],
  ['null entry', f => { f.policy.scopedAdvisories = [null]; }],
]) {
  test(`scoped exception rejects ${label}`, () => {
    const input = scopedFixture();
    change(input);
    assert.ok(auditViolations(input).length > 0);
  });
}
