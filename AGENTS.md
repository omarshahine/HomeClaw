# HomeClaw

Xcode: follow [the Xcode golden path](Documentation/Development/Xcode-Golden-Path.md). Run `setup-xcode-mcp --check` first.

HomeClaw exposes Apple HomeKit accessories via a CLI tool, plugins for Claude Code and OpenClaw, and a stdio MCP server for Claude Desktop. It uses a unified Mac Catalyst architecture with an AppKit bridge bundle for the macOS menu bar.

## Agent iteration commands

Use `make build`, `make test`, and `make ui-test` for local Catalyst iteration.
`make ui-test ONLY=HomeClawUITests/OnboardingRegressionTests/testOneHomeSkipsSelection`
runs one isolated onboarding test. `make help` lists overrides. These approved
commands use xcodebuild and xcbeautify directly, preserve failure status, and
save raw logs and xcresults under ignored `build/make/`. They generate the
project and install missing npm dependencies. Xcode selection follows
`.xcode-version`. If the pinned version is unavailable, run with an explicit
override, for example `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer make build`.
`XCODE_APP` also accepts the path to an installed Xcode app.

Build and unit tests use unsigned Debug, like Catalyst CI. UI tests use the
existing signed DebugUI onboarding scheme and separate synthetic app identity;
`HOMECLAW_UI_SIGNING_IDENTITY` defaults to Apple Development. No simulator is
used because this app is Catalyst-only. The UI command covers onboarding
regressions; screenshot capture remains `scripts/screenshots.sh`. No animation
settings change. Commands serialize per worktree with a PID-recording kernel
lock at `build/make.lock`; the persistent file is harmless after exit or SIGKILL.
Existing CI, screenshot, and release scripts remain authoritative for their gates.

## Architecture

```
Claude Code → Plugin (.claude-plugin/) → stdio launcher ────────────┐
Claude Desktop → homeclaw-cli mcp ──────────────────────────────────┤
OpenClaw → Plugin (openclaw/) → homeclaw-cli ────────────────────────┤
                                                                     ▼
                                              /tmp/homeclaw.sock (JSON newline-delimited)
                                                                     │
                                              HomeClaw (Mac Catalyst UIKit app)
                                                ├── HomeKitManager (direct, in-process)
                                                ├── SocketServer (for CLI/MCP clients)
                                                └── macOSBridge.bundle (NSStatusItem menu bar)
```

**Single-process design.** `HMHomeManager` requires a UIKit/Catalyst app with the HomeKit entitlement. By making the entire app Catalyst, HomeKit access is direct (no IPC), signing is unified (single archive), and App Store submission is clean. The macOSBridge plugin bundle provides the native macOS menu bar via `NSStatusItem`.

**Note:** The native Streamable HTTP MCP server is **off by default** and can be enabled in Settings → Integrations. When enabled it binds only to loopback at `http://127.0.0.1:9090/mcp`, is owned by the Catalyst app lifecycle, and exposes `/healthz` for readiness. It uses SwiftNIO directly, with Host/Origin validation and a deny-by-default read-only tool allowlist; no bearer token or shell launch is required. The Node.js stdio fallback remains available through the launcher. `MCP/_disabled/` contains an excluded, superseded SDK/token prototype, not the active implementation.

## Project Structure

