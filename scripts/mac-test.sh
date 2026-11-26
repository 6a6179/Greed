#!/bin/bash
# Runs the Mac app's unit tests (App/macOS/Tests: mode rules, notices, the install plan and its admin command quoting).
# They live in the Xcode project, not the Swift package, so `make test` never sees them.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
require xcodegen xcodebuild

xcodegen generate --spec project.yml --quiet
xcodebuild test -project Greed.xcodeproj -scheme GreedMac -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "${MAC_TEST_DERIVED_DATA:-build/dd-mactest}" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- COMPILER_INDEX_STORE_ENABLE=NO
