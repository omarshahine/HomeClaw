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
