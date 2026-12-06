#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Build a riscv64-none-elf GCC from a source tree, configured for the pinned CVA6 target.
#
# The patched compiler is deliberately NOT built by overriding nixpkgs' gcc: trunk regularly
# fails a channel's patch set, and a harness that breaks whenever trunk moves is worse than no
# harness. This runs the ordinary out-of-tree configure/make that GCC developers run, inside the
# flake's pinned build environment (`nix develop .#gcc`).
#
# --with-arch and --with-abi come from scripts/isa-profile.py, which reads them from the pinned
# CVA6 checkout's isa.yml -- so the compiler's default arch is the target's own profile and
# cannot drift from the ISS's (docs/isa-profile.md).
#
# *** NOT YET RUN. *** Like everything else in this repository at this commit, this is read from
# the documented flow rather than from a transcript. See README.md, "State".

set -euo pipefail

TARGET=riscv64-none-elf
SRC=""
PREFIX=""
JOBS="$(nproc 2>/dev/null || echo 4)"
LANGUAGES=c,c++
CVA6_ARGS=()

usage() {
    cat <<USAGE
usage: $(basename "$0") --src DIR --prefix DIR [options]

  --src DIR       GCC source tree (the fork's checkout, or an upstream clone for the baseline)
  --prefix DIR    install prefix; becomes TOOLS_PATH in compiler.yml (docs/methodology.md §1)
  --jobs N        parallel make jobs (default: $JOBS)
  --target T      default: $TARGET
  --languages L   default: $LANGUAGES
  --cva6 DIR      CVA6 checkout, passed through to scripts/isa-profile.py
  --target-config T  CVA6 target, passed through (default: the script's own default)

The two arms of an A/B are the same invocation with a different --src and --prefix. Build the
baseline from an unmodified clone at the base commit recorded in docs/pins.md, not from a
distribution compiler, or the comparison carries a configuration difference as well as a patch.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --src)            SRC="$2"; shift 2 ;;
        --prefix)         PREFIX="$2"; shift 2 ;;
        --jobs)           JOBS="$2"; shift 2 ;;
        --target)         TARGET="$2"; shift 2 ;;
        --languages)      LANGUAGES="$2"; shift 2 ;;
        --cva6)           CVA6_ARGS+=(--cva6 "$2"); shift 2 ;;
        --target-config)  CVA6_ARGS+=(--target "$2"); shift 2 ;;
        -h|--help)        usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

[ -n "$SRC" ]    || { echo "--src is required" >&2; exit 2; }
[ -n "$PREFIX" ] || { echo "--prefix is required" >&2; exit 2; }
[ -f "$SRC/gcc/BASE-VER" ] || { echo "$SRC is not a GCC source tree (no gcc/BASE-VER)" >&2; exit 2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARCH="$("$HERE/isa-profile.py" "${CVA6_ARGS[@]+"${CVA6_ARGS[@]}"}" --march)"
ABI="$("$HERE/isa-profile.py" "${CVA6_ARGS[@]+"${CVA6_ARGS[@]}"}" --mabi)"
VER="$(cat "$SRC/gcc/BASE-VER")"
REV="$(git -C "$SRC" rev-parse --short HEAD 2>/dev/null || echo 'not a git tree')"

# Out-of-tree, and never inside $SRC: an in-tree build makes the source unusable as the other
# arm's baseline. Beside the prefix rather than under /tmp, which is tmpfs on many machines and
# a GCC build is several gigabytes.
BUILD="${GCC_BUILD_DIR:-${PREFIX%/}.build}"

cat <<INFO
source   $SRC  (BASE-VER $VER, $REV)
target   $TARGET
arch     $ARCH
abi      $ABI
prefix   $PREFIX
build    $BUILD
jobs     $JOBS
INFO

mkdir -p "$BUILD" "$PREFIX"
cd "$BUILD"

# --without-headers / --with-newlib: a freestanding compiler. The benchmarks link against the
# target's own link.ld, so a full sysroot is not needed to produce an ELF the ISS and the RTL
# will run. If a benchmark turns out to need a hosted libc, this is the line that changes.
"$SRC/configure" \
    --target="$TARGET" \
    --prefix="$PREFIX" \
    --with-arch="$ARCH" \
    --with-abi="$ABI" \
    --enable-languages="$LANGUAGES" \
    --disable-nls \
    --disable-shared \
    --disable-threads \
    --disable-libssp \
    --disable-libgomp \
    --disable-libquadmath \
    --disable-libatomic \
    --without-headers \
    --with-newlib \
    --with-system-zlib

make -j"$JOBS" all-gcc
make install-gcc

echo
echo "built: $PREFIX/bin/$TARGET-gcc"
"$PREFIX/bin/$TARGET-gcc" --version | head -1
echo
echo "register this in \$CONFIG_DIR/compiler.yml as TOOLS_PATH (docs/methodology.md §1)."
