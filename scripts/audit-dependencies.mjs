import { readFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = fileURLToPath(new URL('../', import.meta.url));
const read = name => JSON.parse(readFileSync(new URL(`../${name}`, import.meta.url), 'utf8'));

/** Fail closed on new advisories, paths, consumers, or expired exceptions. */
export function auditViolations({ report, explanation, policy, manifest, plugin, now = new Date() }) {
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
  const covered = new Set();
  const vulnerabilities = report.vulnerabilities;
  const tar = vulnerabilities.tar;
  if (tar) {
    const ids = new Set(policy.advisories);
    if (tar.nodes?.length && tar.nodes.every(node => paths[node]
        && explanation.some(entry => entry.location === node))
        && tar.via?.length && tar.via.every(via => typeof via === 'object'
          && via.name === 'tar' && ids.has(via.url?.replace('https://github.com/advisories/', '')))) covered.add('tar');
  }
  // npm/OpenClaw meta-vulnerabilities are waived only when every contributing
  // advisory is the already-covered tar finding, at these exact tool paths.
  for (const [name, nodes] of [
    ['libnpmdiff', ['node_modules/npm/node_modules/libnpmdiff']],
    ['node-gyp', ['node_modules/npm/node_modules/node-gyp']],
    ['pacote', ['node_modules/npm/node_modules/pacote']],
    ['npm', ['node_modules/npm']], ['openclaw', ['node_modules/openclaw']],
  ]) {
    const finding = vulnerabilities[name];
    if (finding?.nodes?.length && finding.nodes.every(node => nodes.includes(node))
        && finding.via?.length && finding.via.every(via => typeof via === 'string' && covered.has(via))) covered.add(name);
  }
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
    const failures = auditViolations({ report, explanation, policy, manifest: read('package.json'), plugin: read('openclaw/package.json') });
    if (failures.length) throw new Error(failures.join('\n'));
    console.log(`Audit passed; only enumerated development-tool tar advisories excepted until ${policy.expires}. ${policy.issue}`);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
