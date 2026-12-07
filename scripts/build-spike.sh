#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Build CVA6's vendored Spike, which the Verilator TestHarness links against for
# step-and-compare. Wraps verif/regress/install-spike.sh with the environment it needs, and
# scopes that environment to THIS build.
#
# The flags are scoped here rather than set in the devShell because a shell-wide CXXFLAGS
# contaminates every C++ build in the shell. It did: the cstdint injection below once lived in
# flake.nix and broke the Verilator model build, whose precompiled header cannot tolerate an
# extra -include ahead of it. The failure read "Variane_testharness__pch.h.fast: No such file or
# directory", which points nowhere near its cause.
#
# BOOST_INSTALL_DIR and VERILATOR_INSTALL_DIR do come from the devShell: only Spike's build reads
# them, so they are inert elsewhere, and install-spike.sh and install-verilator.sh name them.

set -euo pipefail

CVA6="${CVA6_DIR:-}"
JOBS="$(nproc 2>/dev/null || echo 4)"
FORCE=no

usage() {
    cat <<USAGE
usage: $(basename "$0") --cva6 DIR [--jobs N] [--force]

  --cva6 DIR   the pinned CVA6 checkout (default: \$CVA6_DIR)
  --jobs N     parallel make jobs (default: $JOBS)
  --force      remove the vendored build trees first

Run inside \`nix develop\`, which supplies BOOST_INSTALL_DIR, BOOST_LIBDIR and
VERILATOR_INSTALL_DIR. Installs into \$CVA6/tools/spike, where cook.py looks for it.
USAGE
}

while [ $# -gt 0 ]; do
    case "$1" in
        --cva6)  CVA6="$2"; shift 2 ;;
        --jobs)  JOBS="$2"; shift 2 ;;
        --force) FORCE=yes; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$CVA6" ] || { echo "--cva6 is required" >&2; exit 2; }
[ -f "$CVA6/verif/regress/install-spike.sh" ] || { echo "$CVA6 is not a CVA6 checkout" >&2; exit 2; }
: "${BOOST_INSTALL_DIR:?run inside nix develop}"
: "${VERILATOR_INSTALL_DIR:?run inside nix develop}"

SRC="$CVA6/verif/core-v-verif/vendor/riscv/riscv-isa-sim"

if [ "$FORCE" = yes ]; then
    # Every build tree, not just the outer one. install-spike.sh skips configure when a
    # config.log exists, so a stale outer tree silently ignores a corrected environment -- and
    # the vendored yaml-cpp keeps its own build tree, invisible from the outer one, whose stale
    # CMake cache fails as "getcwd: cannot access parent directories".
    find "$SRC" -maxdepth 3 -type d -name build -exec rm -rf {} + 2>/dev/null || true
    find "$SRC" -name CMakeCache.txt -delete 2>/dev/null || true
    rm -rf "$CVA6/tools/spike"
fi

cd "$CVA6"
# Scoped to this build only; see the header.
export CXXFLAGS="-include cstdint"
export CFLAGS="-include stdint.h"
export NUM_JOBS="$JOBS"

# Not piped: `source x | tail` reports the pipeline's status, not the build's, which twice made a
# failed build look like a clean one here.
set +e
source verif/regress/install-spike.sh
rc=$?
set -e

if [ "$rc" -ne 0 ] || [ ! -x "$CVA6/tools/spike/bin/spike" ]; then
    echo "spike build failed (rc=$rc, binary $( [ -x "$CVA6/tools/spike/bin/spike" ] && echo present || echo absent ))" >&2
    exit 1
fi
echo "built: $("$CVA6/tools/spike/bin/spike" --help 2>&1 | head -1)"
