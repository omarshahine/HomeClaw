# Release pipeline (asc)

Read before any archive, TestFlight, or App Store step. The full guide is `appstore/RELEASE.md`.

## Release workflow

Every App Store version must release automatically after approval (`AFTER_APPROVAL`). Both `release` and `submit` correct and verify the existing version policy before submitting, including submissions without metadata. Dry runs never change the policy.

- After every archive + upload, generate a **TestFlight tester update** (template below)
- Release tag must match the uploaded build number: `v{version}+{build}`. The build number is committed first (`scripts/release.sh bump-build`, commit, tag, push), then `beta` builds exactly that number
- CLI binary is sandboxed (`com.apple.security.app-sandbox`) — file-based commands can only read from App Group container
- App Store Connect API setup (below) — `scripts/release.sh` (asc) drives TestFlight and App Store releases
- Release pipeline (below) — `scripts/release.sh` subcommands, Mac Catalyst archive + .pkg export, credential loading

## App Store Connect API setup

App Store Connect API is configured for HomeClaw via the `asc` CLI (`scripts/release.sh`).

- **Credentials**: `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_PRIVATE_KEY_PATH` from `~/.zshrc`; otherwise `release.sh` sources `~/.secrets-macbook-pro.env` (`APP_STORE_CONNECT_API_*`) and `.env.local` (`HOMEKIT_TEAM_ID`, optional `ASC_*`)
- **API key file**: `~/.private_keys/AuthKey_<ASC_KEY_ID>.p8`
- **App**: `6759682551`, bundle `com.shahine.homeclaw`, ASC platform `MAC_OS` (Mac Catalyst on the Mac App Store; no iOS listing)
- **Groups**: "Internal Testers" (beta uploads), "External Testers" (`external`)
- **Profile**: `com.shahine.homeclaw AppStore`, type `MAC_CATALYST_APP_STORE`

```bash
scripts/release.sh status [--build 197]   # read-only: versions, builds, groups (also the auth check)
scripts/release.sh bump-build             # then commit "chore(release): build N", tag v<ver>+N, push
scripts/release.sh beta --dry-run         # archive + export .pkg + asc xcode validate, no upload
TF_CHANGELOG="$(cat /tmp/notes.txt)" scripts/release.sh beta   # -> Internal Testers
scripts/release.sh external [--build N]   # -> External Testers + beta review (was submit_only)
scripts/release.sh archive                # archive only, no upload
```

The `/upload` command drafts tester notes from git log and runs `beta` then `external` via Monitor.

## Release pipeline

HomeClaw's release pipeline is `scripts/release.sh`, driving `asc`. Fastlane (Fastfile/Gymfile/Appfile, Gemfile) was removed on 2026-09-29; `fastlane/` became `appstore/` (metadata, raw `screenshots/`, `framed/`). Guide: `appstore/RELEASE.md`.

**How to apply:**
- Subcommands: `info | status | bump-build | archive | beta | external | metadata | metadata-pull | release | submit | screenshots | frame | upload-screenshots`
- `beta` stops at TestFlight Internal Testers; `external` sends to External Testers; `release` submits to App Review with automatic release after approval; `submit` enforces the same policy without pushing metadata
- `prepare` runs `xcodegen generate` + `npm ci` + `npm run build:mcp` (and requires the committed `mcp-server/dist/server.js` to match) before every archive
- Mac Catalyst archive: destination `generic/platform=macOS,variant=Mac Catalyst`; export is a `.pkg` with manual signing (Apple Distribution + 3rd Party Mac Developer Installer)
- Marketing version comes from the nearest `v*` git tag with `+build` stripped (Apple rejects 4-component versions)
- Build number is `CFBundleVersion` in the committed `Resources/Info.plist`; `beta` seeds `.build-number` so project.yml's pre-build script lands on it, and restores the plist afterwards
- HomeKit entitlement is verified before archive AND on the signed app post-archive; `homeclaw-cli` must be sandboxed (ASC error 90296)
- The Xcode comes from `.xcode-version`; beta Xcodes are refused

## SwiftTUI is incompatible with the Mac App Store sandbox

SwiftTUI calls `tcsetattr(STDIN_FILENO, ...)` to enter raw mode. Under App Sandbox the call returns success but the terminal stays in cooked mode — the TUI renders but arrow keys/Enter leak through as raw `^[[A^[[B` escape sequences.

**Why:** Confirmed empirically on 2026-05-09 while shipping build 157. Build 154 archived fine but ASC rejected it with error 90296 ("App sandbox not enabled" on `homeclaw-cli`). PR #55's claim that "Apple permits unsandboxed bundled CLI helpers — Xcode's git is the canonical example" is wrong for Mac App Store distribution: every bundled executable must have `com.apple.security.app-sandbox=true` or upload fails.

**How to apply:**
- Mac App Store distribution → CLI must have `ENABLE_APP_SANDBOX: YES`. No exceptions.
- TUI features that need raw terminal mode must be gated behind `#if !APP_STORE` (we set `SWIFT_ACTIVE_COMPILATION_CONDITIONS: "$(inherited) APP_STORE"` on the homeclaw-cli Release config).
- The TUI still works for `swift run homeclaw-cli ui` from source — SPM doesn't apply the sandbox or the APP_STORE flag.
- If you want a sandbox-compatible TUI later, options are: TermKit (ncurses-backed, more mature) or Bubble Tea (Go); SwiftTUI is a no-go.
- Adding the APP_STORE flag is the right pattern for any future code paths that need to differ between Mac App Store builds and source/dev builds.

## TestFlight tester update template

After every release build + upload, generate a tester update for App Store Connect.

### Where to Post

App Store Connect > Apps > HomeClaw > TestFlight > (select build) > What to Test

### Template Format

```
Build {BUILD_NUMBER} — {SHORT_TITLE}

New in this build:

- **{feature_1}** — {description}
- **{feature_2}** — {description}

What to test:
1. {specific test step}
2. {specific test step}
3. Verify existing commands still work as expected

{any caveats or known issues}
```

### Key Points

- Keep it concise — testers skim
- Lead with what's new, then what to test
- Mention `--dry-run` when available so testers don't accidentally modify their HomeKit setup
- Note sandbox restrictions if file-based commands are involved

### Release Workflow Checklist

1. Update README with new features
2. Merge PR to main
3. `scripts/release.sh bump-build`, commit it, and tag `v{version}+{build}`
4. Upload: `scripts/release.sh beta` (then `scripts/release.sh external` for external TestFlight); the tag must be on the build-bump commit first
5. Create GitHub release: `gh release create ...`
6. Generate tester update text for App Store Connect


