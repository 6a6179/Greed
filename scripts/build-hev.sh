#!/bin/bash
# Builds build/hev/greed-tun (arm64, macOS 15+) from the pinned hev-socks5-tunnel submodule.
# The submodule is only read: the build runs in a copy under build/hev/src, so the working tree stays clean.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh
require clang libtool lipo rsync make git

VENDOR=Vendor/hev-socks5-tunnel
OUTDIR=build/hev
WORK="$OUTDIR/src"
MIN_OS=15.0

# The commits this build was written against. A mismatch means the submodule moved or was never initialised.
PIN_ROOT=75dbc1e9ace6c70d3d1b94df7c283efe1de7effc
PINS=(
  "src/core b43fa857fb39c854da01d13bc55eded66b4f4a3b"
  "third-part/hev-task-system ded55c412b3951bc7decb5cb3b9135701e762998"
  "third-part/lwip 8115cd6150ab32500db3d4d8bd8ad7ec6648534c"
  "third-part/yaml 0c82efd10dc67b9e7f159d2c7f5d1dc3c1b5bc11"
)

[ -e "$VENDOR/.git" ] || die "$VENDOR is not checked out; run: git submodule update --init --recursive"
GOT="$(git -C "$VENDOR" rev-parse HEAD)"
[ "$GOT" = "$PIN_ROOT" ] || die "$VENDOR is at $GOT, expected $PIN_ROOT"
for entry in "${PINS[@]}"; do
  path="${entry%% *}"
  want="${entry##* }"
  have="$(git -C "$VENDOR/$path" rev-parse HEAD 2>/dev/null || true)"
  [ "$have" = "$want" ] || die "$VENDOR/$path is at '${have:-nothing}', expected $want; run: git submodule update --init --recursive"
done

rm -rf "$OUTDIR"
mkdir -p "$WORK"
# Only tracked files (the nested submodules included): a developer's own `make` inside the submodule leaves git-ignored
# objects in bin/, build/ and obj/, and with their preserved mtimes `make static` would treat them as up to date.
git -C "$VENDOR" ls-files --recurse-submodules -z | rsync -a --from0 --files-from=- "$VENDOR/" "$WORK/"

# /usr/bin/make is Xcode's GNU make 3.81 on every Mac and CI runner; a Homebrew make earlier on PATH would make the build differ.
MAKE=/usr/bin/make
ARCH_ARGS=(-arch arm64 "-mmacosx-version-min=$MIN_OS")
"$MAKE" -C "$WORK" static \
  CC=clang CFLAGS="${ARCH_ARGS[*]}" REV_ID="${PIN_ROOT:0:12}" \
  >"$OUTDIR/make.log" 2>&1 || { tail -40 "$OUTDIR/make.log" >&2; die "hev make static failed (full log: $OUTDIR/make.log)"; }

ARCHIVES=(
  "$WORK/bin/libhev-socks5-tunnel.a"
  "$WORK/third-part/yaml/bin/libyaml.a"
  "$WORK/third-part/lwip/bin/liblwip.a"
  "$WORK/third-part/hev-task-system/bin/libhev-task-system.a"
)
for a in "${ARCHIVES[@]}"; do [ -f "$a" ] || die "expected archive missing: $a"; done
libtool -static -o "$OUTDIR/libhev-socks5-tunnel.a" "${ARCHIVES[@]}" 2>"$OUTDIR/libtool.log" \
  || { cat "$OUTDIR/libtool.log" >&2; die "libtool failed"; }

clang "${ARCH_ARGS[@]}" -O2 -Wall -Wextra -Werror -I"$WORK/src" \
  -o "$OUTDIR/greed-tun" Mac/GreedTun/main.c "$OUTDIR/libhev-socks5-tunnel.a" -lpthread
strip -x "$OUTDIR/greed-tun"
# strip invalidates the linker's ad-hoc signature; arm64 macOS will not run an unsigned binary.
codesign --force --sign - "$OUTDIR/greed-tun"

[ "$(lipo -archs "$OUTDIR/greed-tun")" = "arm64" ] || die "greed-tun is not arm64-only"
# Only system libraries may be linked: anything else would be loaded by a root-spawned process.
EXTRA="$(otool -L "$OUTDIR/greed-tun" | tail -n +2 | awk '{print $1}' | grep -v -e '^/usr/lib/' -e '^/System/' || true)"
[ -z "$EXTRA" ] || die "greed-tun links non-system libraries: $EXTRA"

# Catches a build that dirtied the submodule (it must not: the build ran in a copy).
if [ -n "$(git -C "$VENDOR" status --porcelain)" ]; then die "$VENDOR is dirty after the build"; fi

ls -l "$OUTDIR/greed-tun"
