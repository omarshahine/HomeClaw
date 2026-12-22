import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const read = name => JSON.parse(readFileSync(new URL(`../${name}`, import.meta.url), 'utf8'));

/** Fail closed on new advisories, paths, consumers, or expired exceptions. */
export function auditViolations({ report, explanation, promzardExplanation, policy, manifest, plugin, now = new Date() }) {
  const failures = [];
  if (!(now < new Date(policy.expires))) failures.push(`Tar exception expired: ${policy.expires}`);
  if (manifest.dependencies?.npm || !manifest.devDependencies?.npm
      || plugin.dependencies?.openclaw || !plugin.devDependencies?.openclaw
      || !plugin.peerDependencies?.openclaw) failures.push('Host/tool dependencies must remain development-only with the OpenClaw peer contract');
  if (!report.vulnerabilities || report.error || !Array.isArray(explanation)) return [...failures, 'Malformed audit or dependency explanation'];
  const paths = policy.paths;
  for (const entry of explanation) {
    const parents = paths[entry.location];
    if (entry.name !== 'tar' || entry.dev !== true || !parents || !entry.dependents?.length
        || !entry.dependents.every(edge => parents.includes(edge.from?.location))) {
      failures.push(`Unapproved tar consumer: ${entry.location}`);
    }
  }
  // New advisories need their own dated, path-scoped rationale. They never
  // inherit the broader advisory list or silently extend its expiry.
  const scoped = policy.scopedAdvisories ?? [];
  const validScoped = Array.isArray(scoped) ? scoped.filter(entry => {
    const added = new Date(entry?.added);
    const review = new Date(entry?.reviewBy);
    const valid = typeof entry?.added === 'string' && typeof entry?.reviewBy === 'string'
      && Array.isArray(entry.advisories) && entry.advisories.length > 0
      && entry.advisories.every(id => typeof id === 'string' && /^GHSA-[a-z0-9-]+$/.test(id))
      && Array.isArray(entry.paths) && entry.paths.length > 0
      && entry.paths.every(path => Object.hasOwn(paths, path))
      && typeof entry.reason === 'string' && entry.reason.trim().length > 0
      && typeof entry.upgradeBlocker === 'string' && entry.upgradeBlocker.trim().length > 0
      && added <= now && now < review && review <= new Date(policy.expires);
    if (!valid) failures.push('Invalid or expired scoped tar advisory exception');
    return valid;
  }) : [];
  if (!Array.isArray(scoped)) failures.push('Malformed scoped tar advisory exceptions');
  const covered = new Set();
  const vulnerabilities = report.vulnerabilities;
  const tar = vulnerabilities.tar;
  if (tar) {
    const ids = new Set(policy.advisories);
    if (tar.nodes?.length && tar.nodes.every(node => paths[node]
        && explanation.some(entry => entry.location === node))
        && tar.via?.length && tar.via.every(via => typeof via === 'object'
          && via.name === 'tar' && (ids.has(via.url?.replace('https://github.com/advisories/', ''))
            || validScoped.some(entry => entry.advisories.includes(via.url?.replace('https://github.com/advisories/', ''))
              && tar.nodes.every(node => entry.paths.includes(node)))))) covered.add('tar');
  }
  // One advisory in the npm init prompt, at one path, with one consumer.
  // Unlike the policy file, these identities are fixed here on purpose.
  const prompt = policy.promzardException;
  const advisory = 'GHSA-fc4x-77cm-c82f';
  // Checked even when npm reports no finding, so an expired entry is noticed and removed.
  const validPrompt = prompt?.advisory === advisory
    && typeof prompt.added === 'string' && typeof prompt.expires === 'string'
    && new Date(prompt.added) <= now && now < new Date(prompt.expires)
    && new Date(prompt.expires) <= new Date(policy.expires)
    && typeof prompt.reason === 'string' && prompt.reason.trim().length > 0
    && typeof prompt.upgradeBlocker === 'string' && prompt.upgradeBlocker.trim().length > 0;
  if (prompt !== undefined && !validPrompt) failures.push('Invalid or expired promzard exception');
  if (validPrompt && vulnerabilities.promzard) {
    const path = 'node_modules/npm/node_modules/promzard';
    const consumer = 'node_modules/npm/node_modules/init-package-json';
    const only = (list, value) => list?.length === 1 && list[0] === value;
    const finding = vulnerabilities.promzard;
    const meta = vulnerabilities['init-package-json'];
    const entry = promzardExplanation?.[0];
    if (only(finding.nodes, path) && finding.via?.length === 1
        && finding.via[0].name === 'promzard'
        && finding.via[0].url === `https://github.com/advisories/${advisory}`
        && promzardExplanation?.length === 1 && entry.name === 'promzard' && entry.dev === true
        && entry.location === path && only(entry.dependents?.map(edge => edge.from?.location), consumer)
        // On purpose: promzard without an init-package-json finding means that a usable
        // fixed promzard exists. Then the audit must fail, and this exception must go.
        && only(meta?.nodes, consumer) && only(meta?.via, 'promzard')) {
      covered.add('promzard').add('init-package-json');
    }
  }
  // npm/OpenClaw meta-vulnerabilities are waived only when every contributing
  // advisory is an already-covered finding above, at these exact tool paths.
  const metaPaths = [
    ['libnpmdiff', ['node_modules/npm/node_modules/libnpmdiff']],
    ['node-gyp', ['node_modules/npm/node_modules/node-gyp']],
    ['pacote', ['node_modules/npm/node_modules/pacote']],
    ['npm', ['node_modules/npm']], ['openclaw', ['node_modules/openclaw']],
  ];
  let previousSize;
  do {
    previousSize = covered.size;
    for (const [name, nodes] of metaPaths) {
      const finding = vulnerabilities[name];
      if (finding?.nodes?.length && finding.nodes.every(node => nodes.includes(node))
          && finding.via?.length && finding.via.every(via => typeof via === 'string' && covered.has(via))) covered.add(name);
    }
  } while (covered.size !== previousSize);
  for (const name of Object.keys(vulnerabilities)) {
    if (!covered.has(name)) failures.push(`Unexcepted audit finding: ${name}`);
  }
  return failures;
}

function query(args, allowedStatuses) {
  const result = spawnSync('npm', args, { cwd: root, encoding: 'utf8', timeout: 120000, maxBuffer: 16 * 1024 * 1024 });
  if (result.error || !allowedStatuses.includes(result.status)) throw new Error(result.error?.message ?? result.stderr);
  const value = JSON.parse(result.stdout);
  if (value.error) throw new Error(JSON.stringify(value.error));
  return value;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    const policy = read('scripts/npm-audit-exceptions.json');
    const report = query(['audit', '--json'], [0, 1]);
    const explanation = query(['explain', 'tar', '--json'], [0]);
    const promzardExplanation = report.vulnerabilities?.promzard
      ? query(['explain', 'promzard', '--json'], [0]) : [];
    const failures = auditViolations({ report, explanation, promzardExplanation, policy, manifest: read('package.json'), plugin: read('openclaw/package.json') });
    if (failures.length) throw new Error(failures.join('\n'));
    const scopedReviews = (policy.scopedAdvisories ?? []).map(entry => entry.reviewBy);
    console.log(`Audit passed; only enumerated development-tool advisories excepted until ${policy.expires}.`
      + (scopedReviews.length ? ` Scoped exceptions require review by ${scopedReviews.sort()[0]}.` : '')
      + ` ${policy.issue}`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
