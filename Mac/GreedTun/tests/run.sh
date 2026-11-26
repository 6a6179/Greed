#!/bin/bash
# Compiles and runs the unprivileged engine harness against build/hev/greed-tun (build it with scripts/build-hev.sh).
set -euo pipefail
cd "$(dirname "$0")/../../.."
source scripts/lib.sh
require clang

ENGINE=build/hev/greed-tun
HARNESS=build/hev/engine-harness
[ -x "$ENGINE" ] || die "$ENGINE is missing; run scripts/build-hev.sh first"

clang -arch arm64 -mmacosx-version-min=15.0 -O1 -Wall -Wextra -Werror \
  -o "$HARNESS" Mac/GreedTun/tests/engine-harness.c -lpthread
"$HARNESS" "$ENGINE" Mac/GreedTun/engine-config.template.yml
