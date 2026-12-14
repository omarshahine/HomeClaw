#!/bin/bash
# Build a development-signed Mac app zip using installed provisioning profiles.
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "Usage: scripts/build-dev-mac.sh OUTPUT_DIRECTORY" >&2
  exit 2
fi
mkdir -p "$1"
output="$(cd "$1" && pwd -P)"
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

xcodegen generate
npm ci
npm run build:mcp

scratch="$(mktemp -d "${TMPDIR:-/tmp}/studio-dev-mac.XXXXXXXX")"
trap '/usr/bin/trash "$scratch"' EXIT
cat > "$scratch/Signing.xcconfig" <<'CONFIG'
CODE_SIGN_STYLE = Manual
CODE_SIGN_IDENTITY = Apple Development
DEVELOPMENT_TEAM = N9DRSTM2U6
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
