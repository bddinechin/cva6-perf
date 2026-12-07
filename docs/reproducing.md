# Reproducing the measurement setup on another machine

**Status:** procedure, 2026-12-07. Every command here has been run; where a step has a trap that
makes failure look like success, the trap is named rather than left to be rediscovered.

Four things are cloned and three are built. Nothing needs root. Budget about 25 GB of disk and
an hour of wall time, most of it the two compilers.

## 1. Clone

| What | Where | At |
| --- | --- | --- |
| This repository | `github.com/bddinechin/cva6-perf` | `main` |
| GCC under test | the **`gcc/` submodule** of this repository | the commit it records, on `cva6-gcc` |
| CVA6 RTL and flow | `github.com/openhwfoundation/cva6` | the commit in `docs/pins.md`, **not** a branch |
| binutils | `sourceware.org/git/binutils-gdb.git` | tag `binutils-2_46` |
| newlib | `sourceware.org/git/newlib-cygwin.git` | tag `newlib-4.4.0` |

GCC is not cloned separately: it is a submodule, so its pin is a git object that
`ci/check-pins.py` holds equal to `docs/pins.md`. Fetching it is a separate step on purpose —
**reading the record should not require downloading a compiler.**

```sh
# Layout assumed below; any paths work, these are what the examples use.
# About 300 KB: the documents, the scripts, the pins.
git clone git@github.com:bddinechin/cva6-perf.git ~/cva6-perf

# The compiler, when you want to build it. Roughly 1.5 GB, and unavoidably so --
# that figure IS a depth-1 clone of one GCC branch.
git -C ~/cva6-perf submodule update --init --depth 1 gcc

mkdir -p ~/cva6-rtl && cd ~/cva6-rtl
git clone --filter=blob:none https://github.com/openhwfoundation/cva6.git cva6
cd cva6 && git checkout <the commit in docs/pins.md>
git submodule update --init --recursive        # see the trap below

mkdir -p ~/cva6-toolchain/src && cd ~/cva6-toolchain/src
git clone --depth 1 --branch binutils-2_46   https://sourceware.org/git/binutils-gdb.git binutils-gdb
git clone --depth 1 --branch newlib-4.4.0    https://sourceware.org/git/newlib-cygwin.git newlib
```

**Trap.** `./cook.py git-dependencies` reports `[Submodules initialized]` and then fails at the
patch step with the submodules still empty — `git submodule status` shows them `-` prefixed. Run
`git submodule update --init --recursive` yourself *first*, then run the recipe; it will apply the
patches and report `Completed successfully`. The recipe's own submodule step cannot be relied on.

## 2. The shell

Everything below runs inside `nix develop ~/cva6-perf`. It pins Verilator 5.050 — the version
CVA6 itself pins — plus `dtc`, the Python environment `cook.py` needs, and what building GCC,
binutils, newlib and Spike needs.

