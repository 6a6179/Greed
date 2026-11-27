#!/bin/bash
# Prints the section of CHANGELOG.md for one version. That text becomes the body of the version's GitHub release.
# Usage: scripts/release-notes.sh 1.0.1   (a leading "v" is accepted, so a tag name works)
# Fails when the changelog has no section for the version, so a release cannot go out without one.
set -euo pipefail
cd "$(dirname "$0")/.."

version="${1:?usage: scripts/release-notes.sh <version>}"
version="${version#v}"

# Everything after the "## <version>" heading, up to the next "## " heading, without the blank lines at its start.
notes="$(awk -v want="## $version" '
  $0 == want { found = 1; next }
  found && /^## / { exit }
  found { print }
' CHANGELOG.md | sed -e '/./,$!d')"

if [ -z "$(printf '%s' "$notes" | tr -d '[:space:]')" ]; then
  echo "CHANGELOG.md has no section \"## $version\"" >&2
  exit 1
fi
printf '%s\n' "$notes"
