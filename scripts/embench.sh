#!/usr/bin/env bash
# Build and run Embench-IoT benchmarks against a CVA6 target, for comparing one compiler
# across RTL configurations.
#
# WHAT THIS IS NOT.  It does not produce an Embench score.  Embench's own build_all.py,
# its architecture configs and its reference-platform scoring are all bypassed, because
# none of them are needed for the question this repository asks: cycle counts for ONE
# fixed binary across several RTL builds.  The iteration counts are also reduced (see
# --divisor), so the figures are an **Embench-derived ratio at reduced iteration counts**,
# not an Embench score.  Say it that way in anything that leaves this repository.
#
# WHY REDUCED ITERATION COUNTS.  At Embench's own scale factors one benchmark exceeds the
# harness's cycle cap: crc32 at GLOBAL_SCALE_FACTOR=1 reached ~2.2M cycles and was still
# running, against rvfi_tracer.sv:54's default +time_out of 2,000,000.  Raising that means
# changing CVA6's recipe, i.e. modifying the pinned checkout, which docs/pins.md forbids.
# Dividing every LOCAL_SCALE_FACTOR by the same constant keeps the benchmarks comparable
# with each other and keeps the RTL comparison exact -- the iteration count cancels in a
# ratio between two runs of the same binary.
#
# HOW THE SCALE FACTOR IS REDUCED.  LOCAL_SCALE_FACTOR is #define'd unconditionally in each
# benchmark's source, so -D cannot override it: a later #define in the file wins.  Each
# source is therefore copied to a scratch tree and the #define rewritten there.  The
# upstream clone is never modified, and neither is the CVA6 checkout.
#
# WHAT IT NEEDS: $EMBENCH pointing at a clone of github.com/embench/embench-iot, $CVA6 and
# $CONFIG_DIR as in docs/reproducing.md, and a board shim directory (--board) holding the
# three empty hooks Embench's support/main.c calls.  scripts/embench-board/ is one.
#
# Usage:
#   scripts/embench.sh --tune openhw-cv64a6s --target profile_perf64_axi [options]
#     --tune T        -mtune value; also names the output, so two tunes do not collide
#     --target T      CVA6 target to build for and run on
#     --run-only      skip compilation, run ELFs already built for this tune
#     --build-only    compile but do not run
#     --divisor N     divide every LOCAL_SCALE_FACTOR by N (default 8, minimum result 1)
#     --bench "a b"   benchmark list (default: the five-benchmark pilot set)
#     --board DIR     board shim directory (default: scripts/embench-board)
#     --from-target T reuse ELFs compiled for target T instead of compiling here; the
#                     image is cmp-ed before each run so the RTL stays the only variable
#     --extra "a b"   extra bare compiler flags, e.g. "mbranch-cost=4", for sweeping a
#                     setting the tune itself does not carry
#     --label S       appended to every output name, so two sweeps do not collide

set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EMBENCH="${EMBENCH:-}"
CVA6="${CVA6:-}"
CONFIG_DIR="${CONFIG_DIR:-}"
TUNE=""
TARGET=""
DIVISOR=8
RUN_ONLY=0
BUILD_ONLY=0
FROM_TARGET=""
EXTRA=""
LABEL=""
BOARD="$HERE/embench-board"
BENCH="crc32 matmult-int nettle-aes wikisort slre"

while [ $# -gt 0 ]; do
    case "$1" in
        --tune)        TUNE="$2"; shift 2 ;;
        --target)      TARGET="$2"; shift 2 ;;
        --divisor)     DIVISOR="$2"; shift 2 ;;
        --bench)       BENCH="$2"; shift 2 ;;
        --board)       BOARD="$2"; shift 2 ;;
        --from-target) FROM_TARGET="$2"; shift 2 ;;
        --extra)       EXTRA="$2"; shift 2 ;;
        --label)       LABEL="$2"; shift 2 ;;
        --run-only)    RUN_ONLY=1; shift ;;
        --build-only)  BUILD_ONLY=1; shift ;;
        -h|--help)     sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

[ -n "$TUNE" ]   || { echo "--tune is required" >&2; exit 2; }
[ -n "$TARGET" ] || { echo "--target is required" >&2; exit 2; }
[ -n "$EMBENCH" ] && [ -d "$EMBENCH/src" ] || { echo "set \$EMBENCH to an embench-iot clone" >&2; exit 2; }
[ -n "$CVA6" ] && [ -d "$CVA6/core" ] || { echo "set \$CVA6 to the CVA6 checkout" >&2; exit 2; }
[ -d "$BOARD" ] || { echo "no board shim at $BOARD" >&2; exit 2; }

SUPPORT="$EMBENCH/support"
COMMON="$CVA6/verif/tests/custom/common"
SCRATCH="${TMPDIR:-/tmp}/embench-src-$USER"
REPO="$(cd "$HERE/.." && pwd)"
ND="nix develop $REPO --command"

# cook.py refuses to run outside its own repository root -- it reads config/target/ and
# writes build/ relative to it -- so everything below runs from there.  Every path handed
# to it is absolute, so the change of directory costs nothing else.
cd "$CVA6" || { echo "cannot cd to $CVA6" >&2; exit 2; }

