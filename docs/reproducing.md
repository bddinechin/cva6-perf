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

## 6a. On a machine with a Questa One licence

Everything in §1–§6 applies unchanged: the licence adds a second simulator, it does not replace
the first. `docs/methodology.md` §2 says what Questa is *for* here — a cross-check, four-state
semantics, and the UVM environment — and that it is **slower**, so Verilator stays the throughput
instrument. Do not re-measure the benchmark suite on it.

**The flake and the site install coexist.** `nix develop` prepends its own inputs to `PATH` and
keeps the ambient entries, so a site-installed `vsim` stays visible inside the shell — verified by
finding `/usr/bin/hostnamectl`, which the flake does not provide, on `PATH` within it. Nothing
needs to leave the flake, and nothing about Questa belongs *in* it: `docs/pins.md` keeps licensed
tools out by design.

**Check the one hardcoded path first.** `flows/recipes/questa_testharness_comp.py` requires `vlib`,
`vlog`, `vopt` and `vsim` on `PATH`, derives `QUESTASIM_HOME` as the *grandparent* of
`which vsim` — so it assumes `$INSTALL/bin/vsim` — and then expects the UVM sources at
`$QUESTASIM_HOME/verilog_src/uvm-1.2/src`. Questa One reorganised its install, so check before
running anything:

```sh
Q=$(dirname "$(dirname "$(command -v vsim)")")
echo "$Q"; ls "$Q/verilog_src" 2>/dev/null || echo "no verilog_src -- the recipe will not find UVM"
```

If `uvm-1.2/src` is absent, that is the first thing to fix, and it is a recipe question rather than
a repository one. Note the comment in the recipe explaining why it does not call `resolve()`: the
install is reached through a symlink whose target holds the binaries but not the UVM sources. A
`realpath` "fix" there would break it.

### Then, in order

**1. Repeat §1's zero check on this machine.** Determinism is a property of the machine and the
simulator, not of the repository, so the baseline-against-baseline run (`docs/methodology.md` §1)
has to come out at zero here before any number from here means anything. Run it under Verilator.

**2. The cross-check — the measurement that justifies the licence.** Same ELF, same target, both
simulators, compare the cycle count:

```sh
nix develop ~/cva6-perf --command ./cook.py questa-testharness-comp \
    --target profile_perf64_axi --trace-mode notrace
nix develop ~/cva6-perf --command ./cook.py questa-testharness-run \
    -t profile_perf64_axi -n cmb4 --sim-timeout 3600
~/cva6-perf/scripts/roi-profile.py \
    $CVA6/build/profile_perf64_axi/simulation/sim_rtl_questa_testharness/cmb4/spike_dasm.log \
    --elf $CVA6/build/profile_perf64_axi/compile/cmb4/cmb4.elf \
    --nm ~/cva6-toolchain/install/<prefix>/bin/riscv-none-elf-nm
```

Reuse the **same compiled ELF** rather than recompiling — a recompile introduces a second variable
and the point is to isolate the simulator. Identical is the pass. A difference is not a number to
average: it means one simulator is mis-simulating, and §2's first suspect is Verilator's two-state
semantics hiding something four-state exposes.

**Take the expected cycle count from whatever Verilator gives on the same ELF, not from this
document.** At the GCC pin recorded in `docs/pins.md` a CoreMark built as in §6 comes out at
206,017 ROI cycles, but that figure moves whenever the tune changes — it was 208,838 before
`branch_cost` was measured — so a number written here would rot into a false expectation. Run the
Verilator arm first, then the Questa arm, and compare the two.

**3. The nine X-checks.** If step 2 agrees, the four-state run has still earned its keep by
exercising the `$isunknown` assertions that are vacuous under Verilator — `id_stage.sv`,
`frontend/instr_queue.sv`, `issue_read_operands.sv:1098`. A silent pass is a real result and worth
recording; an assertion firing is a finding about the core at reset, not about the compiler.

**4. UVM on the forged configurations.** This is the one thing the licence buys that has no
substitute. `perf64_lp1` and `perf64_wt` (§8) are unverified configurations whose cycle counts
`docs/microarchitecture.md` §5a already draws conclusions from. Regress them:

```sh
nix develop ~/cva6-perf --command ./cook.py questa-uvm-comp   -t perf64_wt
nix develop ~/cva6-perf --command ./cook.py questa-uvm-run    -t perf64_wt
```

`verif/core-v-verif` is populated by `./cook.py git-dependencies` (§6) and is present in the pinned
checkout. Start with `perf64_wt`, because changing the cache write policy reaches HPDcache, which
holds 39 of the pinned RTL's 142 concurrent assertions, and because `CACHE_WT` is the forge whose
measurement overturned a published explanation in §5a.

### What not to do with it

- **Never make it a CI gate.** Nothing licensed runs in CI, by design (`docs/pins.md`). A gate that
  only passes on a licensed machine is not a gate.
- **Never let it be the only source of a published number**, because a reader cannot reproduce it.
  A Questa figure corroborates a Verilator figure; it does not replace one.
