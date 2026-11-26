#!/bin/sh
# Emergency way back: switches off any system proxy that points at Greed, using only `networksetup`. It does not need
# the helper (or Greed.app) at all.
#
#   sudo greed-restore.sh [--dry-run] [--check] [--all] [PORT]
#
#   PORT       the Greed forwarder port the proxies point at (default 47080)
#   --check    only list the services that match; changes nothing and needs no sudo
#   --dry-run  print the networksetup commands instead of running them
#   --all      switch the web, secure web and SOCKS proxies off on every service, whatever they point at
#
# This switches proxies OFF; it cannot put back the exact settings you had before. Only the helper's journal can do that
# (it runs on its own when Greed or the helper stops). The exceptions list Greed wrote stays until you edit it in
# System Settings > Network > (service) > Details > Proxies.
set -eu

PORT=47080
DRY=0
CHECK=0
ALL=0

die() { echo "greed-restore: error: $*" >&2; exit 1; }

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --check) CHECK=1 ;;
    --all) ALL=1 ;;
    -*) echo "usage: greed-restore.sh [--dry-run] [--check] [--all] [PORT]" >&2; exit 64 ;;
    *)
      case "$arg" in
        '' | *[!0-9]*) die "PORT must be a number" ;;
      esac
      PORT="$arg"
      ;;
  esac
done

NETWORKSETUP=/usr/sbin/networksetup
[ -x "$NETWORKSETUP" ] || die "$NETWORKSETUP not found: this script is for macOS"

if [ "$DRY" -eq 0 ] && [ "$CHECK" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
  die "changing network settings needs root: run it with sudo (or use --check / --dry-run)"
fi

# One service per line, minus the explanatory header. A leading * marks a disabled service, which still has settings.
LIST="$(mktemp -t greed-restore)"
trap 'rm -f "$LIST"' EXIT
"$NETWORKSETUP" -listallnetworkservices | sed '1d; s/^\*//' > "$LIST"

# Prints "yes" when `networksetup -get<kind>` says the proxy is enabled and points at 127.0.0.1:$PORT.
points_at_greed() {
  "$NETWORKSETUP" "$2" "$1" | awk -v port="$PORT" '
    /^Enabled:/ { enabled = $2 }
    /^Server:/  { server = $2 }
    /^Port:/    { p = $2 }
    END { if (enabled == "Yes" && server == "127.0.0.1" && p == port) print "yes" }'
}

# Prints "yes" when the proxy of this kind is enabled at all.
is_enabled() {
  "$NETWORKSETUP" "$2" "$1" | awk '/^Enabled:/ { if ($2 == "Yes") print "yes" }'
}

switch_off() {
  if [ "$DRY" -eq 1 ]; then
    echo "[dry-run] would run: $NETWORKSETUP $2 $1 off"
  else
    "$NETWORKSETUP" "$2" "$1" off
  fi
}

FOUND=0
while IFS= read -r service; do
  [ -n "$service" ] || continue
  for pair in "-getwebproxy:-setwebproxystate" "-getsecurewebproxy:-setsecurewebproxystate" "-getsocksfirewallproxy:-setsocksfirewallproxystate"; do
    getter="${pair%%:*}"
    setter="${pair##*:}"
    if [ "$ALL" -eq 1 ]; then
      hit="$(is_enabled "$service" "$getter")"
    else
      hit="$(points_at_greed "$service" "$getter")"
    fi
    if [ "$hit" = "yes" ]; then
      FOUND=$((FOUND + 1))
      echo "greed-restore: $service: $getter is on"
      if [ "$CHECK" -eq 0 ]; then switch_off "$service" "$setter"; fi
    fi
  done
done < "$LIST"

if [ "$FOUND" -eq 0 ]; then
  echo "greed-restore: no proxy pointing at 127.0.0.1:$PORT was found"
elif [ "$CHECK" -eq 1 ]; then
  echo "greed-restore: $FOUND proxy setting(s) point at Greed; run with sudo to switch them off"
elif [ "$DRY" -eq 1 ]; then
  echo "greed-restore: dry run, $FOUND setting(s) would be switched off"
else
  echo "greed-restore: switched off $FOUND proxy setting(s)"
fi