```
Sources/
  homeclaw/              # Unified Catalyst app (Xcode target via XcodeGen)
    App/                 # UIApplicationDelegate entry point, scene delegates
    Bridge/              # BridgeProtocols.swift (Mac2iOS, iOS2Mac)
    MCP/_disabled/       # Preserved HTTP MCP server code (not compiled)
    HomeKit/             # HomeKitManager, SocketServer, CharacteristicMapper,
                         # AccessoryModel, DeviceMap, CharacteristicCache,
                         # HomeEventLogger, WebhookCircuitBreaker
    Views/               # SettingsView, IntegrationsSettingsView
    Shared/              # AppConfig, AppLogger, HomeClawConfig
    Shared/_disabled/    # Preserved KeychainManager (not compiled)
  macOSBridge/           # AppKit bundle (NSStatusItem menu bar)
    MacOSController.swift  # NSStatusItem + NSMenu
    Info.plist           # NSPrincipalClass: MacOSController
  homeclaw-cli/          # CLI tool (SPM executable + Xcode target)
    Commands/            # list, get, set, search, scenes, automations, status, config, device-map
    Commands/_disabled/  # Preserved token command (not compiled)
    SocketClient.swift   # Direct socket communication
Resources/               # Info.plist, entitlements, app icons
scripts/build.sh         # Build & install script (debug/release for local use)
scripts/release.sh       # Release pipeline (asc): archive, TestFlight, App Store; see appstore/RELEASE.md
mcp-server/              # Node.js stdio launcher and fallback server
openclaw/                # HomeClaw — OpenClaw plugin
  openclaw.plugin.json   # Plugin manifest (configurable binDir)
  src/index.ts           # Plugin entry point
  skills/homekit/        # HomeKit skill definition

App bundle layout (after build):
  Contents/MacOS/HomeClaw                # Catalyst app executable
  Contents/MacOS/homeclaw-cli            # Bundled CLI binary
  Contents/Resources/macOSBridge.bundle  # AppKit menu bar plugin
  Contents/Resources/mcp-server.js       # Node.js stdio launcher and fallback
  Contents/Resources/openclaw/           # Bundled OpenClaw plugin files
```

## Build System

Two build systems:
- **Xcode** (`xcodebuild`): Builds `HomeClaw` (Catalyst), `macOSBridge` (macOS bundle), and `homeclaw-cli` (macOS tool)
- **npm** (esbuild): Builds the Node.js MCP launcher and fallback

SPM (`Package.swift`) is retained for CI — it builds `homeclaw-cli` only. The main app is Catalyst-only (Xcode).

The `scripts/build.sh` orchestrates xcodegen + xcodebuild:

```bash
scripts/build.sh --release --install   # Full build + install to /Applications
scripts/build.sh --debug               # Debug build only
scripts/build.sh --team-id ABCDE12345  # Use a different Apple Developer team
npm run build:mcp                      # Build the Node.js MCP launcher and fallback
```

**npm workspaces**: Root `package.json` defines workspaces for `openclaw` and `mcp-server`. Run `npm install` from the project root.

### Xcode version

The Xcode this project builds with is pinned in `.xcode-version` (currently
**27.1**). `scripts/build.sh` and `scripts/release.sh` resolve that pin to
an installed `Xcode.app` by its `CFBundleShortVersionString`, so a beta and a
release build can sit side by side in `/Applications` under any name.

Both print the toolchain in use on every run. If the pinned version is not
installed they fail with the list of what is, rather than silently building on a
different Xcode.

Override for a one-off build:

```bash
XCODE_APP=/Applications/Xcode.app scripts/build.sh --debug
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer scripts/release.sh archive
```

Either variable may also live in `.env.local`. When bumping the pin, edit
`.xcode-version`; CI picks it up automatically when the runner image has that
Xcode, and warns instead of failing when it does not.

### XcodeGen

XcodeGen checks converter availability before generation, then runs
`scripts/finalize-project.sh` after generation. The script uses
Apple's `xcodebuild -convert-project 'Xcode Project'` to write
`project.xcproj` inside the existing `.xcodeproj` bundle. Generation requires an
installed Xcode 27.2 or later; it uses `DEVELOPER_DIR` when suitable, otherwise
finds a compatible Xcode in `/Applications`. This selection applies only to the
conversion process and does not change the selected build toolchain. Set
`XCODE_PROJECT_CONVERTER_DIR` to require a specific converter without discovery.
If conversion fails, the finalizer restores the previous JSON (or the initial
PBX project) and retains failed output for diagnosis. Xcode 27
and later can read the generated JSON project. Do not run a PBX-only patch after
the finalizer.


