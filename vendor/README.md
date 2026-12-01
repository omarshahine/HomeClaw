# Temporary npm security bundle

This is a local, reproducible npm 12.2.3 security rebuild. It is not an official npm release.
It replaces the bundled `glob` with 14.0.6, `minimatch` with 11.0.8, and
`path-scurry` with 3.0.0, and adds minimatch's `@isaacs/nonrecursive-glob-match`
1.1.0 dependency. The result identifies itself as `12.2.3+security.20261201`.
Original npm source code and license notices are preserved. Bundled consumer
manifests update only the dependency ranges required by the new glob/minimatch majors.

As of 2026-12-01, official npm 12.2.3 is the latest release and still includes
glob 13.0.6 and minimatch 10.2.5. It already bundles ip-address 10.7.5 and
undici 6.29.1, so those earlier patches are no longer needed. npm child
overrides do not replace these bundled files.

The December 1 refresh moves to npm 12.2.3 and glob 14.0.6, which addresses
GHSA-qxr8-q827-836c (glob `ignore` patterns lacked the braceExpandMax limit;
affected glob 13.0.5 through 14.0.5, which also flagged npm-packlist). Earlier
refreshes addressed GHSA-3g3m-2fjr-6pw4 (glob traversal after cancellation) and
GHSA-g3hv-75wg-m249 (minimatch pattern amplification). These fixes require new
upstream majors; they are not source backports. The root minimatch override
(11.0.3) patches OpenClaw's separate copy. No audit findings are ignored, and
the OpenClaw host version is not downgraded.

The root package pins this archive explicitly and OpenClaw references it through
`"npm": "$npm"`. HomeClaw records npm as a runtime dependency, matching its
existing effective role; Parcel records it as a development dependency. The
root reference is necessary for valid portable resolution: a transitive file
override alone failed dependency-tree/clean-install checks.

Clean installs consume the already-patched archive, including when install
scripts are disabled. The archive is checked by the package lock's SHA-512
integrity. The npm archive needs no install hook or npm security configuration. A separate
OpenClaw consumer compatibility patch is described below.

Regenerate manually from the repository root:

```sh
python3 scripts/rebuild-security-npm.py
```

`npm-security-sources.json` pins the five official registry tarballs by URL and
SHA-512 integrity. The script verifies them before extraction, replaces only
the four dependency package directories, checks that other file bytes and executable modes
are unchanged apart from npm's version and declared glob/minimatch dependency ranges, and writes a deterministic archive.
Temporary original sources remain available for inspection. Provenance records
all changed paths and the resulting hashes. The verification command reconstructs and compares the complete patched tree
against these pinned sources.

Archive SHA-256:
`c8b964520dbcbf7cf159ce706abd312fe5d72e654c1a69752ea324c17205f595`

This adds about 3.6 MB per repository and a temporary maintenance responsibility.
Before changing source pins, review the upstream package changes, regenerate,
verify installed bundle versions and npm parent semver ranges, and rerun clean
full/production installs, audits, builds, unit tests and plugin checks. Keep the
archive, sources, provenance and rebuild script together in any future change.

Remove this rebuild once an official npm release bundles compatible fixed
versions. Restore the root package/override to that official release, regenerate
the lockfile, and verify the actual installed bundle. Package overrides are
root-project policy: consumers of the published plugin do not inherit them, and
this does not patch an unrelated globally installed OpenClaw host.

CI runs `python3 scripts/rebuild-security-npm.py --check` before dependency
installation. This downloads and verifies the pinned sources, reconstructs the
expected file tree, and compares every file byte/executable mode plus provenance
with the committed archive. It does not rewrite the archive or provenance.

CI also runs `node --test scripts/test-security-npm.mjs` after installation.
It checks the installed patched versions and bundled dependency ranges,
regresses cancellation and amplification behavior, and exercises npm install,
workspace discovery, and package packing in an offline fixture. It also checks
OpenClaw's declared limiter API. The lockfile keeps p-limit 7.3.3 for OpenClaw
and the separate compatible 2.3.0 copy for legacy p-locate.

## OpenClaw minimatch consumer compatibility

OpenClaw 2026.10.5 expects RegExp objects in `Minimatch.set`, while minimatch 11
returns Matcher objects. The root postinstall runs
`scripts/patch-openclaw-minimatch.mjs` to accept the new objects' public `test`
method in the systemd environment-file pattern consumer. It checks the exact
locked version and complete file SHA-256 before and after the one-expression
change, is idempotent, rejects upstream drift, and refuses to patch dependency
trees outside this repository. If OpenClaw is absent, workspace-only and
lockfile-only operations safely skip the patch. No installed/global OpenClaw
host is modified.

When intentionally installing with `--ignore-scripts`, run
`node scripts/patch-openclaw-minimatch.mjs` before builds, tests, or using the
local OpenClaw dependency. The regression suite executes the installed wildcard
consumer without initializing a host, and verifies patch idempotence and drift
rejection. Review or remove this patch when updating the locked host version.
