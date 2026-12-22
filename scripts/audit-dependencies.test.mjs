import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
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

function promzardFixture() {
  const input = fixture();
  const path = 'node_modules/npm/node_modules/promzard';
  const consumer = 'node_modules/npm/node_modules/init-package-json';
  input.policy.promzardException = {
    advisory: 'GHSA-fc4x-77cm-c82f', added: '2026-12-05T00:00:00Z', expires: '2027-01-04T23:59:59Z',
    reason: 'Development-only prompt.', upgradeBlocker: 'No fixed version.',
  };
  input.promzardExplanation = [{ name: 'promzard', dev: true, location: path, dependents: [{ from: { location: consumer } }] }];
  Object.assign(input.report.vulnerabilities, {
    promzard: { nodes: [path], via: [{ name: 'promzard', url: 'https://github.com/advisories/GHSA-fc4x-77cm-c82f' }] },
    'init-package-json': { nodes: [consumer], via: ['promzard'] },
    npm: { nodes: ['node_modules/npm'], via: ['init-package-json', 'tar'] },
  });
  return input;
}

test('the promzard exception covers its one advisory and the npm findings it causes', () => {
  assert.deepEqual(auditViolations(promzardFixture()), []);
});

for (const [label, change] of [
  ['no exception', f => { delete f.policy.promzardException; }],
  ['expiry reached', f => { f.now = new Date('2027-01-05T00:00:00Z'); f.policy.expires = '2027-02-01T00:00:00Z'; }],
  ['expiry after the shared one', f => { f.policy.promzardException.expires = '2027-01-05T00:00:00Z'; }],
  ['future added date', f => { f.policy.promzardException.added = '2026-12-07T00:00:00Z'; }],
  ['invalid expiry', f => { f.policy.promzardException.expires = 'invalid'; }],
  ['missing advisory id', f => { delete f.policy.promzardException.advisory; }],
  ['different advisory id', f => { f.policy.promzardException.advisory = 'GHSA-other'; }],
  ['null added date', f => { f.policy.promzardException.added = null; }],
  ['missing added date', f => { delete f.policy.promzardException.added; }],
  ['numeric expiry', f => { f.policy.promzardException.expires = Date.parse('2027-01-04T23:59:59Z'); }],
  ['missing reason', f => { delete f.policy.promzardException.reason; }],
  ['missing blocker', f => { delete f.policy.promzardException.upgradeBlocker; }],
  ['different advisory', f => { f.report.vulnerabilities.promzard.via[0].url = 'https://github.com/advisories/GHSA-other'; }],
  ['second advisory', f => { f.report.vulnerabilities.promzard.via.push({ name: 'promzard', url: 'https://github.com/advisories/GHSA-other' }); }],
  ['different path', f => { f.report.vulnerabilities.promzard.nodes = ['node_modules/promzard']; }],
  ['second path', f => { f.report.vulnerabilities.promzard.nodes.push('node_modules/promzard'); }],
  ['second installed copy', f => { f.promzardExplanation.push({ ...f.promzardExplanation[0], location: 'node_modules/promzard' }); }],
  ['shipped dependency', f => { f.promzardExplanation[0].dev = false; }],
  ['missing explanation', f => { delete f.promzardExplanation; }],
  ['other consumer', f => { f.promzardExplanation[0].dependents.push({ from: { location: 'openclaw' } }); }],
  ['other init-package-json advisory', f => { f.report.vulnerabilities['init-package-json'].via.push({ name: 'init-package-json', url: 'https://github.com/advisories/GHSA-other' }); }],
  ['other init-package-json path', f => { f.report.vulnerabilities['init-package-json'].nodes = ['node_modules/init-package-json']; }],
  ['other vulnerable package', f => { f.report.vulnerabilities.read = { nodes: ['node_modules/npm/node_modules/read'], via: [{ name: 'read' }] }; }],
]) {
  test(`promzard exception rejects ${label}`, () => {
    const input = promzardFixture();
    change(input);
    assert.ok(auditViolations(input).length > 0);
  });
}

test('promzard without an init-package-json finding fails on purpose: a usable fix exists', () => {
  const input = promzardFixture();
  delete input.report.vulnerabilities['init-package-json'];
  input.report.vulnerabilities.npm.via = ['tar'];
  assert.deepEqual(auditViolations(input), ['Unexcepted audit finding: promzard']);
});

test('an invalid exception fails even when npm no longer reports the finding', () => {
  const clean = () => {
    const input = scopedFixture();
    input.policy.promzardException = promzardFixture().policy.promzardException;
    input.report.vulnerabilities = {};
    return input;
  };
  assert.deepEqual(auditViolations(clean()), []);
  for (const [change, expected] of [
    [f => { f.policy.promzardException.expires = '2026-12-05T12:00:00Z'; }, 'Invalid or expired promzard exception'],
    [f => { f.policy.promzardException.advisory = 'GHSA-other'; }, 'Invalid or expired promzard exception'],
    [f => { f.policy.promzardException.added = null; }, 'Invalid or expired promzard exception'],
    [f => { f.policy.promzardException = null; }, 'Invalid or expired promzard exception'],
    [f => { f.policy.scopedAdvisories[0].reviewBy = '2026-12-05T12:00:00Z'; }, 'Invalid or expired scoped tar advisory exception'],
  ]) {
    const input = clean();
    change(input);
    assert.deepEqual(auditViolations(input), [expected]);
  }
});

// The checked-in policy, against the findings it is meant to cover.
function currentPolicyFixture(now = '2027-01-04T23:59:58Z') {
  const input = promzardFixture();
  const full = fullToolchainFixture();
  const { vulnerabilities } = full.report;
  input.now = new Date(now);
  input.policy = JSON.parse(readFileSync(new URL('./npm-audit-exceptions.json', import.meta.url), 'utf8'));
  input.explanation = full.explanation;
  vulnerabilities.tar.via = ['GHSA-5qxq-cgm8-6j7r', 'GHSA-343g-5v7x-x325']
    .map(id => ({ name: 'tar', url: `https://github.com/advisories/${id}` }));
  vulnerabilities.npm.via.push('init-package-json');
  input.report.vulnerabilities = { ...input.report.vulnerabilities, ...vulnerabilities };
  return input;
}

test('the current policy covers both exceptions until 2027-01-04', () => {
  assert.deepEqual(auditViolations(currentPolicyFixture()), []);
});

test('both current exceptions end on 2027-01-04, even if the shared date is moved', () => {
  const input = currentPolicyFixture('2027-01-04T23:59:59Z');
  input.policy.expires = '2027-02-01T00:00:00Z';
  const failures = auditViolations(input);
  for (const expected of ['Invalid or expired scoped tar advisory exception',
    'Unexcepted audit finding: tar', 'Unexcepted audit finding: promzard']) {
    assert.ok(failures.includes(expected), expected);
  }
});

for (const [label, change] of [
  ['another tar advisory', f => { f.report.vulnerabilities.tar.via.push({ name: 'tar', url: 'https://github.com/advisories/GHSA-other' }); }],
  ['another tar path', f => { f.report.vulnerabilities.tar.nodes.push('node_modules/other/node_modules/tar'); }],
  ['another tar consumer', f => { f.explanation[1].dependents.push({ from: { location: 'openclaw' } }); }],
  ['a shipped tar', f => { f.explanation[1].dev = false; }],
]) {
  test(`the current policy rejects ${label}`, () => {
    const input = currentPolicyFixture();
    change(input);
    assert.ok(auditViolations(input).length > 0);
  });
}