The root `project.yml` defines all three targets (HomeClaw, macOSBridge, homeclaw-cli). The generated `.xcodeproj` is gitignored — regenerate after cloning:
```bash
xcodegen generate
```

### Development Workflow

```bash
# Generate project + build debug
scripts/build.sh --debug

# Open in Xcode for debugging
xcodegen generate && open HomeClaw.xcodeproj

# Test HomeKit connection over the socket
echo '{"command":"status"}' | nc -U /tmp/homeclaw.sock
```

## Critical: Entitlements & Distribution

### HomeKit is App Store-only on macOS

Apple restricts `com.apple.developer.homekit` to App Store distribution. It **cannot** be included in Developer ID provisioning profiles. This means:

- **Development signing** (`Apple Development`): Works. Xcode automatic signing creates a provisioning profile with HomeKit.
- **Mac App Store**: Works. Single Catalyst app with unified signing.
- **Developer ID**: Not supported. HomeKit entitlement cannot be included in Developer ID provisioning profiles.

Reference: [Apple DTS confirmation](https://developer.apple.com/forums/thread/699085) — "The HomeKit entitlement is only available for App Store apps on macOS."

### HomeKit entitlement file

The HomeKit entitlement is in `Resources/HomeClaw.entitlements`:
```xml
<key>com.apple.developer.homekit</key>
<true/>
```

**Do NOT remove this.** Without it, `HMHomeManager` silently returns zero homes (even with a valid provisioning profile).

### For other developers

Developers need their Apple Developer Team ID. The build script reads it from `.env.local` (gitignored), `--team-id` flag, or `HOMEKIT_TEAM_ID` env var:

```bash
# One-time setup: create .env.local from the example
cp .env.local.example .env.local
# Edit .env.local and set your Team ID

# Build
scripts/build.sh --release --install

# Or pass directly
scripts/build.sh --release --install --team-id YOUR_TEAM_ID
```

Xcode automatic signing creates the required provisioning profile for the developer's team. The team ID is passed to `xcodebuild` via `DEVELOPMENT_TEAM`.

## Key Configuration

| Setting | Location | Default |
|---------|----------|---------|
| Device filter | `~/Library/Application Support/HomeClaw/config.json` | `"accessoryFilterMode": "all"` |
| Default home | `~/Library/Application Support/HomeClaw/config.json` | First home |
| Webhook endpoint | `config.json` → `webhook.webhookEndpoint` | `"/hooks/homeclaw"` |
| Socket path | App Group container or `/tmp/homeclaw.sock` | Auto-detected |

**Mapped webhooks:** HomeClaw uses mapped webhooks (`/hooks/homeclaw`) instead of direct `/hooks/wake` or `/hooks/agent` calls. OpenClaw's `hooks.mappings` config routes events to a dedicated HomeClaw agent. See [openclaw/openclaw#33271](https://github.com/openclaw/openclaw/issues/33271) for the `/hooks/wake` bug that motivated this change.

## MCP Tools

Configure stdio clients to run `/Applications/HomeClaw.app/Contents/MacOS/homeclaw-cli mcp`. The CLI relays MCP tools to the running app over the Unix socket. The Claude Code plugin launcher uses the CLI when both the CLI and running app support it. The Node.js fallback talks directly to the socket and uses schemas from `lib/schemas.js` and handlers from `lib/handlers/homekit.js`.

## Automations (Button Programming)

HomeClaw can create HomeKit automations for programmable switches via the CLI, MCP tools, or socket API. Two creation modes:

- **Inline actions** (`--action` / `actions` array): Creates a scene named after the automation. Each action specifies an accessory, property, and value. Note: the Home app uses a private API for hidden automation-only action sets; our action sets are always visible as scenes.
- **Scene reference** (`--scene` / `scene_id`): Links to an existing named scene visible in the Home app.

Implementation: `HomeKitManager.createAutomation()` creates an `HMEventTrigger` watching the button's `input_event` characteristic linked to an `HMActionSet`. The `resolveActions` helper reuses the same accessory/characteristic resolution as `importScene`. Multi-button accessories use `service_index` to target specific buttons (e.g., Aqara AR009 fast mode: Button 1 = index 1, Button 2 = index 2).

## Concurrency Model

- `HomeKitManager` is `@MainActor` (required by `HMHomeManager`). Socket server uses GCD with semaphore+ResponseBox to bridge to MainActor.
- Settings views use `@State` + `Task` for async data loading.
- Swift 6 strict concurrency is enabled (`SWIFT_STRICT_CONCURRENCY: complete`).

## Debugging

```bash
# Check HomeKit status via socket
echo '{"command":"status"}' | nc -U /tmp/homeclaw.sock

# Check entitlements on installed app
codesign -d --entitlements :- "/Applications/HomeClaw.app"

# Check TCC (privacy) permissions
sqlite3 ~/Library/Application\ Support/com.apple.TCC/TCC.db \
  "SELECT client, auth_value FROM access WHERE service = 'kTCCServiceWillow'"

# View HomeClaw logs
log show --predicate 'process == "HomeClaw"' --last 10m --style compact
```

If status shows `ready: false` with 0 homes:
1. Verify HomeKit entitlement is embedded (codesign check above)
2. Verify TCC permission granted (auth_value=2)
3. Verify iCloud is signed in with HomeKit data
4. Restart the app after rebuilding

## Code Style

- Swift 6 with strict concurrency
- `@MainActor` for all HomeKit API interactions
- `os.Logger` via `AppLogger` (categories: homekit, app, socket, cli)
- JSON communication over Unix domain sockets (newline-delimited)

## CI

GitHub Actions (`.github/workflows/tests.yml`) runs on `macos-26`:
- **Build** — builds `homeclaw-cli` via SPM, runs `swift test`, builds `mcp-server` (Node.js)
- **Catalyst App** — runs XcodeGen, selects the `.xcode-version` Xcode when the
  runner has it, checks complete Node/native schema parity, and executes the full
  `HomeClawTests` suite via `scripts/test-catalyst.sh` with
  `CODE_SIGNING_ALLOWED=NO`. The script preserves xcodebuild's exit status and
  requires passing, nonempty xcresult evidence with no skipped tests. CI uploads
  the log and result bundle. Catalyst deployment targets support the macOS 26 runner.
- **Version Consistency** — checks the plugin manifest versions agree

The two macOS jobs (**Build**, **Catalyst App**) run only on pull requests —
macOS minutes bill at 10x Linux, and re-running them on the merge commit's push
to main duplicated what the PR already proved. Pushes to main run only the
Linux **Version Consistency** job.

CI builds and tests the Catalyst app **unsigned only**. The HomeKit entitlement
cannot be provisioned on a runner. Unit tests avoid live HomeKit operations;
passing them proves native code execution, not real accessory access, signing,
or distributability. A signed build still has to happen locally
(`scripts/build.sh`) or via `scripts/release.sh`.

## Clawpatch

Clawpatch: run `clawpatch --help`. Keep `.clawpatch/` ignored; curated features live in `tools/clawpatch/features/`.

## Agent notes (read on demand)

- `docs/agent-notes/release.md`: read before any archive, TestFlight, or App Store step (asc pipeline, credentials, tag/build-number order, tester update template, CLI sandbox and SwiftTUI). Every App Store version releases automatically after approval (`AFTER_APPROVAL`).
- `docs/agent-notes/onboarding.md`: read when changing onboarding scenes or the OnboardingKit dependency.
- `docs/agent-notes/agent-workflow.md`: read when committing through skills (`commit-commands:commit`, never bare `commit`) or waiting on Greptile (its MCP plugin fails here; use `gh api`).
- Hidden action sets: see `docs/PRIVATE_API.md` (write side needs an Apple-only entitlement).

Apple's Xcode skills (swiftui-specialist, swiftui-whats-new-27, app-resizability, app-intents-specialist, app-intents-whats-new-27) come from the global install: ~/.agents/skills, linked into ~/.claude/skills (dotfiles); see the apple-dev skill.
