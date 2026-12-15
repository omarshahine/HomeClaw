#!/usr/bin/env bash
# Local iteration only. Release and CI evidence runners remain authoritative.
set -euo pipefail
cd "$(dirname "$0")/.."
ACTION="${1:-build}"
ONLY="${ONLY:-}"
START=$SECONDS
LOCK="$PWD/build/make.lock"
RUN_DIR=""
RAW_LOG=""
cleanup() {
  local status=$?
  trap - EXIT
  set +e
  if [[ -n "$RAW_LOG" ]]; then
    if [[ "$status" != 0 ]]; then
      printf '%s failed (exit %s) in %ss. Log: %s\n' "$ACTION" "$status" "$((SECONDS-START))" "$RAW_LOG" >&2
      python3 -c 'import re,sys; lines=open(sys.argv[1],errors="replace"); print("".join([s for s in lines if re.search(r"error:|XCTAssert|fatal error|\bfailed\b",s,re.I)][:10]),end="")' "$RAW_LOG" >&2
    else
      printf '%s passed in %ss. Log: %s\n' "$ACTION" "$((SECONDS-START))" "$RAW_LOG"
    fi
  fi
  exit "$status"
}
# Install before acquiring the lock or allocating evidence directories.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
case "$ACTION" in build|test|ui-test) ;; *) echo "Unknown action: $ACTION" >&2; exit 2;; esac
if [[ -n "$ONLY" ]]; then
  [[ "$ACTION" == ui-test && "$ONLY" == HomeClawUITests/OnboardingRegressionTests/?* && "$ONLY" != *[[:space:]]* ]] || {
    echo 'ONLY must be HomeClawUITests/OnboardingRegressionTests/method with make ui-test.' >&2; exit 2;
  }
fi
BEAUTIFY="${XCBEAUTIFY:-/opt/homebrew/bin/xcbeautify}"
[[ -x "$BEAUTIFY" ]] || { echo "Missing xcbeautify: $BEAUTIFY" >&2; exit 1; }
mkdir -p build/make
# Keep the inode: unlinking a flock file lets contenders lock different files.
# Python locks the open file description shared with this shell via fd 9.
# The kernel releases ownership when the last inherited descriptor closes.
# Create the lock owner-only without changing permissions for build artifacts.
original_umask=$(umask)
umask 077
exec 9<> "$LOCK"
umask "$original_umask"
python3 - "$LOCK" "$$" 9<&9 <<'LOCKER'
import fcntl, os, sys
path, owner_pid = sys.argv[1:]
fd = 9
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    owner = os.read(fd, 64).decode(errors='replace').strip()
    sys.exit(f'Another make command owns {path} (PID {owner or "unavailable"}).')
os.ftruncate(fd, 0)
os.write(fd, owner_pid.encode())
LOCKER
RUN_DIR=$(mktemp -d "$PWD/build/make/$ACTION.XXXXXX")
RAW_LOG="$RUN_DIR/xcodebuild.log"
touch "$RAW_LOG"
formatted() {
  local statuses
  set +e
  "$@" 2>&1 | tee -a "$RAW_LOG" | "$BEAUTIFY" --quieter --disable-logging --renderer terminal
  statuses=("${PIPESTATUS[@]}")
  set -e
  if [[ "${statuses[0]}" != 0 ]]; then return "${statuses[0]}"; fi
  if [[ "${statuses[1]}" != 0 ]]; then return "${statuses[1]}"; fi
  return "${statuses[2]}"
}
# Same explicit override / version-pin resolution as scripts/build.sh.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -n "${XCODE_APP:-}" ]]; then
    export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
  else
    if ! pin=$(tr -d '[:space:]' 2>/dev/null < .xcode-version) || [[ -z "$pin" ]]; then
      echo 'error: .xcode-version is missing, unreadable, or empty; restore the file or set DEVELOPER_DIR.' | tee -a "$RAW_LOG" >&2
      exit 1
    fi
    for app in /Applications/Xcode*.app; do
      [[ -d "$app" ]] || continue
      version=$(defaults read "$app/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)
      if [[ "$version" == "$pin" ]]; then export DEVELOPER_DIR="$app/Contents/Developer"; break; fi
    done
    [[ -n "${DEVELOPER_DIR:-}" ]] || { echo "error: Xcode $pin not installed; set DEVELOPER_DIR." | tee -a "$RAW_LOG" >&2; exit 1; }
  fi
fi
if [[ ! -d "$DEVELOPER_DIR" ]]; then
  echo "error: DEVELOPER_DIR does not exist or is not a directory: $DEVELOPER_DIR" | tee -a "$RAW_LOG" >&2
  exit 1
fi
export DEVELOPER_DIR
formatted xcodebuild -version
formatted xcodegen generate
if [[ ! -d node_modules ]]; then formatted npm ci --no-audit --no-fund; fi
SCHEME=HomeClaw
CONFIG=Debug
SIGNING=(CODE_SIGNING_ALLOWED=NO)
if [[ "$ACTION" == test ]]; then SCHEME=HomeClawTests; fi
if [[ "$ACTION" == ui-test ]]; then
  SCHEME=HomeClawOnboardingTests
  CONFIG=DebugUI
  SIGNING=(CODE_SIGNING_ALLOWED=YES "CODE_SIGN_IDENTITY=${HOMECLAW_UI_SIGNING_IDENTITY:-Apple Development}" CODE_SIGN_STYLE=Manual PROVISIONING_PROFILE_SPECIFIER=)
fi
BASE=(xcodebuild -project HomeClaw.xcodeproj -scheme "$SCHEME" -configuration "$CONFIG"
  -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath "$PWD/build/make/DerivedData")
if [[ "$ACTION" == build ]]; then
  formatted "${BASE[@]}" build "${SIGNING[@]}"
else
  SELECTOR=HomeClawTests
  TIMEOUT=30
  MAX_TIMEOUT=60
  if [[ "$ACTION" == ui-test ]]; then
    SELECTOR="${ONLY:-HomeClawUITests/OnboardingRegressionTests}"
    TIMEOUT=120; MAX_TIMEOUT=180
  fi
  test_status=0
  formatted "${BASE[@]}" test "-only-testing:$SELECTOR" -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance "$TIMEOUT" \
    -maximum-test-execution-time-allowance "$MAX_TIMEOUT" \
    -resultBundlePath "$RUN_DIR/Tests.xcresult" "${SIGNING[@]}" || test_status=$?
  summary_status=0
  xcrun xcresulttool get test-results summary --path "$RUN_DIR/Tests.xcresult" > "$RUN_DIR/summary.json" 2>> "$RAW_LOG" || summary_status=$?
  if [[ "$summary_status" == 0 ]]; then
    python3 - "$RUN_DIR/summary.json" <<'SUMMARY' || summary_status=$?
import json, sys
s = json.load(open(sys.argv[1]))
print('Tests: {} passed, {} failed, {} skipped'.format(s['passedTests'], s['failedTests'], s['skippedTests']))
if (s['totalTestCount'] <= 0 or s['passedTests'] != s['totalTestCount']
        or s['failedTests'] or s['skippedTests'] or s.get('expectedFailures', 0)
        or s.get('result') != 'Passed'):
    sys.exit('error: expected a nonempty passing suite with no skipped tests; check ONLY.')
SUMMARY
  fi
  if [[ "$test_status" != 0 ]]; then exit "$test_status"; fi
  exit "$summary_status"
fi
