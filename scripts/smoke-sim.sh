#!/bin/bash
# Builds Debug for an iOS simulator, launches it in smoke mode and drives it with curl through every
# proxy dialect against an origin on this Mac's loopback. The simulator shares the Mac's network stack,
# so 127.0.0.1:41080 is the app's listener and a loopback origin needs no Internet.
#
# Contract with the app: `-greed.smoke YES` must put it in loopback-only bind, systemDefault egress, no
# permission prompts or keepalive layers AND target guard off (the guard refuses loopback targets, which is
# the only hermetic origin a simulator test has). The script fails clearly if the guard is still on.
#
# Env: GREED_SIM_DEVICE (default "iPhone 17 Pro"), GREED_SIM_UDID (skips the name lookup).
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
require xcodegen xcodebuild xcrun curl python3 shasum lsof

BUNDLE_ID=app.greed.ios
PORT=41080
API="http://127.0.0.1:$PORT/greed/v1"
WORK="build/smoke"
SHOT="$OUT/smoke.png"
APP="$DD/Build/Products/Debug-iphonesimulator/Greed.app"
FAILS=0
UDID=""
BOOTED_BY_US=0
ORIGIN_PID=""

say() { echo "smoke: $*"; }
fail() { echo "smoke FAIL: $*" >&2; FAILS=$((FAILS + 1)); }