It also sets four environment variables that exist only because the Spike build needs them, each
with its reason in `flake.nix`: `BOOST_INSTALL_DIR` and `BOOST_LIBDIR` (so Spike's `ax_boost`
macro does not find a system Boost and drag `-I/usr/include` in), and `VERILATOR_INSTALL_DIR` (so
Spike's `fesvr` finds `svdpi.h`). There is deliberately **no** shell-wide `CXXFLAGS`: see
`scripts/build-spike.sh`.

## 3. Build the toolchain

```sh
cd ~/cva6-perf
nix develop .#gcc --command ./scripts/build-toolchain.sh \
    --prefix ~/cva6-toolchain/install/cva6-gcc-$(git -C ~/cva6-toolchain/src/gcc rev-parse --short HEAD) \
    --jobs "$(nproc)"
```

Four stages — binutils, `all-gcc`, newlib, then the full GCC — for the reason in that script's
header. Triple `riscv-none-elf`, multilib, no `--with-arch`.

**Trap.** Build directories are keyed by install prefix. If you reuse one across prefixes, each
stage reuses the existing `Makefile` rather than reconfiguring, and both arms of an A/B install
to whichever prefix configured first — two measurements of one compiler, indistinguishable from a
comparison.

**Trap.** A GCC build tree configured in a *different* shell caches the tools it found. One
configured when a `riscv64-none-elf` binutils was on `PATH` keeps `ac_cv_prog_AR=riscv64-none-elf-ar`
in `config.log` and dies with `riscv64-none-elf-ar: command not found` once that tool is gone.
Delete the build tree rather than re-running make.

## 4. Build Spike

```sh
nix develop ~/cva6-perf --command ~/cva6-perf/scripts/build-spike.sh \
    --cva6 ~/cva6-rtl/cva6 --jobs "$(nproc)" --force
```

`--force` removes **every** vendored build tree, not just the outer one: `install-spike.sh` skips
`configure` whenever a `config.log` exists, so a stale tree silently ignores a corrected
environment, and the yaml-cpp vendored inside Spike keeps its own tree whose stale CMake cache
fails as `getcwd: cannot access parent directories`.

## 5. Register the toolchain

Outside the checkout, so the pin stays unmodified. `cook.py` reads `$CONFIG_DIR`.

```sh
mkdir -p ~/cva6-rtl/config
cp ~/cva6-rtl/cva6/flows/config/{techno.yml,setenv.sh} ~/cva6-rtl/config/
cat > ~/cva6-rtl/config/compiler.yml <<'YML'
cva6s-arm-a: &arm_a
    TOOLS_PATH: "/home/<you>/cva6-toolchain/install/cva6-gcc-<rev>"
    CLANG:
    GCC: "riscv-none-elf-gcc"
    OBJDUMP: "riscv-none-elf-objdump"
    NM: "riscv-none-elf-nm"
    TARGET_TOOLCHAIN: "riscv-none-elf"
cva6s-arm-b:
  <<: *arm_a
YML
```

Both arms point at one compiler on purpose. `docs/methodology.md` §1 explains why that must be
the first measurement.

## 6. Build the simulator and run

```sh
export CVA6=~/cva6-rtl/cva6 CONFIG_DIR=~/cva6-rtl/config
cd $CVA6
nix develop ~/cva6-perf --command ./cook.py git-dependencies
nix develop ~/cva6-perf --command ./cook.py verilator-testharness-comp \
    --target profile_perf64_axi --trace-mode notrace -j "$(nproc)"
```

Then the micro-benchmark, whose numbers are read from the RVFI trace rather than printed:

```sh
nix develop ~/cva6-perf --command ./cook.py sw-compile \
    -t profile_perf64_axi -c cva6s-arm-a --out microlat \
    ~/cva6-perf/micro/latency.c \
    $CVA6/verif/tests/custom/common/syscalls.c $CVA6/verif/tests/custom/common/crt.S \
    --inc $CVA6/verif/sim/user_extension --inc $CVA6/verif/tests/custom/env \
    --inc $CVA6/verif/tests/custom/common \
    --linker $CVA6/config/target/profile_perf64_axi/link.ld \
    --options g --options O2 --options mcmodel=medany --options static \
    --options fvisibility=hidden --options nostartfiles \
    --options fno-tree-loop-distribute-patterns

nix develop ~/cva6-perf --command ./cook.py verilator-testharness-run \
    -t profile_perf64_axi -n microlat --sim-timeout 900

B=$CVA6/build/profile_perf64_axi
~/cva6-perf/scripts/trace-latency.py \
    $B/simulation/sim_rtl_verilator_testharness/microlat/trace_rvfi_hart_00.dasm \
    $B/compile/microlat/microlat.elf \
    --nm ~/cva6-toolchain/install/cva6-gcc-<rev>/bin/riscv-none-elf-nm --only t_
```

The six option flags are not optional: without `nostartfiles` newlib's `crt0.o` collides with
CVA6's `crt.S` on `_start`, and without `mcmodel=medany` the link fails on
`relocation truncated to fit: R_RISCV_HI20`.

## 7. Three traps that make a failure look like a pass

**The console does not work, and a test that prints nothing still passes.**
`verif/tests/custom/hello_world` calls `printf` and reports `*** SUCCESS ***` having emitted
nothing into the harness log, with 448 instructions committed inside `putchar`. Printing from this
program instead hung at putchar's `ld a2,0(t1); beqz a2` HTIF handshake until the harness's
2,000,000-cycle `+time_out` (`corev_apu/tb/rvfi_tracer.sv:54`) killed the run. Why one blocks and
the other does not is unresolved. Do not use the console; read the RVFI trace.

**The UART works but costs thousands of cycles per character.** `ariane_testharness.sv:624`
instantiates `uart_bus` at 115200 baud, so a few lines of output dominate anything being measured
and can exceed the cycle cap on their own.

**Spike is disabled for this target.** `./cook.py spike-run` reports
`Spike run disabled: ISA extension(s) d, f, rv64 incompatible` — `flows/recipes/spike_run.py`
consults `flows/utils/tandem.py`'s broken-extension list and skips the run, which reads as a pass
in a log. So the ISS correctness path described in `docs/isa-profile.md` §4 is **not available**
for `profile_perf64_axi` as pinned.

## 8. Varying an RTL parameter

To measure what a configuration change costs rather than estimate it:

```sh
nix develop ~/cva6-perf --command ./cook.py hwconfig-forge \
    -f perf64_lp1 -t profile_perf64_axi -p NrLoadPipeRegs=1
```

That writes a new target into the checkout — one untracked directory, which `git status` shows, so
the pin stays identifiable — differing in exactly the named parameter. Elaborate and run it as in
§6 with `--target perf64_lp1`.

## 9. What is not reproducible from this

Nothing here pins the host. The measurements are cycle counts from a deterministic RTL simulation,
so they do not depend on the machine — but the *build* does depend on nixpkgs being fetchable at
the revisions in `flake.lock`, and on the two sourceware clones still offering those tags.
