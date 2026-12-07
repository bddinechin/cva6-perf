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
#   * FOUR stages, not upstream's three. Upstream does binutils -> gcc (`make all`) -> newlib,
#     which only works if $INSTALL_DIR already holds a libc: libgcc's configure compiles a
#     conftest that includes <stdio.h>, and without newlib installed it fails with
#     `cannot compute suffix of object files`. Their README sets INSTALL_DIR=$RISCV, a prefix that
#     in practice already has a toolchain in it, which is why the bug is latent. Into a clean
#     prefix it is not. So the sequence here is the canonical newlib cross bootstrap:
#         binutils -> gcc-stage1 (all-gcc) -> newlib -> gcc (all, now libgcc can see headers)
#     This changes the ORDER, not the CONFIGURATION: same triple, same configure options, same
#     multilibs, so nothing that affects code generation differs from upstream's compiler. Adding
#     --with-newlib --without-headers would also fix it in one pass, but that would deviate from
#     CVA6's configure options, which is the thing worth keeping verbatim.
#   * CFLAGS=-O2 for binutils and GCC; CFLAGS_FOR_TARGET for newlib exactly as upstream sets it.
#
# Run inside `nix develop .#gcc`: the system here has no gmp.h, so the pinned shell is not a
# formality.

set -euo pipefail

TARGET=riscv-none-elf

# The source pins. Nix pins the HOST tools (see flake.nix); these pin the TARGET toolchain's
# sources, because nixpkgs has no bare riscv-none-elf multilib crossSystem -- it offers
# riscv32/riscv64{,-embedded,-musl}, all different triples -- and because the versions have to be
# CVA6's. ci/check-pins.py asserts these agree with docs/pins.md.
BINUTILS_COMMIT=binutils-2_46   # CVA6 pins 2_41, which cannot assemble what GCC 17 emits
NEWLIB_COMMIT=newlib-4.4.0      # CVA6's pin, unchanged
BINUTILS_REPO=https://sourceware.org/git/binutils-gdb.git
NEWLIB_REPO=https://sourceware.org/git/newlib-cygwin.git

ROOT="${TOOLCHAIN_ROOT:-$HOME/cva6-toolchain}"
# GCC lives in this repository as the `gcc/' submodule, so its pin is a git object rather than a
# line of prose. binutils and newlib stay as separate clones at the tags above: they are
# unmodified upstream, a tag already names a commit exactly, and submodules for them would add
# some 650 MB to every clone of the record for no extra precision.
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="${SRC_DIR:-$ROOT/src}"
BUILD_DIR="${BUILD_DIR:-$ROOT/build}"
INSTALL_DIR=""
JOBS="$(nproc 2>/dev/null || echo 4)"
STAGES="binutils gcc-stage1 newlib gcc"