- **Record the simulator with every number.** §4 treats a Verilator version bump as invalidating a
  measurement, so a different simulator certainly is.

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

and, for the write-through variant whose measurement `docs/microarchitecture.md` §5a uses to
overturn its own first explanation of the two-cycle store:

```sh
nix develop ~/cva6-perf --command ./cook.py hwconfig-forge \
    -f perf64_wt -t profile_perf64_axi -p CacheWritePolicy=config_pkg::CACHE_WT
```

**The value is substituted literally, so an enum needs its package qualifier.** Written as
`-p CacheWritePolicy=CACHE_WT` the forge emits a bare `CACHE_WT`, and the generated
`cva6_config_pkg` has no `import config_pkg::*` — every other enum field in it is explicitly
qualified — so elaboration fails some minutes later with an unresolved name. An integer parameter
such as `NrLoadPipeRegs=1` has no such problem. Multiple `-p` flags combine:

```sh
nix develop ~/cva6-perf --command ./cook.py hwconfig-forge \
    -f perf64_wt_lp1 -t profile_perf64_axi \
    -p CacheWritePolicy=config_pkg::CACHE_WT -p NrLoadPipeRegs=1
```

Each writes a new target into the checkout — one untracked directory, which `git status` shows, so
the pin stays identifiable — differing in exactly the named parameter. Verify that before
measuring: `diff config/target/profile_perf64_axi/rtl_cfg_pkg.sv config/target/perf64_wt/rtl_cfg_pkg.sv`
should show the generation stamp and one line. Elaborate and run as in §6 with the new
`--target`.

These configurations are **not verified**, only measured. §6a step 4 is how that gets fixed on a
machine with a licence.

## 8a. If you move or rename the checkout

A build tree records the source path it was configured with, so moving the checkout breaks every
tree that points into it — and the failure names the *old* path, which reads like a mystery:

```
make: *** [Makefile:18511: /home/bd3/gcc-cva6s/gcc/Makefile.in] Error 1
```

`grep srcdir <build>/gcc/Makefile` confirms it. The remedy is to delete the build tree so it
reconfigures; `scripts/build-toolchain.sh` reuses an existing `Makefile` rather than
reconfiguring, by design (its header explains why: sharing a tree between two prefixes would
silently install both arms of an A/B to one prefix), so it cannot notice this for you. The cost is
one full rebuild instead of an incremental one.

The same applies to the vendored Spike tree and to CVA6's binutils tree — §7 and the `config.log`
trap below are the same fault in a different tool.

## 8b. Varying something that is *not* a target parameter

`hwconfig-forge` reaches only what `rtl_cfg_pkg.sv` exposes. Some things are hardcoded in the RTL
— HPDcache's replacement policy and its `lowLatency` option are both examples
(`docs/microarchitecture.md` §5a) — and changing those means editing a **tracked** file, which
`docs/pins.md` forbids because a modified checkout is not the pin any more.

Do it on a hardlink copy instead, which costs almost no disk and leaves the pin verifiable:

```sh
cp -al $CVA6 ~/cva6-rtl/cva6-plru          # hardlinks, near-instant
rm -rf ~/cva6-rtl/cva6-plru/build          # IMPORTANT: see below
F=~/cva6-rtl/cva6-plru/core/cache_subsystem/cva6_hpdcache_subsystem.sv
cp --remove-destination "$F" "$F.tmp" && mv "$F.tmp" "$F"   # break the link BEFORE editing
sed -i 's/HPDCACHE_VICTIM_RANDOM/HPDCACHE_VICTIM_PLRU/' "$F"
git -C $CVA6 diff --stat core/                              # must be empty
```

Then run `cook.py` from the copy: the file lists resolve through `${CVA6_REPO_DIR}`, which
`cook.py` sets from its own location, so everything follows the copy with no further changes.

**Three traps, all of which bite silently.**

- **Break the hardlink before editing, not after.** An in-place write through a shared inode
  changes the pinned tree too. `sed -i` happens to be safe because it writes a new file and
  renames, but relying on that is how the pin gets modified by accident.
- **Delete the copy's `build/` first.** It is hardlinked as well, and a simulator writing into it
  would corrupt the pinned tree's elaborated models and traces.
- **Verify the pin, do not assume it.** `git -C $CVA6 diff --stat core/` must be empty.
  `git status` will still show ` M core/cache_subsystem/hpdcache` — that is CVA6's own patch step,
  see `docs/pins.md`, not your edit.

And check the result is the change you meant: compare the two builds on a workload where the
parameter *cannot* matter, as `docs/microarchitecture.md` §5c does with a 64-line-per-set walk.
Agreement there is what distinguishes "the policy changed" from "the build changed".

## 9. What is not reproducible from this

Nothing here pins the host. The measurements are cycle counts from a deterministic RTL simulation,
so they do not depend on the machine — but the *build* does depend on nixpkgs being fetchable at
the revisions in `flake.lock`, and on the two sourceware clones still offering those tags.
