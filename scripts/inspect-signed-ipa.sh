#!/bin/bash
# Usage: scripts/inspect-signed-ipa.sh <re-signed.ipa> [unsigned-reference.ipa]
# Run it on what the re-signer gives back, before installing. It shows who signed the app, when the
# profile expires and which entitlements were applied, and diffs Info.plist against our unsigned build
# to catch signers that strip UIBackgroundModes or usage strings. Exits 1 if something Greed needs was lost.
set -euo pipefail

[ "$#" -ge 1 ] && [ "$#" -le 2 ] || { echo "usage: $0 <re-signed.ipa> [unsigned-reference.ipa]" >&2; exit 2; }
# Paths the user typed are relative to where they typed them, so resolve them before moving to the repository root.
abspath() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$PWD" "$1" ;; esac; }
SIGNED="$(abspath "$1")"
REF=""
[ -z "${2:-}" ] || REF="$(abspath "$2")"
cd "$(dirname "$0")/.."
if [ -z "$REF" ]; then
  REF="$(ls -t build/out/*-unsigned.ipa 2>/dev/null | head -n 1 || true)"
fi
[ -f "$SIGNED" ] || { echo "no such file: $SIGNED" >&2; exit 2; }
[ -n "$REF" ] && [ -f "$REF" ] || { echo "no unsigned reference IPA (run make ipa, or pass one as the 2nd argument)" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/greed-inspect.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/signed" "$WORK/ref"
unzip -q "$SIGNED" -d "$WORK/signed"
unzip -q "$REF" -d "$WORK/ref"

APP="$(find "$WORK/signed/Payload" -maxdepth 1 -name '*.app' -print -quit)"
RAPP="$(find "$WORK/ref/Payload" -maxdepth 1 -name '*.app' -print -quit)"
[ -d "$APP" ] || { echo "no Payload/*.app in $SIGNED" >&2; exit 2; }
[ -d "$RAPP" ] || { echo "no Payload/*.app in $REF" >&2; exit 2; }

PROBLEMS=0
problem() { echo "PROBLEM: $*"; PROBLEMS=$((PROBLEMS + 1)); }
get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null; }

echo "== Signed IPA:   $SIGNED"
echo "== Reference:    $REF"
echo
echo "== Identity"
SIGNED_ID="$(get "$APP/Info.plist" CFBundleIdentifier || true)"
REF_ID="$(get "$RAPP/Info.plist" CFBundleIdentifier || true)"
echo "bundle id:      $SIGNED_ID  (unsigned build: $REF_ID)"
if [ "$SIGNED_ID" != "$REF_ID" ]; then echo "note: the bundle id was rewritten; Greed does not depend on it."; fi
echo "version:        $(get "$APP/Info.plist" CFBundleShortVersionString || echo '?') build $(get "$APP/Info.plist" CFBundleVersion || echo '?'), git $(get "$APP/Info.plist" GreedGitSHA || echo '?')"

EXE="$(get "$APP/Info.plist" CFBundleExecutable || true)"
SIGINFO="$(codesign -dvv "$APP" 2>&1 || true)"
echo "$SIGINFO" | grep -E '^(Authority|TeamIdentifier|Signature|Identifier|Format)=' | sed 's/^/codesign:       /' || true
if echo "$SIGINFO" | grep -q 'not signed at all'; then problem "the app is not signed at all"; fi
if [ -n "$EXE" ] && [ -f "$APP/$EXE" ]; then
  echo "architectures:  $(lipo -archs "$APP/$EXE" 2>/dev/null || echo unreadable)"
fi

echo
echo "== Embedded provisioning profile"
PROFILE="$APP/embedded.mobileprovision"
if [ ! -f "$PROFILE" ]; then
  problem "no embedded.mobileprovision (a device install needs one)"
