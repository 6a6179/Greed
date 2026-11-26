#!/bin/bash
# Usage: scripts/lint-ipa.sh path/to/Greed.ipa
# Checks that an IPA is what the re-signer expects: unsigned, arm64, no embedded code, and the Info.plist
# keys Greed needs at runtime. Reports every violation, then exits 1 if there was at least one.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 <ipa>" >&2; exit 2; }
IPA="$1"
[ -f "$IPA" ] || { echo "lint: no such file: $IPA" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/greed-lint.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

FAILS=0
fail() { echo "LINT FAIL: $*" >&2; FAILS=$((FAILS + 1)); }

if ! unzip -tq "$IPA" >/dev/null 2>&1; then
  echo "LINT FAIL: $IPA is not a valid zip archive" >&2
  exit 1
fi
unzip -q "$IPA" -d "$WORK"

# Top level must be exactly Payload/ (no __MACOSX, no stray files) holding exactly one .app.
TOP="$(ls -A "$WORK")"
if [ "$TOP" != "Payload" ]; then fail "top level of the archive must be only Payload/, found: $(echo "$TOP" | tr '\n' ' ')"; fi
APPS=0
APP=""
for d in "$WORK"/Payload/*; do
  case "$d" in
    *.app) APPS=$((APPS + 1)); APP="$d" ;;
    *) fail "unexpected entry in Payload: ${d#"$WORK"/}" ;;
  esac
done
if [ "$APPS" -ne 1 ]; then
  fail "Payload must contain exactly one .app, found $APPS"
  echo "lint: $FAILS violation(s) in $IPA" >&2
  exit 1
fi

PLIST="$APP/Info.plist"
if [ ! -f "$PLIST" ]; then
  fail "Info.plist missing"
  echo "lint: $FAILS violation(s) in $IPA" >&2
  exit 1
fi

pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null; }

# Signing artefacts: the re-signer adds its own; ours would make it reject or mis-handle the bundle.
if [ -n "$(find "$APP" -name _CodeSignature -print -quit)" ]; then fail "_CodeSignature present"; fi
if [ -n "$(find "$APP" -name embedded.mobileprovision -print -quit)" ]; then fail "embedded.mobileprovision present"; fi
if [ -n "$(find "$APP" -name '*.xcent' -print -quit)" ]; then fail "entitlements file (*.xcent) present"; fi
if [ -n "$(find "$APP" \( -name '*.dylib' -o -name '*.framework' -o -name '*.appex' -o -name '*.xpc' \) -print -quit)" ]; then
  fail "embedded code present (dylib/framework/appex/xpc)"
fi
if [ -e "$APP/Frameworks" ] || [ -e "$APP/PlugIns" ] || [ -e "$APP/Watch" ]; then fail "Frameworks/PlugIns/Watch directory present"; fi

EXE_NAME="$(pb CFBundleExecutable || true)"
if [ -z "$EXE_NAME" ]; then
  fail "CFBundleExecutable missing"
elif [ ! -f "$APP/$EXE_NAME" ]; then
  fail "executable $EXE_NAME missing"
else
  ARCHS="$(lipo -archs "$APP/$EXE_NAME" 2>/dev/null || echo unreadable)"
  if [ "$ARCHS" != "arm64" ]; then fail "executable architectures must be exactly arm64, found: $ARCHS"; fi
  BUILD_INFO="$(vtool -show-build "$APP/$EXE_NAME" 2>/dev/null || true)"
  if ! echo "$BUILD_INFO" | grep -Eq 'platform IOS$'; then
    fail "executable is not built for the iOS device platform (simulator build?)"
  fi
  SIGINFO="$(codesign -dvv "$APP/$EXE_NAME" 2>&1 || true)"
  if echo "$SIGINFO" | grep -Eq '^(Authority|TeamIdentifier)=[A-Za-z0-9]'; then fail "executable carries a signing identity"; fi
  ENTS="$(codesign -d --entitlements :- "$APP/$EXE_NAME" 2>/dev/null || true)"
  if echo "$ENTS" | grep -q '<key>'; then fail "executable carries entitlements"; fi
fi

# Required Info.plist keys.
MODES="$(pb UIBackgroundModes || true)"
if ! echo "$MODES" | grep -Eq '^[[:space:]]+audio$'; then fail "UIBackgroundModes lacks audio"; fi
if ! echo "$MODES" | grep -Eq '^[[:space:]]+location$'; then fail "UIBackgroundModes lacks location"; fi

for key in NSLocationWhenInUseUsageDescription NSLocationAlwaysAndWhenInUseUsageDescription NSLocalNetworkUsageDescription; do
  val="$(pb "$key" || true)"
  if [ -z "$val" ]; then fail "$key missing or empty"; fi
done
BONJOUR="$(pb NSBonjourServices || true)"
if ! echo "$BONJOUR" | grep -Eq '^[[:space:]]+_greed\._tcp$'; then fail "NSBonjourServices lacks _greed._tcp"; fi
if [ "$(pb UIFileSharingEnabled || true)" != "true" ]; then fail "UIFileSharingEnabled is not true"; fi
if [ "$(pb LSSupportsOpeningDocumentsInPlace || true)" != "true" ]; then fail "LSSupportsOpeningDocumentsInPlace is not true"; fi
if [ "$(pb ITSAppUsesNonExemptEncryption || true)" != "false" ]; then fail "ITSAppUsesNonExemptEncryption is not false"; fi
if pb NSAppTransportSecurity >/dev/null; then fail "NSAppTransportSecurity present (ATS exceptions are not needed and must not ship)"; fi

if [ -z "$(pb MinimumOSVersion || true)" ]; then fail "MinimumOSVersion missing"; fi
if [ -z "$(pb CFBundleIdentifier || true)" ]; then fail "CFBundleIdentifier missing"; fi
if [ "$(pb CFBundleDisplayName || true)" != "Greed" ]; then fail "CFBundleDisplayName is not Greed"; fi
for key in CFBundleShortVersionString CFBundleVersion GreedGitSHA; do
  val="$(pb "$key" || true)"
  if [ -z "$val" ]; then
    fail "$key missing or empty"
  elif echo "$val" | grep -q '\$('; then
    fail "$key was not substituted at build time: $val"
  fi
done

# Icon: the compiled catalog and the icon dictionary actool merges into the plist.
if [ ! -f "$APP/Assets.car" ]; then fail "Assets.car missing (asset catalog not compiled)"; fi
if ! pb CFBundleIcons >/dev/null; then fail "CFBundleIcons missing (app icon not wired)"; fi

if [ "$FAILS" -ne 0 ]; then
  echo "lint: $FAILS violation(s) in $IPA" >&2
  exit 1
fi
echo "lint: OK $IPA (id $(pb CFBundleIdentifier), v$(pb CFBundleShortVersionString) build $(pb CFBundleVersion), min iOS $(pb MinimumOSVersion))"
