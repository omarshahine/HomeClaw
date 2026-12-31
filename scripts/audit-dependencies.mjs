import { appendFileSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

const severities = ['info', 'low', 'moderate', 'high', 'critical'];
const root = fileURLToPath(new URL('../', import.meta.url));
const isObject = value => value !== null && typeof value === 'object' && !Array.isArray(value);
const packageName = /^(?:@[a-z0-9_.-]+\/)?[a-z0-9_.-]+$/i;
const advisoryURL = /^https:\/\/github\.com\/advisories\/GHSA-[a-z0-9-]+$/i;

export function parseAudit(result, label) {
  try {
    if (result.error || result.signal || /^(?:npm error|npm warn audit)\b/im.test(result.stderr ?? '')
        || ![0, 1].includes(result.status)) throw new Error();
    const report = JSON.parse(result.stdout);
    if (!isObject(report) || Object.hasOwn(report, 'error') || report.auditReportVersion !== 2
        || !isObject(report.vulnerabilities)) throw new Error();
    const findings = Object.entries(report.vulnerabilities);
    const counts = report.metadata?.vulnerabilities;
    if (!isObject(counts) || counts.total !== findings.length
        || result.status !== Number(findings.length > 0)) throw new Error();
    for (const level of severities) {
      if (counts[level] !== findings.filter(([, finding]) => finding?.severity === level).length) {
        throw new Error();
      }
    }
    for (const [name, finding] of findings) {
      if (!packageName.test(name) || !isObject(finding) || finding.name !== name
          || !severities.includes(finding.severity) || !Array.isArray(finding.nodes) || !finding.nodes.length
          || !finding.nodes.every(node => typeof node === 'string' && node.startsWith('node_modules/'))
          || !Array.isArray(finding.via) || !finding.via.length) throw new Error();
      for (const via of finding.via) {
        if (typeof via === 'string') {
          if (!Object.hasOwn(report.vulnerabilities, via)) throw new Error();
        } else if (!isObject(via) || via.name !== name || !severities.includes(via.severity)
                   || typeof via.url !== 'string' || !advisoryURL.test(via.url)) {
          throw new Error();
        }
      }
    }
    return report.vulnerabilities;
  } catch {
    throw new Error(`${label}: npm audit failed or returned invalid JSON`);
  }
}

export function requireCleanRuntime(findings, label) {
  const names = Object.keys(findings);
  if (names.length) throw new Error(`${label}: runtime audit findings: ${names.join(', ')}`);
}

export function developmentAdvisories(findings, packages) {
  if (!isObject(packages) || !Object.hasOwn(packages, '')) throw new Error('Missing lockfile package inventory');
  const rows = [];
  const advisoriesFor = (name, seen) => {
    if (seen.has(name)) return [];
    seen.add(name);
    return findings[name].via.flatMap(via =>
      typeof via === 'string' ? advisoriesFor(via, seen) : [via]);
  };
  for (const [name, finding] of Object.entries(findings)) {
    if (!finding.nodes.every(path => Object.hasOwn(packages, path) && packages[path]?.dev === true)) {
      throw new Error(`Cannot classify ${name} as development-only`);
    }
    const advisories = advisoriesFor(name, new Set());
    if (!advisories.length) throw new Error(`Missing advisory for ${name}`);
    // List root advisories once per affected package. Propagated findings
    // were already checked above and would repeat the same links.
    const direct = finding.via.filter(via => typeof via !== 'string');
    const unique = new Map(direct.map(advisory => [advisory.url, advisory]));
    for (const { severity, url } of unique.values()) rows.push({ name, severity, url });
  }
  return rows;
}

export function auditDirectory({ directory, label, runtime = false, npmCommand = ['npm'], flags = [] }) {
  const [command, ...prefix] = npmCommand;
  const args = [...prefix, 'audit', '--json', '--audit-level=info', ...flags];
  if (runtime) args.push('--omit=dev');
  const result = spawnSync(command, args, { cwd: directory, encoding: 'utf8', timeout: 120000,
    maxBuffer: 16 * 1024 * 1024 });
  const findings = parseAudit(result, label);
  if (runtime) requireCleanRuntime(findings, label);
  return findings;
}

export function reportDevelopmentAdvisories(rows, summaryPath, write = console.log) {
  if (!rows.length) {
    write('Dependency audit found no development advisories.');
    return;
  }
  write(`::warning::Dependency audit found ${rows.length} development-only package/advisory pairs. See the job summary.`);
  const table = [
    '### Development dependency audit', '',
    '| Package | Severity | Advisory |', '| --- | --- | --- |',
    ...rows.map(({ name, severity, url }) => `| \`${name}\` | ${severity} | [${url.split('/').at(-1)}](${url}) |`),
    '',
  ].join('\n');
  if (summaryPath) appendFileSync(summaryPath, `\n${table}\n`);
  else write(table);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  try {
    auditDirectory({ directory: root, label: 'Workspace', runtime: true });
    const findings = auditDirectory({ directory: root, label: 'Workspace (complete)' });
    const { packages } = JSON.parse(readFileSync(join(root, 'package-lock.json'), 'utf8'));
    reportDevelopmentAdvisories(developmentAdvisories(findings, packages), process.env.GITHUB_STEP_SUMMARY);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
