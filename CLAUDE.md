# HomeClaw agent commands

Read [AGENTS.md](AGENTS.md) for project rules.

## Agent iteration commands

Use `make build`, `make test`, and `make ui-test` for local Catalyst iteration.
`make ui-test ONLY=HomeClawUITests/OnboardingRegressionTests/testOneHomeSkipsSelection`
runs one isolated onboarding test. `make help` lists overrides. These approved
commands use xcodebuild and xcbeautify directly, preserve failure status, and
save raw logs and xcresults under ignored `build/make/`. They generate the
project and install missing npm dependencies. Xcode selection follows
`.xcode-version`, with `DEVELOPER_DIR` or `XCODE_APP` overrides.

Build and unit tests use unsigned Debug, like Catalyst CI. UI tests use the
existing signed DebugUI onboarding scheme and separate synthetic app identity;
`HOMECLAW_UI_SIGNING_IDENTITY` defaults to Apple Development. No simulator is
used because this app is Catalyst-only. The UI command covers onboarding
regressions; screenshot capture remains `scripts/screenshots.sh`. No animation
settings change. Commands serialize per worktree with a PID-recording kernel
lock at `build/make.lock`; the persistent file is harmless after exit or SIGKILL.
Existing CI, screenshot, and release scripts remain authoritative for their gates.

