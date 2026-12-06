#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Build a bare-metal RISC-V toolchain in the same environment CVA6 uses, from a GCC source tree
# of our choosing. A faithful replication of the pinned CVA6 commit's
# util/toolchain-builder/{get,build}-toolchain.sh, so that a compiler built here is
# interchangeable with one CVA6's own CI would build -- which is the whole point: an A/B
# measurement is only about the compiler if everything else is identical (docs/methodology.md §1).
#
# What is replicated, and why each matters:
#
#   * The triple is riscv-none-elf -- NOT riscv64-none-elf. config.gcc maps `riscv-*` to xlen=32,
#     so this is a MULTILIB toolchain defaulting to rv32, with the rv64 multilibs reached by
#     -march on the command line. flows/config/compiler.yml agrees: TARGET_TOOLCHAIN is
#     "riscv-none-elf".
#   * No --with-arch / --with-abi. The arch comes from the target's isa.yml at compile time via
#     scripts/isa-profile.py, not baked into the compiler. Baking it in would defeat the multilib
#     and disagree with how cook.py invokes the compiler.
#   * Three stages in order: binutils, GCC, newlib. GCC is built with a plain `make` before newlib
#     exists, relying on configure setting inhibit_libc -- that is what upstream does, so that is
#     what we do.
#   * CFLAGS=-O2 for binutils and GCC; CFLAGS_FOR_TARGET for newlib exactly as upstream sets it.
#
# Run inside `nix develop .#gcc`: the system here has no gmp.h, so the pinned shell is not a
# formality.

set -euo pipefail

TARGET=riscv-none-elf
ROOT="${TOOLCHAIN_ROOT:-$HOME/cva6-toolchain}"
SRC_DIR="${SRC_DIR:-$ROOT/src}"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
INSTALL_DIR=""
JOBS="$(nproc 2>/dev/null || echo 4)"
STAGES="binutils gcc newlib"

usage() {
    cat <<USAGE
usage: $(basename "$0") --prefix DIR [options]

  --prefix DIR   install prefix; becomes TOOLS_PATH in compiler.yml (docs/methodology.md §1)
  --jobs N       parallel make jobs (default: $JOBS)
  --stages LIST  subset of "binutils gcc newlib" (default: all three, in that order)
  --src DIR      source root (default: \$SRC_DIR, else $ROOT/src)
  --build DIR    build root  (default: \$BUILD_DIR, else $ROOT/build)

Sources are expected already checked out, as CVA6's get-toolchain.sh leaves them:
  \$SRC_DIR/binutils-gdb   at binutils-2_41
  \$SRC_DIR/gcc            the tree under test
  \$SRC_DIR/newlib         at newlib-4.4.0

The two arms of an A/B are this same invocation with a different \$SRC_DIR/gcc and --prefix.
Build the baseline from the branch's own merge-base, not from a distribution compiler, or the
comparison carries a configuration difference as well as a patch.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) INSTALL_DIR="$2"; shift 2 ;;
        --jobs)   JOBS="$2"; shift 2 ;;
        --stages) STAGES="$2"; shift 2 ;;
        --src)    SRC_DIR="$2"; shift 2 ;;
        --build)  BUILD_DIR="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$INSTALL_DIR" ] || { echo "--prefix is required" >&2; exit 2; }

have() { [ -d "$SRC_DIR/$1" ] || { echo "missing source: $SRC_DIR/$1" >&2; exit 2; }; }

build_binutils() {
    have binutils-gdb
    mkdir -p "$BUILD_DIR/binutils-$TARGET"
    cd "$BUILD_DIR/binutils-$TARGET"
    # Upstream works around a binutils 2.40 bug needing gas/doc to exist; harmless on 2.41.
    [ -d gas/doc ] || mkdir -p gas/doc
    [ -f Makefile ] || CFLAGS="-O2" CXXFLAGS="-O2" \
        "$SRC_DIR/binutils-gdb/configure" \
            --target="$TARGET" --prefix="$INSTALL_DIR" \
            --disable-werror --disable-gdb --disable-nls \
            --disable-sim --disable-libdecnumber --disable-readline
    make -j"$JOBS"
    make install
}

build_gcc() {
    have gcc
    mkdir -p "$BUILD_DIR/gcc"
    cd "$BUILD_DIR/gcc"
    [ -f Makefile ] || CFLAGS="-O2" CXXFLAGS="-O2" \
        "$SRC_DIR/gcc/configure" \
            --prefix="$INSTALL_DIR" --target="$TARGET" \
            --enable-languages=c \
            --disable-libssp --disable-libgomp --disable-libmudflap
    make -j"$JOBS"
    make install
}

build_newlib() {
    have newlib
    PATH="$INSTALL_DIR/bin:$PATH"
    mkdir -p "$BUILD_DIR/newlib-$TARGET"
    cd "$BUILD_DIR/newlib-$TARGET"
    [ -f Makefile ] || CFLAGS_FOR_TARGET="-O2 -mcmodel=medany -Wno-unused-command-line-argument -Wno-implicit-function-declaration -Wno-int-conversion" \
        "$SRC_DIR/newlib/configure" \
            --target="$TARGET" --prefix="$INSTALL_DIR" \
            --enable-multilib \
            --enable-newlib-io-long-double --enable-newlib-io-long-long \
            --enable-newlib-io-c99-formats --enable-newlib-register-fini
    make -j"$JOBS"
    make install
}

echo "target   $TARGET   (multilib, rv32 default; rv64 via -march)"
echo "src      $SRC_DIR"
echo "build    $BUILD_DIR"
echo "prefix   $INSTALL_DIR"
echo "jobs     $JOBS"
echo "stages   $STAGES"
[ -d "$SRC_DIR/gcc" ] && echo "gcc      BASE-VER $(cat "$SRC_DIR/gcc/gcc/BASE-VER" 2>/dev/null), $(git -C "$SRC_DIR/gcc" rev-parse --short HEAD 2>/dev/null || echo 'not a git tree')"
echo

mkdir -p "$BUILD_DIR" "$INSTALL_DIR"
for stage in $STAGES; do
    echo "### $stage"
    case "$stage" in
        binutils) build_binutils ;;
        gcc)      build_gcc ;;
        newlib)   build_newlib ;;
        *) echo "unknown stage: $stage" >&2; exit 2 ;;
    esac
done

echo
echo "built: $INSTALL_DIR/bin/$TARGET-gcc"
"$INSTALL_DIR/bin/$TARGET-gcc" --version | head -1 || true
echo
echo "register in \$CONFIG_DIR/compiler.yml as TOOLS_PATH (docs/methodology.md §1):"
echo "  TOOLS_PATH: \"$INSTALL_DIR\""
echo "  GCC: \"$TARGET-gcc\"   OBJDUMP: \"$TARGET-objdump\"   NM: \"$TARGET-nm\""
echo "  TARGET_TOOLCHAIN: \"$TARGET\""
