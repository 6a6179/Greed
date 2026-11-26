#!/bin/sh
# Removes the Greed root helper and everything it installed.
#
#   uninstall-helper.sh [--dry-run] [--force]
#
# It restores first: the installed helper replays its journal and tears down any tunnel (`greedd --restore-and-exit`).
# If that fails, nothing is deleted (the journal is the only way back to your original proxy settings) unless --force
# is given; scripts/greed-restore.sh is the fallback. Deleting Greed.app does NOT remove the helper: this does.
#
# Run as root (sudo, or the app's osascript with administrator privileges). /bin/sh clean. --dry-run changes nothing.
set -eu

LABEL="app.greed.helper"
HELPER="/Library/PrivilegedHelperTools/app.greed.greedd"
TUN="/Library/PrivilegedHelperTools/app.greed.greed-tun"
DAEMON_PLIST="/Library/LaunchDaemons/$LABEL.plist"
SUPPORT_DIR="/Library/Application Support/Greed"
SOCKET="/var/run/$LABEL.sock"
LOG_FILE="/var/log/$LABEL.log"

DRY=0
FORCE=0

die() { echo "uninstall-helper: error: $*" >&2; exit 1; }
say() { echo "uninstall-helper: $*"; }

run() {
  if [ "$DRY" -eq 1 ]; then
    printf '[dry-run] would run:'
    for a in "$@"; do printf ' %s' "$a"; done
    printf '\n'
  else
    "$@"
  fi
}

remove_file() {
  if [ -e "$1" ] || [ -L "$1" ]; then
    run /bin/rm -f "$1"
  else
    say "not present: $1"
  fi
}

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY=1 ;;
    --force) FORCE=1 ;;
    *) echo "usage: uninstall-helper.sh [--dry-run] [--force]" >&2; exit 64 ;;
  esac
done

if [ "$DRY" -eq 0 ]; then
  [ "$(id -u)" -eq 0 ] || die "run as root (sudo), or use --dry-run"
else
  say "dry run: nothing will be changed"
fi

# 1. Restore. The helper is root-owned, so running it as root is safe; a missing one means a partial install.
if [ -x "$HELPER" ]; then
  if [ "$DRY" -eq 1 ]; then
    run "$HELPER" --restore-and-exit
  elif "$HELPER" --restore-and-exit; then
    say "network state restored"
  elif [ "$?" -eq 3 ]; then
    # Exit 3: finished, but some services were changed after Greed wrote them and were left alone.
    say "WARNING: some network services were left as you changed them and may still point at Greed's proxy."
    say "WARNING: check System Settings > Network > Proxies, or run scripts/greed-restore.sh <port>"
  elif [ "$FORCE" -eq 1 ]; then
    say "restore failed; continuing because of --force"
  else
    die "the helper could not restore everything, so nothing was removed. Run scripts/greed-restore.sh, or pass --force"
  fi
else
  say "warning: $HELPER is missing; skipping the restore step"
fi

# 2. Stop the daemon (a failure just means it was not loaded).
if [ "$DRY" -eq 1 ]; then
  run /bin/launchctl bootout "system/$LABEL"
else
  /bin/launchctl bootout "system/$LABEL" >/dev/null 2>&1 || say "daemon was not loaded"
fi

# 3. Remove every installed file.
remove_file "$DAEMON_PLIST"
remove_file "$HELPER"
remove_file "$TUN"
remove_file "$SUPPORT_DIR/helper.plist"
remove_file "$SUPPORT_DIR/journal.plist"
remove_file "$SUPPORT_DIR/journal.plist.tmp"
# Journals the helper set aside as unreadable, and the ones it later marked as checked, each possibly with a counter.
for aside in "$SUPPORT_DIR"/journal.plist.unreadable* "$SUPPORT_DIR"/journal.plist.reviewed*; do
  if [ -e "$aside" ] || [ -L "$aside" ]; then remove_file "$aside"; fi
done
remove_file "$SUPPORT_DIR/last-restore.json"
remove_file "$SOCKET"
remove_file "$LOG_FILE"
if [ -d "$SUPPORT_DIR" ]; then
  # rmdir only succeeds when the directory is empty, which is what we want.
  if [ "$DRY" -eq 1 ]; then
    run /bin/rmdir "$SUPPORT_DIR"
  else
    /bin/rmdir "$SUPPORT_DIR" 2>/dev/null || say "left $SUPPORT_DIR in place: it holds files Greed did not create"
  fi
fi

say "done"
