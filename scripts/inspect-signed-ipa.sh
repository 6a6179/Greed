#!/bin/bash
# Usage: scripts/inspect-signed-ipa.sh <re-signed.ipa> [unsigned-reference.ipa]
# Run it on what the re-signer gives back, before installing. It shows who signed the app, when the profile and the
# certificate that signed the app expire (the earlier of those two is when the app stops launching) and which
# entitlements were applied, and diffs Info.plist against our unsigned build to catch signers that strip
# UIBackgroundModes or usage strings. Exits 1 if something Greed needs was lost.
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
    # The app stops launching when the profile or the certificate that signed it expires, whichever comes first. A
    # profile lists every certificate allowed to sign with it, so the signer is read from the code signature itself.
    EARLIEST_EPOCH=""
    EARLIEST_WHAT=""
    SIGNER_DER=""
    SIGNER_IN_PROFILE=0
    OTHER_EARLIEST_EPOCH=""
    OTHER_EARLIEST_WHAT=""
    if codesign -d --extract-certificates="$WORK/signer" "$APP" > /dev/null 2>&1 && [ -s "$WORK/signer0" ]; then
      SIGNER_DER="$WORK/signer0"
    fi
    cert_epoch() { # der-file -> epoch on stdout, or nothing
      local end
      end="$(/usr/bin/openssl x509 -inform DER -in "$1" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true)"
      [ -n "$end" ] || return 0
      date -j -u -f '%b %e %H:%M:%S %Y GMT' "$end" +%s 2>/dev/null || true
    }
    note_expiry() { # epoch what
      if [ -z "$EARLIEST_EPOCH" ] || [ "$1" -lt "$EARLIEST_EPOCH" ]; then EARLIEST_EPOCH="$1"; EARLIEST_WHAT="$2"; fi
    }
    NOW_EPOCH="$(date +%s)"
    days_from_now() { echo $(( ($1 - NOW_EPOCH) / 86400 )); }
    when_text() { if [ "$1" -lt 0 ]; then echo "expired $((-$1)) days ago"; else echo "$1 days from now"; fi; }
    EXPIRY="$(plutil -extract ExpirationDate raw -o - "$PLIST" 2>/dev/null || true)"
    if [ -z "$EXPIRY" ]; then
      problem "profile has no ExpirationDate"
    else
      EXP_EPOCH="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$EXPIRY" +%s 2>/dev/null || echo 0)"
      if [ "$EXP_EPOCH" -eq 0 ]; then
        problem "could not parse the profile expiry date"
      else
        echo "profile expires:     $EXPIRY ($(when_text "$(days_from_now "$EXP_EPOCH")"))"
        note_expiry "$EXP_EPOCH" "the provisioning profile"
      fi
    fi
    CERT_COUNT="$(plutil -extract DeveloperCertificates raw -o - "$PLIST" 2>/dev/null || echo 0)"
    case "$CERT_COUNT" in ''|*[!0-9]*) CERT_COUNT=0 ;; esac
    if [ "$CERT_COUNT" -eq 0 ]; then
      problem "the profile lists no signing certificate, so its expiry cannot be checked"
    fi
    CERT_INDEX=0
    while [ "$CERT_INDEX" -lt "$CERT_COUNT" ]; do
      CERT_DER="$WORK/cert-$CERT_INDEX.der"
      LABEL="certificate $((CERT_INDEX + 1))"
      CERT_INDEX=$((CERT_INDEX + 1))
      if ! plutil -extract "DeveloperCertificates.$((CERT_INDEX - 1))" raw -o - "$PLIST" 2>/dev/null | /usr/bin/base64 -D > "$CERT_DER" 2>/dev/null; then
        problem "could not decode $LABEL"
        continue
      fi
      END_TEXT="$(/usr/bin/openssl x509 -inform DER -in "$CERT_DER" -noout -enddate 2>/dev/null | sed 's/^notAfter=//' || true)"
      CERT_EPOCH="$(cert_epoch "$CERT_DER")"
      IS_SIGNER=0
      ROLE=""
      if [ -n "$SIGNER_DER" ]; then
        if cmp -s "$CERT_DER" "$SIGNER_DER"; then
          IS_SIGNER=1
          SIGNER_IN_PROFILE=1
          ROLE=", signed this app"
        else
          ROLE=", listed but did not sign this app"
        fi
      fi
      if [ -z "$CERT_EPOCH" ]; then
        # An unreadable date only matters for a certificate that may be the signer.
        if [ -z "$SIGNER_DER" ] || [ "$IS_SIGNER" -eq 1 ]; then problem "could not read the expiry of $LABEL"; else echo "$LABEL expires: unreadable$ROLE"; fi
      else
        echo "$LABEL expires: $END_TEXT ($(when_text "$(days_from_now "$CERT_EPOCH")")$ROLE)"
        if [ -z "$SIGNER_DER" ] || [ "$IS_SIGNER" -eq 1 ]; then
          note_expiry "$CERT_EPOCH" "$LABEL"
        elif [ "$CERT_EPOCH" -gt "$NOW_EPOCH" ] && { [ -z "$OTHER_EARLIEST_EPOCH" ] || [ "$CERT_EPOCH" -lt "$OTHER_EARLIEST_EPOCH" ]; }; then
          OTHER_EARLIEST_EPOCH="$CERT_EPOCH"
          OTHER_EARLIEST_WHAT="$LABEL"
        fi
      fi
    done
    if [ -z "$SIGNER_DER" ]; then
      if [ "$CERT_COUNT" -gt 1 ]; then echo "note: the signing certificate could not be read from the code signature, so every listed certificate is counted."; fi
    elif [ "$SIGNER_IN_PROFILE" -eq 0 ]; then
      SIGNER_EPOCH="$(cert_epoch "$SIGNER_DER")"
      if [ -n "$SIGNER_EPOCH" ]; then
        echo "signing certificate expires: $(/usr/bin/openssl x509 -inform DER -in "$SIGNER_DER" -noout -enddate 2>/dev/null | sed 's/^notAfter=//') ($(when_text "$(days_from_now "$SIGNER_EPOCH")"))"
        note_expiry "$SIGNER_EPOCH" "the signing certificate"
      fi
      problem "the certificate that signed the app is not one the profile lists; iOS normally refuses to install that"
    fi
    if [ -n "$EARLIEST_EPOCH" ]; then
      DAYS="$(days_from_now "$EARLIEST_EPOCH")"
      if [ "$DAYS" -lt 0 ]; then WHEN="expired $((-DAYS)) days ago"; else WHEN="in $DAYS days"; fi
      echo "first to expire:     $EARLIEST_WHAT, $WHEN. This is the date the app stops launching."
      if [ "$EARLIEST_EPOCH" -le "$NOW_EPOCH" ]; then problem "$EARLIEST_WHAT has expired"
      elif [ "$DAYS" -lt 7 ]; then problem "$EARLIEST_WHAT expires in under 7 days"; fi
      # The app on the phone only has the profile's list to go by, so it warns from the earliest date in it.
      if [ -n "$OTHER_EARLIEST_EPOCH" ] && [ "$OTHER_EARLIEST_EPOCH" -lt "$EARLIEST_EPOCH" ]; then
        echo "note: $OTHER_EARLIEST_WHAT did not sign the app but runs out first ($(when_text "$(days_from_now "$OTHER_EARLIEST_EPOCH")")). The iPhone app and the Mac menu cannot tell which certificate signed it, so they will warn from that earlier date; the date above is the real one."
      fi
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