usage() {
    cat <<USAGE
usage: $(basename "$0") --prefix DIR [options]

  --prefix DIR   install prefix; becomes TOOLS_PATH in compiler.yml (docs/methodology.md §1)
  --jobs N       parallel make jobs (default: $JOBS)
  --stages LIST  subset of "binutils gcc-stage1 newlib gcc" (default: all four, in that order)
  --src DIR      source root (default: \$SRC_DIR, else $ROOT/src)
  --build DIR    build root  (default: \$BUILD_DIR, else $ROOT/build)

Sources are expected already checked out, as CVA6's get-toolchain.sh leaves them:
  ./gcc                   the submodule, the tree under test
  \$SRC_DIR/binutils-gdb   at $BINUTILS_COMMIT
  \$SRC_DIR/newlib         at $NEWLIB_COMMIT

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

# Build directories are keyed by the install prefix, not just by target. Each stage reuses an
# existing Makefile rather than reconfiguring, so sharing a build tree between two prefixes would
# silently install BOTH arms of an A/B to whichever prefix configured first -- two measurements of
# one compiler, looking exactly like a real comparison. Found by doing it accidentally.
ARM="$(basename "${INSTALL_DIR%/}")"
BUILD_DIR="$BUILD_DIR/$ARM"

# GCC comes from the submodule; binutils and newlib from $SRC_DIR.
gcc_src() {
    if [ -d "$REPO_DIR/gcc/gcc" ]; then echo "$REPO_DIR/gcc"
    elif [ -d "$SRC_DIR/gcc/gcc" ]; then echo "$SRC_DIR/gcc"
    else
        echo "no GCC source. Run: git submodule update --init --depth 1 gcc" >&2
        exit 2
    fi
}

have() { [ -d "$SRC_DIR/$1" ] || { echo "missing source: $SRC_DIR/$1" >&2; exit 2; }; }

# Belt and braces over the build-dir keying above: a reused Makefile must name this prefix.
check_prefix() {
    [ -f Makefile ] || return 0
    if ! grep -qE "^prefix[[:space:]]*=[[:space:]]*$INSTALL_DIR/?\$" Makefile 2>/dev/null; then
        echo "$(pwd)/Makefile was configured for a different prefix than $INSTALL_DIR" >&2
        echo "  remove that build directory, or pass the prefix it was configured with" >&2
        exit 2
    fi
}

# Assert a checkout is at its pin. A toolchain quietly built from the wrong binutils is how the
# zca failure stayed invisible in CVA6's own config for as long as it did.
at_pin() {
    local dir="$SRC_DIR/$1" want="$2" got
    got="$(git -C "$dir" describe --tags --exact-match 2>/dev/null || git -C "$dir" rev-parse --short HEAD 2>/dev/null)"
    if [ "$got" != "$want" ]; then
        echo "$1 is at '$got' but the pin is '$want'" >&2
        echo "  git -C $dir fetch --depth 1 origin tag $want && git -C $dir checkout $want" >&2
        exit 2
    fi
    echo "  $1 at $got"
}

build_binutils() {
    have binutils-gdb
    at_pin binutils-gdb "$BINUTILS_COMMIT"
    mkdir -p "$BUILD_DIR/binutils-$TARGET"
    cd "$BUILD_DIR/binutils-$TARGET"
    check_prefix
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

gcc_configure() {
    GCC_SRC="$(gcc_src)"
    mkdir -p "$BUILD_DIR/gcc"
    cd "$BUILD_DIR/gcc"
    check_prefix
    # CVA6's GCC_CONFIGURE_OPTS, verbatim. Do not add --with-arch/--with-abi (see the header),
    # and do not add --without-headers: the ordering below makes it unnecessary.
    [ -f Makefile ] || CFLAGS="-O2" CXXFLAGS="-O2" \
        "$GCC_SRC/configure" \
            --prefix="$INSTALL_DIR" --target="$TARGET" \
            --enable-languages=c \
            --disable-libssp --disable-libgomp --disable-libmudflap
}

# Stage 1: the compiler only. newlib needs it, and it needs no libc to build.
build_gcc_stage1() {
    gcc_configure
    make -j"$JOBS" all-gcc
    make install-gcc
}

# Final: everything else, libgcc included, now that newlib's headers are installed.
build_gcc() {
    gcc_configure
    make -j"$JOBS"
    make install
}

build_newlib() {
    have newlib
    at_pin newlib "$NEWLIB_COMMIT"
    PATH="$INSTALL_DIR/bin:$PATH"
    mkdir -p "$BUILD_DIR/newlib-$TARGET"
    cd "$BUILD_DIR/newlib-$TARGET"
    check_prefix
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
G="$(gcc_src 2>/dev/null)"; [ -n "$G" ] && echo "gcc      $G: BASE-VER $(cat "$G/gcc/BASE-VER" 2>/dev/null), $(git -C "$G" rev-parse --short HEAD 2>/dev/null || echo 'not a git tree')"
echo

mkdir -p "$BUILD_DIR" "$INSTALL_DIR"
for stage in $STAGES; do
    echo "### $stage"
    case "$stage" in
        binutils)   build_binutils ;;
        gcc-stage1) build_gcc_stage1 ;;
        newlib)     build_newlib ;;
        gcc)        build_gcc ;;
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
