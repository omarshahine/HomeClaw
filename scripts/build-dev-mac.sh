#!/bin/bash
# Build a development-signed Mac app zip using installed provisioning profiles.
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "Usage: scripts/build-dev-mac.sh OUTPUT_DIRECTORY" >&2
  exit 2
fi
mkdir -p "$1"
output="$(CDPATH= cd -- "$1" && pwd -P)"
cd "$(dirname "$0")/.."
if [[ -f .env.local ]]; then
  # shellcheck source=/dev/null
  source .env.local
fi
team_id="${HOMEKIT_TEAM_ID:-}"
if [[ -z "$team_id" || "$team_id" == YOUR_TEAM_ID ]]; then
  team_id="${APPLE_TEAM_ID:-}"
fi
if [[ ! "$team_id" =~ ^[A-Z0-9]{10}$ ]]; then
  echo "Set HOMEKIT_TEAM_ID or APPLE_TEAM_ID in .env.local or the environment." >&2
  exit 1
fi

# Match the Xcode override and pin precedence used by scripts/make.sh.
if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -n "${XCODE_APP:-}" ]]; then
    DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
  else
    pin=$(tr -d '[:space:]' < .xcode-version)
    for app in /Applications/Xcode*.app; do
      [[ -d "$app" ]] || continue
      version=$(defaults read "$app/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || true)
      if [[ "$version" == "$pin" ]]; then
        DEVELOPER_DIR="$app/Contents/Developer"
        break
      fi
    done
    if [[ -z "${DEVELOPER_DIR:-}" ]]; then
      echo "Xcode $pin is not installed. Set DEVELOPER_DIR or XCODE_APP to override .xcode-version." >&2
      exit 1
    fi
  fi
fi
if [[ ! -d "$DEVELOPER_DIR" ]]; then
  echo "DEVELOPER_DIR does not point to an installed Xcode developer directory." >&2
  exit 1
fi
export DEVELOPER_DIR

xcodegen generate
npm ci
npm run build:mcp

scratch="$(mktemp -d "${TMPDIR:-/tmp}/studio-dev-mac.XXXXXXXX")"
cleanup() {
  local status=$?
  /usr/bin/trash "$scratch" || printf 'Warning: scratch directory retained at %s\n' "$scratch" >&2
  exit "$status"
}
trap cleanup EXIT
printf 'DEVELOPMENT_TEAM = %s\n' "$team_id" > "$scratch/Signing.xcconfig"
cat >> "$scratch/Signing.xcconfig" <<'CONFIG'
CODE_SIGN_STYLE = Manual
CODE_SIGN_IDENTITY = Apple Development
PROVISIONING_PROFILE_SPECIFIER = $(STUDIO_PROFILE_$(PRODUCT_BUNDLE_IDENTIFIER:c99extidentifier))
STUDIO_PROFILE_com_shahine_homeclaw = com.shahine.homeclaw CATALYST DEVELOPMENT Studio 2026-12-13
CONFIG

asc xcode build --project "HomeClaw.xcodeproj" --scheme "HomeClaw" \
  --configuration Debug --destination "generic/platform=macOS,variant=Mac Catalyst" \
  --derived-data-path "$scratch/DerivedData" \
  --xcodebuild-flag=-xcconfig --xcodebuild-flag="$scratch/Signing.xcconfig"
app="$scratch/DerivedData/Build/Products/Debug-maccatalyst/HomeClaw.app"
codesign --verify --deep --strict "$app"
ditto -c -k --keepParent "$app" "$scratch/app.zip"
mv "$scratch/app.zip" "$output/HomeClaw-development.zip"
printf '%s\n' "$output/HomeClaw-development.zip"