else
  PLIST="$WORK/profile.plist"
  if ! security cms -D -i "$PROFILE" > "$PLIST" 2>/dev/null; then
    problem "could not decode embedded.mobileprovision with security cms"
  else
    echo "name:           $(plutil -extract Name raw -o - "$PLIST" 2>/dev/null || echo '?')"
    echo "team:           $(plutil -extract TeamIdentifier.0 raw -o - "$PLIST" 2>/dev/null || echo '?')"
    echo "app id:         $(plutil -extract Entitlements.application-identifier raw -o - "$PLIST" 2>/dev/null || echo '?')"
    DEVICES="$(plutil -extract ProvisionedDevices raw -o - "$PLIST" 2>/dev/null || true)"
    if [ -n "$DEVICES" ]; then echo "devices:        $DEVICES provisioned"; else echo "devices:        (none listed: enterprise or distribution profile)"; fi
    EXPIRY="$(plutil -extract ExpirationDate raw -o - "$PLIST" 2>/dev/null || true)"
    if [ -z "$EXPIRY" ]; then
      problem "profile has no ExpirationDate"
    else
      EXP_EPOCH="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$EXPIRY" +%s 2>/dev/null || echo 0)"
      NOW_EPOCH="$(date +%s)"
      DAYS=$(( (EXP_EPOCH - NOW_EPOCH) / 86400 ))
      echo "expires:        $EXPIRY ($DAYS days from now)"
      if [ "$EXP_EPOCH" -eq 0 ]; then problem "could not parse the profile expiry date";
      elif [ "$DAYS" -lt 0 ]; then problem "the profile has expired";
      elif [ "$DAYS" -lt 7 ]; then problem "the profile expires in under 7 days"; fi
    fi
    echo "profile entitlements:"
    plutil -p "$PLIST" 2>/dev/null | sed -n '/"Entitlements" => {/,/^  }/p' | sed 's/^/    /' || true
  fi
fi

echo
echo "== Entitlements applied to the app"
ENTS="$(codesign -d --entitlements :- "$APP" 2>/dev/null || true)"
if [ -z "$ENTS" ]; then
  echo "(none)"
else
  echo "$ENTS" | plutil -p - 2>/dev/null | sed 's/^/    /' || echo "$ENTS"
fi

echo
echo "== Embedded code"
INJECTED="$(find "$APP" \( -name '*.dylib' -o -name '*.framework' -o -name '*.appex' \) -print || true)"
REF_CODE="$(find "$RAPP" \( -name '*.dylib' -o -name '*.framework' -o -name '*.appex' \) -print || true)"
if [ -n "$INJECTED" ] && [ -z "$REF_CODE" ]; then
  problem "the signer added code that is not in our build:"
  echo "$INJECTED" | sed "s|^$WORK/signed/||; s/^/    /"
else
  echo "none added"
fi

echo
echo "== Info.plist keys Greed relies on"
check_array_member() { # key member
  local members
  members="$(get "$APP/Info.plist" "$1" || true)"
  if echo "$members" | grep -Eq "^[[:space:]]+$2\$"; then echo "ok       $1 contains $2"; else problem "$1 lost '${2//\\/}'"; fi
}
check_array_member UIBackgroundModes audio
check_array_member UIBackgroundModes location
for key in NSLocationWhenInUseUsageDescription NSLocationAlwaysAndWhenInUseUsageDescription NSLocalNetworkUsageDescription; do
  if [ -n "$(get "$APP/Info.plist" "$key" || true)" ]; then echo "ok       $key present"; else problem "$key lost"; fi
done
check_array_member NSBonjourServices '_greed\._tcp'
for key in UIFileSharingEnabled LSSupportsOpeningDocumentsInPlace; do
  if [ "$(get "$APP/Info.plist" "$key" || true)" = "true" ]; then echo "ok       $key true"; else problem "$key lost"; fi
done

echo
echo "== Info.plist diff (unsigned build -> re-signed)"
plutil -p "$RAPP/Info.plist" > "$WORK/ref.txt"
plutil -p "$APP/Info.plist" > "$WORK/signed.txt"
if diff -u "$WORK/ref.txt" "$WORK/signed.txt" | tail -n +3; then :; fi
if cmp -s "$WORK/ref.txt" "$WORK/signed.txt"; then echo "(identical)"; fi

echo
if [ "$PROBLEMS" -ne 0 ]; then
  echo "$PROBLEMS problem(s) found."
  exit 1
fi
echo "No problems found."
