#!/bin/bash
# Builds build/out/Greed-<version>-macOS-arm64.zip, ad-hoc signed (Apple Silicon will not run unsigned code).
# GREED_MAC_SIGN_IDENTITY is a local opt-in for a stable identity; it is refused in CI.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
require xcodegen xcodebuild codesign ditto

if [ -n "${CI:-}" ] && [ -n "${GREED_MAC_SIGN_IDENTITY:-}" ]; then
  die "refusing to use a signing identity in CI"
fi
IDENTITY="${GREED_MAC_SIGN_IDENTITY:--}"
APP="$DD/Build/Products/Release/Greed.app"
ZIP="$OUT/Greed-$GREED_VERSION-macOS-arm64.zip"

xcodegen generate --spec project.yml --quiet
rm -rf "$APP"
mkdir -p "$OUT"
rm -f "$ZIP"

xcb build -project Greed.xcodeproj -scheme GreedMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DD" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="" \
  ENABLE_HARDENED_RUNTIME=NO CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  MARKETING_VERSION="$GREED_VERSION" CURRENT_PROJECT_VERSION="$GREED_BUILD" GREED_GIT_SHA="$GREED_SHA" \
  COMPILER_INDEX_STORE_ENABLE=NO

[ -d "$APP" ] || die "build produced no $APP"
codesign --verify --deep --strict "$APP"
if [ "$IDENTITY" = "-" ]; then
  # Guard against a real identity leaking in through the environment or project settings.
  # Captured first: `codesign | grep -q` dies of SIGPIPE under pipefail.
  SIGINFO="$(codesign -dvv "$APP" 2>&1 || true)"
  if ! echo "$SIGINFO" | grep -q 'Signature=adhoc'; then die "expected an ad-hoc signature"; fi
fi

ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
ls -l "$ZIP"
shasum -a 256 "$ZIP"
