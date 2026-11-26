# shellcheck shell=bash
# Sourced by the other scripts; the caller has already cd'd to the repo root and set -euo pipefail.
# Must stay bash 3.2 compatible (macOS /bin/bash).

# `git describe` fails on a repo without tags, which would kill a sourcing script under `set -e`.
if [ -z "${GREED_VERSION:-}" ]; then
  GREED_VERSION="$(git describe --tags --match 'v[0-9]*' --abbrev=0 2>/dev/null || true)"
  GREED_VERSION="${GREED_VERSION#v}"
  # A pre-release suffix (1.2.0-rc1) is not valid in CFBundleShortVersionString.
  GREED_VERSION="${GREED_VERSION%%-*}"
fi
: "${GREED_VERSION:=0.0.0}"

if [ -z "${GREED_BUILD:-}" ]; then
  GREED_BUILD="$(git rev-list --count HEAD 2>/dev/null || true)"
fi
: "${GREED_BUILD:=1}"

if [ -z "${GREED_SHA:-}" ]; then
  GREED_SHA="$(git rev-parse --short=12 HEAD 2>/dev/null || true)"
fi
: "${GREED_SHA:=unknown}"

export GREED_VERSION GREED_BUILD GREED_SHA

# Override-able so parallel experiments do not share derived data; the default is what CI and `make` use.
# shellcheck disable=SC2034  # both are read by the scripts that source this file
DD="${GREED_DD:-build/DerivedData}"
# shellcheck disable=SC2034
OUT=build/out

die() { echo "error: $*" >&2; exit 1; }

require() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"
  done
}

# xcodebuild with the noise cut down; pipefail keeps xcodebuild's exit status.
xcb() {
  if command -v xcbeautify >/dev/null 2>&1; then
    xcodebuild "$@" | xcbeautify --quiet
  else
    xcodebuild -quiet "$@"
  fi
}

# Print one key of an Info.plist (binary or XML) to stdout; fails if the key is absent.
plist_get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }
