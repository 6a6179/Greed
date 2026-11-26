#!/bin/sh
# Installs the Greed root helper (greedd) as a launchd daemon.
#
#   install-helper.sh [--dry-run] [--sha256 greedd=<hex>] [--sha256 greed-tun=<hex>] <srcdir> <uid>
#
# <srcdir> holds `greedd` and `greed-tun` (the app's Contents/Helpers). <uid> is the one user allowed to talk to the
# helper: launchd enforces it on the socket and the helper checks it again with getpeereid(). That uid is the security
# boundary (an ad-hoc signature has no identity to pin), so install for yourself, not for someone else.
#
# <srcdir> is usually writable by the user, and root must not run what a user process could have swapped. So the app
# passes the SHA-256 of each binary (compiled into the app at build time) and this script checks it against the root-owned
# staged COPY, before it executes anything from it. The app also passes this script's own text to `/bin/sh -c`, rather
# than a path inside the bundle. Without --sha256 (a manual run from Terminal) the script warns that nothing is pinned.
#
# Run it as root: from the app via osascript with every argument passed through `quoted form of`, or from Terminal with
# sudo. It is /bin/sh clean (macOS /bin/sh is bash 3.2 in POSIX mode). --dry-run prints every action instead of doing it
# and needs no privileges.
set -eu

LABEL="app.greed.helper"
TOOLS_DIR="/Library/PrivilegedHelperTools"
HELPER_DST="$TOOLS_DIR/app.greed.greedd"
TUN_DST="$TOOLS_DIR/app.greed.greed-tun"
DAEMON_PLIST="/Library/LaunchDaemons/$LABEL.plist"
SUPPORT_DIR="/Library/Application Support/Greed"
CONFIG_PLIST="$SUPPORT_DIR/helper.plist"
SOCKET="/var/run/$LABEL.sock"
LOG_FILE="/var/log/$LABEL.log"

DRY=0
STAGE=""
PIN_GREEDD=""
PIN_GREED_TUN=""

die() { echo "install-helper: error: $*" >&2; exit 1; }
say() { echo "install-helper: $*"; }

usage() {
  echo "usage: install-helper.sh [--dry-run] [--sha256 greedd=<hex>] [--sha256 greed-tun=<hex>] <absolute srcdir> <uid>" >&2
  exit 64
}

cleanup() {
  if [ -n "$STAGE" ] && [ -d "$STAGE" ]; then rm -rf "$STAGE"; fi
}
trap cleanup EXIT

# Runs a command, or only prints it with --dry-run. Arguments stay separate: nothing is re-parsed by a shell.
run() {
  if [ "$DRY" -eq 1 ]; then
    printf '[dry-run] would run:'
    for a in "$@"; do printf ' %s' "$a"; done
    printf '\n'
  else
    "$@"
  fi
}

# Same, but a failure is tolerated (bootout of a daemon that is not loaded, for instance).
run_ignoring_failure() {
  if [ "$DRY" -eq 1 ]; then
    run "$@"
  else
    "$@" || say "ignored a failure of: $*"
  fi
}

sha256_of() {
  /usr/bin/shasum -a 256 "$1" | /usr/bin/cut -d ' ' -f 1
}

# Compares the file's digest with the pin. Fails closed: an unreadable file or an empty digest is a mismatch.
verify_pin() {
  # verify_pin <file> <expected hex> <label>
  _got="$(sha256_of "$1" 2>/dev/null || true)"
  [ -n "$_got" ] && [ "$_got" = "$2" ] || die "$3 does not match the hash this copy of Greed was built with (expected $2, got ${_got:-nothing}); refusing to install"
}

set_pin() {
  # set_pin <name>=<64 lowercase hex digits>
  _hex="${1#*=}"
  case "$_hex" in
    '' | *[!0-9a-f]*) die "--sha256 wants a lowercase hex digest" ;;
  esac
  [ "${#_hex}" -eq 64 ] || die "--sha256 wants a 64-character digest"
  case "$1" in
    greedd=*) PIN_GREEDD="$_hex" ;;
    greed-tun=*) PIN_GREED_TUN="$_hex" ;;
    *) usage ;;
  esac
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --sha256) [ "$#" -ge 2 ] || usage; set_pin "$2"; shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
[ "$#" -eq 2 ] || usage
if [ -n "$PIN_GREEDD" ] && [ -z "$PIN_GREED_TUN" ]; then die "give a --sha256 pin for both greedd and greed-tun, or for neither"; fi
if [ -z "$PIN_GREEDD" ] && [ -n "$PIN_GREED_TUN" ]; then die "give a --sha256 pin for both greedd and greed-tun, or for neither"; fi
SRC_DIR="$1"
TARGET_UID="$2"

# --- validate ---------------------------------------------------------------------------------------------------

case "$TARGET_UID" in
  '' | *[!0-9]*) die "uid must be a number" ;;
esac
[ "${#TARGET_UID}" -le 10 ] || die "uid is too long"
[ "$TARGET_UID" -ne 0 ] || die "uid 0 is not allowed: the helper is for a normal user"
id -nu "$TARGET_UID" >/dev/null 2>&1 || die "no user with uid $TARGET_UID"

case "$SRC_DIR" in
  /*) ;;
  *) die "srcdir must be an absolute path" ;;
esac
[ -d "$SRC_DIR" ] || die "$SRC_DIR is not a directory"
[ ! -L "$SRC_DIR" ] || die "$SRC_DIR is a symlink; refusing"
for name in greedd greed-tun; do
  f="$SRC_DIR/$name"
  [ -e "$f" ] || die "missing $f"
  [ ! -L "$f" ] || die "$f is a symlink; refusing"
  [ -f "$f" ] || die "$f is not a regular file"
  [ -x "$f" ] || die "$f is not executable"
done

if [ "$DRY" -eq 0 ]; then
  [ "$(id -u)" -eq 0 ] || die "run as root (sudo), or use --dry-run"
else
  say "dry run: nothing will be changed"
fi

# --- stage: copy into a root-owned directory, then verify the copy -----------------------------------------------------

# /Library/PrivilegedHelperTools is shared with other vendors' root helpers and is normally 1755 (sticky). An existing
# directory is left exactly as it is, and refused only if it could let a non-root user plant files; only a missing one is
# created, with the standard mode.
tools_dir_ok() {
  [ "$(/usr/bin/stat -f %u "$TOOLS_DIR")" = "0" ] || return 1
  _perms="$(/usr/bin/stat -f %Sp "$TOOLS_DIR")"
  case "$_perms" in
    ?????w???? | ????????w?) return 1 ;;
  esac
  return 0
}

if [ -d "$TOOLS_DIR" ]; then
  [ ! -L "$TOOLS_DIR" ] || die "$TOOLS_DIR is a symlink; refusing"
  tools_dir_ok || die "$TOOLS_DIR is not owned by root or is writable by group or others; refusing to install into it"
fi

if [ "$DRY" -eq 1 ]; then
  STAGE="$TOOLS_DIR/.greed-stage.XXXXXX"
  say "would create a root-owned 0700 staging directory $STAGE"
  if [ ! -d "$TOOLS_DIR" ]; then say "would first create $TOOLS_DIR (root:wheel, 1755)"; fi
else
  if [ ! -d "$TOOLS_DIR" ]; then
    mkdir -p "$TOOLS_DIR"
    chown root:wheel "$TOOLS_DIR"
    chmod 1755 "$TOOLS_DIR"
  fi
  STAGE="$(mktemp -d "$TOOLS_DIR/.greed-stage.XXXXXX")"
  chmod 700 "$STAGE"
fi

# ditto copies the file, and the flags drop resource forks, extended attributes (quarantine included) and ACLs.
run /usr/bin/ditto --norsrc --noextattr --noqtn --noacl "$SRC_DIR/greedd" "$STAGE/greedd"
run /usr/bin/ditto --norsrc --noextattr --noqtn --noacl "$SRC_DIR/greed-tun" "$STAGE/greed-tun"
if [ -z "$PIN_GREEDD" ] || [ -z "$PIN_GREED_TUN" ]; then
  say "warning: no --sha256 pins given, so nothing ties these binaries to a build you trust. Only continue if you built them yourself."
fi
for name in greedd greed-tun; do
  # A backstop that cannot fire today: ditto copies the target of a symlink as a regular file, so a swapped source never
  # lands here as a link. What keeps chown and chmod safe is that the stage is a root-only 0700 directory nobody else can
  # write into. This stays in case the copy step ever changes to one that preserves links.
  if [ "$DRY" -eq 0 ]; then
    [ ! -L "$STAGE/$name" ] || die "staged $name is a symlink; refusing"
    [ -f "$STAGE/$name" ] || die "staged $name is not a regular file; refusing"
  fi
  run /usr/sbin/chown root:wheel "$STAGE/$name"
  run /bin/chmod 755 "$STAGE/$name"
  run /usr/bin/xattr -c "$STAGE/$name"
  case "$name" in
    greedd) PIN="$PIN_GREEDD" ;;
    *) PIN="$PIN_GREED_TUN" ;;
  esac
  # The staged copy is root-owned in a 0700 directory, so what is hashed here is what will run. Nothing has been
  # executed yet: not even `codesign`, and not `greedd --version`.
  if [ -n "$PIN" ]; then
    if [ "$DRY" -eq 1 ]; then
      if [ "$(sha256_of "$SRC_DIR/$name" 2>/dev/null || true)" = "$PIN" ]; then
        say "source $name matches its pinned hash (a real run checks the staged copy)"
      else
        say "warning: source $name does NOT match its pinned hash; a real run would refuse"
      fi
    else
      verify_pin "$STAGE/$name" "$PIN" "$name"
    fi
  fi
  # Apple Silicon will not run an unsigned binary; catching it here is kinder than a daemon that never starts.
  if [ "$DRY" -eq 1 ]; then
    if /usr/bin/codesign --verify --strict "$SRC_DIR/$name" 2>/dev/null; then
      say "source $name has a valid signature"
    else
      say "warning: source $name does not verify with codesign"
    fi
  else
    /usr/bin/codesign --verify --strict "$STAGE/$name" || die "$name does not have a valid code signature"
  fi
done

if [ "$DRY" -eq 1 ]; then
  say "would read the helper version from: $STAGE/greedd --version"
  VERSION="(whatever greedd --version prints)"
else
  VERSION="$("$STAGE/greedd" --version)"
  case "$VERSION" in
    '' | *[!0-9.]*) die "greedd reported an unusable version" ;;
  esac
fi

# --- config files, written to root-owned temp files first ---------------------------------------------------------

CONFIG_TMP="$STAGE/helper.plist"
DAEMON_TMP="$STAGE/daemon.plist"

write_file() {
  # write_file <destination> reads the content on stdin; in a dry run it shows the content instead.
  if [ "$DRY" -eq 1 ]; then
    echo "[dry-run] would write $1 with:"
    sed 's/^/    | /'
  else
    cat > "$1"
  fi
}

write_file "$CONFIG_TMP" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AllowedUID</key>
	<integer>$TARGET_UID</integer>
	<key>InstalledVersion</key>
	<string>$VERSION</string>
</dict>
</plist>
PLIST

# SockPathMode is 0600 written in decimal, because property lists cannot hold octal.
write_file "$DAEMON_TMP" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$LABEL</string>
	<key>ProgramArguments</key>
	<array>
		<string>$HELPER_DST</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>Sockets</key>
	<dict>
		<key>Listeners</key>
		<dict>
			<key>SockPathName</key>
			<string>$SOCKET</string>
			<key>SockPathMode</key>
			<integer>384</integer>
			<key>SockPathOwner</key>
			<integer>$TARGET_UID</integer>
		</dict>
	</dict>
	<key>StandardErrorPath</key>
	<string>$LOG_FILE</string>
</dict>
</plist>
PLIST

if [ "$DRY" -eq 0 ]; then
  /usr/bin/plutil -lint "$CONFIG_TMP" >/dev/null || die "generated helper.plist is not valid"
  /usr/bin/plutil -lint "$DAEMON_TMP" >/dev/null || die "generated daemon plist is not valid"
fi
run /usr/sbin/chown root:wheel "$CONFIG_TMP" "$DAEMON_TMP"
run /bin/chmod 644 "$CONFIG_TMP" "$DAEMON_TMP"

# --- install ----------------------------------------------------------------------------------------------------

# Stop any running copy first. Its SIGTERM handler restores whatever it had changed.
run_ignoring_failure /bin/launchctl bootout "system/$LABEL"

if [ "$DRY" -eq 0 ]; then
  [ -d "$SUPPORT_DIR" ] || mkdir -p "$SUPPORT_DIR"
else
  say "would create $SUPPORT_DIR if missing"
fi
run /usr/sbin/chown root:wheel "$SUPPORT_DIR"
run /bin/chmod 755 "$SUPPORT_DIR"

# Renames within one volume are atomic, so a half-copied binary is never what launchd starts.
run /bin/mv -f "$STAGE/greedd" "$HELPER_DST"
run /bin/mv -f "$STAGE/greed-tun" "$TUN_DST"
run /bin/mv -f "$CONFIG_TMP" "$CONFIG_PLIST"
run /bin/mv -f "$DAEMON_TMP" "$DAEMON_PLIST"

run_ignoring_failure /bin/launchctl enable "system/$LABEL"
run /bin/launchctl bootstrap system "$DAEMON_PLIST"

if [ "$DRY" -eq 1 ]; then
  say "dry run complete: $HELPER_DST, $TUN_DST, $CONFIG_PLIST and $DAEMON_PLIST would be installed for uid $TARGET_UID"
  exit 0
fi

/bin/launchctl print "system/$LABEL" >/dev/null 2>&1 || die "launchd does not list $LABEL after bootstrap"
say "installed helper $VERSION for uid $TARGET_UID"
say "files: $HELPER_DST, $TUN_DST, $CONFIG_PLIST, $DAEMON_PLIST (socket $SOCKET appears when launchd starts it)"