cleanup() {
  local rc=$?
  set +e
  if [ -n "$UDID" ]; then
    xcrun simctl io "$UDID" screenshot "$SHOT" >/dev/null 2>&1 && say "screenshot: $SHOT"
    xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1
    if [ "$BOOTED_BY_US" -eq 1 ]; then xcrun simctl shutdown "$UDID" >/dev/null 2>&1; fi
  fi
  if [ -n "$ORIGIN_PID" ]; then
    kill "$ORIGIN_PID" >/dev/null 2>&1
    wait "$ORIGIN_PID" >/dev/null 2>&1
  fi
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT

mkdir -p "$OUT" "$WORK/www"

if lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
  die "something is already listening on $PORT (a running simulator app or iproxy?); stop it first"
fi

# Pick the simulator: the last match is the newest runtime.
if [ -n "${GREED_SIM_UDID:-}" ]; then
  UDID="$GREED_SIM_UDID"
else
  NAME="${GREED_SIM_DEVICE:-iPhone 17 Pro}"
  LISTING="$(xcrun simctl list devices available)"
  UDID="$(echo "$LISTING" | grep -F "    $NAME (" | grep -Eo '[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}' | tail -n 1 || true)"
  [ -n "$UDID" ] || die "no available simulator named '$NAME' (set GREED_SIM_DEVICE or GREED_SIM_UDID)"
fi
say "simulator $UDID"

xcodegen generate --spec project.yml --quiet
xcb build -project Greed.xcodeproj -scheme GreedPhone -configuration Debug \
  -destination "platform=iOS Simulator,id=$UDID" -derivedDataPath "$DD" \
  MARKETING_VERSION="$GREED_VERSION" CURRENT_PROJECT_VERSION="$GREED_BUILD" GREED_GIT_SHA="$GREED_SHA" \
  COMPILER_INDEX_STORE_ENABLE=NO
[ -d "$APP" ] || die "build produced no $APP"

# Origin: python's http.server bound to loopback only (the macOS firewall is on, never listen on a wildcard).
head -c 2097152 /dev/urandom > "$WORK/www/blob.bin"
echo "greed-smoke-ok" > "$WORK/www/hello.txt"
BLOB_SHA="$(shasum -a 256 "$WORK/www/blob.bin" | cut -d' ' -f1)"
ORIGIN_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
python3 -m http.server "$ORIGIN_PORT" --bind 127.0.0.1 --directory "$WORK/www" >"$WORK/origin.log" 2>&1 &
ORIGIN_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if curl -fsS -m 2 --noproxy '*' -o /dev/null "http://127.0.0.1:$ORIGIN_PORT/hello.txt" 2>/dev/null; then break; fi
  sleep 0.3
done
curl -fsS -m 2 --noproxy '*' -o /dev/null "http://127.0.0.1:$ORIGIN_PORT/hello.txt" || die "local origin did not come up"

if ! xcrun simctl list devices | grep "$UDID" | grep -q Booted; then BOOTED_BY_US=1; fi
xcrun simctl bootstatus "$UDID" -b >/dev/null
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP"
xcrun simctl launch "$UDID" "$BUNDLE_ID" -greed.autostart YES -greed.smoke YES >/dev/null
say "launched $BUNDLE_ID with -greed.autostart YES -greed.smoke YES"

STATUS=""
for _ in $(seq 1 60); do
  STATUS="$(curl -fsS -m 2 --noproxy '*' -H 'X-Greed: 1' "$API/status" 2>/dev/null || true)"
  if [ -n "$STATUS" ]; then break; fi
  sleep 1
done
if [ -z "$STATUS" ]; then
  fail "no answer from $API/status within 60 s. The app must start serving on launch with -greed.autostart YES; the placeholder shell from the build-pipeline pass does not."
  exit 1
fi
say "status: $STATUS"

if ! echo "$STATUS" | grep -Eq '"isSimulator"[[:space:]]*:[[:space:]]*true'; then fail "status does not report isSimulator=true"; fi
CONFIG="$(curl -fsS -m 2 --noproxy '*' -H 'X-Greed: 1' "$API/config" 2>/dev/null || true)"
if echo "$CONFIG" | grep -Eq '"targetGuardEnabled"[[:space:]]*:[[:space:]]*true'; then
  fail "target guard is on under -greed.smoke YES; loopback origins will be refused (see the contract at the top of this script)"
fi

# The control API must refuse requests without the header and requests carrying an Origin.
code="$(curl -s -m 3 --noproxy '*' -o /dev/null -w '%{http_code}' "$API/status" || true)"
if [ "$code" != "403" ]; then fail "control request without X-Greed returned $code, expected 403"; else say "ok   control API refuses a missing X-Greed header (403)"; fi
code="$(curl -s -m 3 --noproxy '*' -o /dev/null -w '%{http_code}' -H 'X-Greed: 1' -H 'Origin: http://example.invalid' "$API/status" || true)"
if [ "$code" != "403" ]; then fail "control request with an Origin header returned $code, expected 403"; else say "ok   control API refuses an Origin header (403)"; fi

# check <label> <curl args...>: fetches the 2 MiB blob through the proxy and compares hashes.
check() {
  local label="$1"; shift
  local out="$WORK/$label.out"
  if ! curl -fsS -m 30 --noproxy '' -o "$out" "$@" 2>"$WORK/$label.err"; then
    fail "$label: curl failed: $(tr '\n' ' ' < "$WORK/$label.err")"
    return 0
  fi
  if [ "$(shasum -a 256 "$out" | cut -d' ' -f1)" != "$BLOB_SHA" ]; then
    fail "$label: body differs from the origin file"
    return 0
  fi
  say "ok   $label"
}

P="127.0.0.1:$PORT"
check socks5-hostname --socks5-hostname "$P" "http://localhost:$ORIGIN_PORT/blob.bin"
check socks5          --socks5 "$P" "http://127.0.0.1:$ORIGIN_PORT/blob.bin"
check socks4a         --socks4a "$P" "http://localhost:$ORIGIN_PORT/blob.bin"
check socks4          --socks4 "$P" "http://127.0.0.1:$ORIGIN_PORT/blob.bin"
check http-connect    -p -x "http://$P" "http://localhost:$ORIGIN_PORT/blob.bin"
check absolute-form   -x "http://$P" "http://127.0.0.1:$ORIGIN_PORT/blob.bin"

# Concurrency: eight simultaneous sessions through the same listener.
PIDS=""
for i in 1 2 3 4 5 6 7 8; do
  ( check "parallel-$i" --socks5-hostname "$P" "http://localhost:$ORIGIN_PORT/blob.bin" ) &
  PIDS="$PIDS $!"
done
for p in $PIDS; do
  if ! wait "$p"; then fail "a parallel fetch subshell failed"; fi
done
# Failures inside the subshells cannot bump FAILS here; recount from their error files.
for f in "$WORK"/parallel-*.err; do
  if [ -s "$f" ]; then fail "parallel fetch error: $(tr '\n' ' ' < "$f")"; fi
done
for i in 1 2 3 4 5 6 7 8; do
  if [ ! -s "$WORK/parallel-$i.out" ] || [ "$(shasum -a 256 "$WORK/parallel-$i.out" | cut -d' ' -f1)" != "$BLOB_SHA" ]; then
    fail "parallel-$i: body missing or differs"
  fi
done

STATUS="$(curl -fsS -m 2 --noproxy '*' -H 'X-Greed: 1' "$API/status" 2>/dev/null || true)"
say "final status: $STATUS"

if [ "$FAILS" -ne 0 ]; then
  echo "smoke: $FAILS failure(s)" >&2
  exit 1
fi
say "all checks passed"
