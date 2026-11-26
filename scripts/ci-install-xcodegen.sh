#!/bin/bash
# Installs the pinned XcodeGen release on a CI runner (Homebrew would drift to whatever is newest).
# The SHA-256 is the digest GitHub itself publishes for the release asset (`gh api
# repos/yonaskolb/XcodeGen/releases/tags/$VERSION --jq '.assets[] | .name, .digest'`). Bump both together,
# and keep project.yml's minimumXcodeGenVersion <= VERSION.
set -euo pipefail

VERSION=2.46.0
SHA256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806

: "${RUNNER_TEMP:?this script is for GitHub Actions runners}"
: "${GITHUB_PATH:?this script is for GitHub Actions runners}"

ZIP="$RUNNER_TEMP/xcodegen-$VERSION.zip"
DEST="$RUNNER_TEMP/xcodegen-$VERSION"

curl -fsSL --retry 3 -o "$ZIP" "https://github.com/yonaskolb/XcodeGen/releases/download/$VERSION/xcodegen.zip"
echo "$SHA256  $ZIP" | shasum -a 256 -c -

rm -rf "$DEST"
mkdir -p "$DEST"
unzip -q "$ZIP" -d "$DEST"

# The binary finds its setting presets relative to itself, so put its own directory on PATH
# instead of copying it elsewhere.
BIN="$(find "$DEST" -type f -name xcodegen -perm -u+x -print -quit)"
[ -n "$BIN" ] || { echo "xcodegen binary not found in the release archive" >&2; exit 1; }
echo "$(dirname "$BIN")" >> "$GITHUB_PATH"

REPORTED="$("$BIN" --version)"
echo "$REPORTED"
case "$REPORTED" in
  *"$VERSION"*) ;;
  *) echo "expected XcodeGen $VERSION" >&2; exit 1 ;;
esac