# A tune name can contain characters cook.py would rather not see in a test name.
# printf, not echo: echo's trailing newline is itself converted, which appended a
# spurious underscore to every generated name (emb_openhw_cv64a6s__xgboost_).
tag() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
TTAG="$(tag "$TUNE")"

# --extra arrives as a space-separated list of bare flag names; cook.py wants each
# behind its own --options.
EXTRA_OPTS=""
for o in $EXTRA; do EXTRA_OPTS="$EXTRA_OPTS --options $o"; done

fail=0; built=0; ran=0
declare -a FAILED=()

for b in $BENCH; do
    out="emb_${TTAG}${LABEL:+_$(tag "$LABEL")}_$(tag "$b")"

    if [ "$RUN_ONLY" -eq 0 ] && [ -z "$FROM_TARGET" ]; then
        src_dir="$SCRATCH/$b"
        rm -rf "$src_dir"; mkdir -p "$src_dir"
        cp "$EMBENCH/src/$b"/* "$src_dir/" 2>/dev/null || { echo "no sources for $b" >&2; FAILED+=("$b:nosrc"); fail=1; continue; }

        # Reduce the iteration count in the COPY.  Reported, because a silent change to what
        # a benchmark does is the thing most likely to invalidate the result later.
        for f in "$src_dir"/*.c; do
            lsf=$(grep -ohE '^#define[[:space:]]+LOCAL_SCALE_FACTOR[[:space:]]+[0-9]+' "$f" 2>/dev/null | awk '{print $3}' | head -1)
            [ -n "$lsf" ] || continue
            new=$(( lsf / DIVISOR )); [ "$new" -lt 1 ] && new=1
            sed -i "s/^#define[[:space:]]\+LOCAL_SCALE_FACTOR[[:space:]]\+$lsf\$/#define LOCAL_SCALE_FACTOR $new/" "$f"
            echo "  $b: LOCAL_SCALE_FACTOR $lsf -> $new"
        done

        $ND ./cook.py sw-compile -t "$TARGET" -c cva6s-arm-a --out "$out" \
            "$src_dir"/*.c \
            "$SUPPORT/main.c" "$SUPPORT/beebsc.c" "$SUPPORT/board.c" "$SUPPORT/chip.c" \
            "$COMMON/syscalls.c" "$COMMON/crt.S" \
            --inc "$SUPPORT" --inc "$BOARD" --inc "$src_dir" \
            --inc "$CVA6/verif/tests/custom/env" --inc "$COMMON" \
            --linker "$CVA6/config/target/$TARGET/link.ld" \
            --options std=gnu17 --options O3 --options g --options static \
            --options mcmodel=medany --options fvisibility=hidden --options nostartfiles \
            --options funroll-all-loops --options ffunction-sections --options fdata-sections \
            --options Wl,-gc-sections --options fno-tree-loop-distribute-patterns \
            --options "mtune=$TUNE" $EXTRA_OPTS \
            --define WARMUP_HEAT=1 --define GLOBAL_SCALE_FACTOR=1 -q
        if [ $? -ne 0 ] || [ ! -f "$CVA6/build/$TARGET/compile/$out/$out.elf" ]; then
            echo "BUILD FAILED: $b" >&2; FAILED+=("$b:build"); fail=1; continue
        fi
        built=$((built+1))
    fi

    # Reuse an ELF compiled for another target, so the RTL is the only variable.
    if [ -n "$FROM_TARGET" ]; then
        src="$CVA6/build/$FROM_TARGET/compile/$out"
        dst="$CVA6/build/$TARGET/compile/$out"
        [ -f "$src/$out.elf" ] || { echo "no ELF for $b under $FROM_TARGET" >&2; FAILED+=("$b:noelf"); fail=1; continue; }
        mkdir -p "$(dirname "$dst")"; rm -rf "$dst"; cp -r "$src" "$dst"
        cmp -s "$src/$out.elf" "$dst/$out.elf" || { echo "ELF copy differs for $b" >&2; FAILED+=("$b:cmp"); fail=1; continue; }
    fi

    [ "$BUILD_ONLY" -eq 1 ] && continue

    $ND ./cook.py verilator-testharness-run -t "$TARGET" -n "$out" --sim-timeout 3600 -q
    log="$CVA6/build/$TARGET/simulation/sim_rtl_verilator_testharness/$out/testharness.log"
    if grep -q '\*\*\* SUCCESS \*\*\*' "$log" 2>/dev/null; then
        cyc=$(grep -oP 'after \K[0-9]+' "$log" | tail -1)
        echo "  OK   $TARGET $TUNE $b  $cyc cycles"
        ran=$((ran+1))
    else
        # A benchmark that hits +time_out prints "Simulation terminated after N cycles"
        # rather than SUCCESS, so this catches a truncated run as a failure and not a result.
        echo "RUN FAILED: $b -- $(tail -2 "$log" 2>/dev/null | tr '\n' ' ')" >&2
        FAILED+=("$b:run"); fail=1
    fi
done

echo "built=$built ran=$ran failed=${#FAILED[@]} ${FAILED[*]:-}"
exit $fail
