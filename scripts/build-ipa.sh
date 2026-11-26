#!/bin/bash
# Builds build/out/Greed-<version>-unsigned.ipa and lints it. No signing identity or profile is involved.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
require xcodegen xcodebuild zip ditto lipo

CONFIG="${CONFIG:-Release}"
STAGE=build/ipa
APP="$DD/Build/Products/$CONFIG-iphoneos/Greed.app"
IPA="$OUT/Greed-$GREED_VERSION-unsigned.ipa"

xcodegen generate --spec project.yml --quiet
rm -rf "$STAGE" "$APP"
mkdir -p "$STAGE/Payload" "$OUT"
rm -f "$IPA"

xcb build -project Greed.xcodeproj -scheme GreedPhone -configuration "$CONFIG" \
  -destination 'generic/platform=iOS' -derivedDataPath "$DD" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="" \
  MARKETING_VERSION="$GREED_VERSION" CURRENT_PROJECT_VERSION="$GREED_BUILD" GREED_GIT_SHA="$GREED_SHA" \
  COMPILER_INDEX_STORE_ENABLE=NO

[ -d "$APP" ] || die "build produced no $APP"

ditto "$APP" "$STAGE/Payload/Greed.app"
find "$STAGE" -name .DS_Store -delete
# -y keeps symlinks, -X drops extra file attributes so the archive is reproducible enough to diff.
( cd "$STAGE" && zip -qry -X "../../$IPA" Payload )

scripts/lint-ipa.sh "$IPA"

if [ -d "$APP.dSYM" ]; then
  ditto -c -k --keepParent "$APP.dSYM" "$OUT/Greed-$GREED_VERSION-iOS.dSYM.zip"
fi
ls -l "$IPA"
shasum -a 256 "$IPA"
