#!/bin/bash
# Runs the package tests over and over to catch a failure that shows up once in many runs, and prints what each
# round with something to read had to say. The two load tests are left out: they only add time.
# Usage: scripts/hunt-tests.sh [rounds]   (default 8; ROUNDS in the environment works too)
# Logs go to build/hunt/round-N.log. A round with something to read is a finding, not a failure of the hunt, so the
# exit status is 0 whenever the rounds ran; on GitHub the count also goes to the job summary.
set -u
cd "$(dirname "$0")/.."

rounds="${1:-${ROUNDS:-8}}"
case "$rounds" in
  ''|*[!0-9]*) echo "rounds must be a number, got '$rounds'" >&2; exit 2 ;;
esac

load_tests='fiveHundredConcurrentSessions|streamsLargeTransfersBothWaysWithMatchingSHA256'
mkdir -p build/hunt
caught=0
for round in $(seq 1 "$rounds"); do
  log="build/hunt/round-$round.log"
  swift test --package-path Packages/GreedKit --skip "$load_tests" > "$log" 2>&1
  status=$?
  notes=$(grep -c '^note: ' "$log")
  summary=$(grep -E 'Test run with' "$log" | tail -1)
  echo "round $round: exit $status, $notes notes, ${summary:-no summary}"
  if [ "$status" -ne 0 ] || [ "$notes" -gt 0 ]; then
    caught=$((caught + 1))
    grep -E '^note: |✘|↳' "$log" | grep -v 'Testing Library Version\|Target Platform' | head -120
  fi
done
echo "$caught of $rounds rounds had something to read"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "$caught of $rounds rounds had something to read" >> "$GITHUB_STEP_SUMMARY"
fi
