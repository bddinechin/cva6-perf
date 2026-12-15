# cva6-perf

Performance work on **CVA6S**, the dual-issue in-order superscalar configuration of the OpenHW
CVA6 core: tuning the GCC RISC-V code generator to it, measuring the result against the pinned
RTL, and adding **Late Modulo Scheduling** for its inner loops.

**The recipient is the OpenHW Foundation.** CVA6 already applies a GCC tune patch downstream
through `util/toolchain-builder`; the deliverable here is a patch set that supersedes it. Upstream
GCC has pipeline models for seventeen RISC-V microarchitectures and none for CVA6, so compiling
for this core today means `-mtune=generic` — a machine model with no second issue slot in it.

**The inclusion test is narrow and deliberate:** a change goes in only if CVA6 needs it, meaning
it describes CVA6's microarchitecture or it is an optimization directly targeting that
microarchitecture. `docs/gcc-deliverable.md` §5a states it and works it through case by case,
including what that rules *out*.

This repository holds **the record, the pins, the harness and the compiler changes**. It holds no
RTL: that is pinned through Bender. The GCC changes are the `gcc/` submodule, a branch of a fork,
so the compiler pin is a git object rather than a line in a document (`docs/pins.md`).

| | |
| --- | --- |
| `docs/microarchitecture.md` | What CVA6S is, read out of the pinned RTL rather than the paper: the derived superscalar parameters, the two non-interchangeable ALUs, **the dual-issue pairing table**, latency, and what each fact becomes in GCC |
| `docs/gcc-deliverable.md` | The change itself — `openhw-cv64a6s.md`, three `RISCV_TUNE` lines, `openhw_cv64a6s_tune_info` — field by field, with the open fields marked as open; the four ways the ALU bypass could be represented and which one is in; and the two open decisions about where the post-reload scheduler runs |
| `docs/lms.md` | Late Modulo Scheduling: why GCC's `-fmodulo-sched` is neither late nor applicable here, where the pass goes, and how an existing LVX implementation gets its core promoted to a target-independent pass with CVA6S as the second consumer |
| `docs/isa-profile.md` | The ISA profile and the ISS: how to run Spike constrained to the target's own extension profile, and the five things the RTL implements that `march` does not expose |
| `docs/methodology.md` | How a code generator change gets measured: the upstream A/B mechanism, the three rungs, which simulator and what the second one is for, and what invalidates a number |
| `docs/reproducing.md` | What to clone and run to stand this up on another machine, with the traps that make a failure look like a pass |
| `docs/pins.md` | What is pinned where and why, and how a pin moves |
| `docs/structure.md` | How and why this repository is laid out as it is: the three pinning layers, why GCC counts as a tool, why the record precedes the code, and what would change the shape |
| `scripts/build-toolchain.sh` | Builds a bare-metal toolchain in the same environment CVA6 uses — triple `riscv-none-elf`, binutils 2.41, newlib 4.4.0, and CVA6's own GCC configure options verbatim — from a GCC tree of your choosing. The two arms of an A/B are this invocation with a different `--src`/`--prefix` |
| `scripts/build-spike.sh` | Builds CVA6's vendored Spike, which the Verilator TestHarness links against, with the environment it needs scoped to that build rather than set shell-wide |
| `scripts/isa-profile.py` | Resolves the target's `march`/`mabi` and the ISS command from the pinned checkout, so the compiler and the simulator cannot drift apart. `--compare-rtl` reproduces the finding in `docs/isa-profile.md` §3 from the files |
| `ci/check-pins.py` | Gate: the pins agree across `Bender.yml`, `flake.nix`, `flake.lock` and `docs/pins.md` |
| `ci/check-docs.py` | Gate: the documents' paths exist and every `§N` reference resolves |
| `flake.nix` | The pinned tools: Verilator 5.050 and what building GCC, binutils, newlib and Spike needs. Deliberately no cross toolchain and no `bender` — see the comments there |
| `Bender.yml` | The RTL pin, and the only one |

## Getting started

```sh
nix develop                       # Verilator 5.050, dtc, and the build dependencies
./scripts/isa-profile.py          # the target's march/mabi and the ISS invocation
./scripts/isa-profile.py --compare-rtl
python3 ci/check-pins.py          # what CI runs
```

`nix develop .#gates` is CI's shell — Python and nothing else. `nix develop .#gcc` is the
GCC-from-source build loop.

The target is `profile_perf64_axi`: 64-bit, `SuperscalarEn = 1`, 8 scoreboard entries, BTB
present. Sixteen of CVA6's thirty-three targets set `SuperscalarEn`; there is no CVA6S branch and
no separate CVA6S core, which is the first thing most accounts of this core get wrong.

## State

**The model is written, measured, and faster than the compiler's default.**

`-mtune=openhw-cv64a6s` exists, with `-lp1` and `-lp2` for the load-pipeline-register variants,
sharing one 300-line DFA. Built as `riscv-none-elf` GCC 17.0.0 from `cva6-gcc` at `e607f5e88`,
binutils 2.46, newlib 4.4.0.

**Measured on the pinned RTL**, Verilator 5.050, numbers read from the RVFI trace by
`scripts/roi-profile.py` and `scripts/trace-latency.py` rather than printed — the harness console
does not work, which `docs/reproducing.md` §7 explains:

| | |
| --- | --- |
| Load-to-use latency | **2** through an address operand, **1** through a data operand |
| Dependent ALU chain | **0.50 cycles/op** — the ALU0→ALU1 bypass fires, and is worth a factor of two |
| Stores | **1.81 cycles** — the price of HPDcache's `lowLatency` fast load, not the write buffer |
| `NrLoadPipeRegs = 1` | exactly **+1 cycle** of load-to-use and nothing else |
| CoreMark | **4.793 CoreMark/MHz** against `-mtune=generic`'s 4.732 — see `docs/methodology.md` §3a for why this is lower than the 4.854 a `branch_cost` of 1 gave |

That last figure is one iteration on one configuration and is **not a reportable CoreMark score**;
`docs/methodology.md` §3a says why, and §4 says what invalidates it.

**The harness reports zero when there is nothing to report.** Two toolchain arms resolving to one
compiler give a byte-identical loadable image and identical cycle counts. That check came before
the first patch, and `docs/methodology.md` §1 records why a whole-ELF hash is the wrong invariant.

**Still open:** `branch_cost` and the integer multiply and divide latencies are marked
`PROVISIONAL` in the source, and per-symbol stall attribution points at both. LMS is designed
(`docs/lms.md`) and not started.

## Order of work

1. ~~The harness, with a baseline-against-baseline run that must come out at zero~~ — done,
   `docs/methodology.md` §1.
2. ~~`openhw-cv64a6s.md`, checked with GCC's own `pipeline-checker`~~ — done, and since corrected
   against measurement twice: the load latency and the ALU bypass.
3. `openhw_cv64a6s_tune_info` — written, with `docs/gcc-deliverable.md` §3's remaining open fields
   still open. Each needs the measurement that produces it, not a plausible number.
4. LMS — a refactor of the existing `lvx-gcc` implementation, not a new pass, and pared to the
   minimum CVA6 needs. `docs/lms.md` §5.

No step is sequenced around GCC's release calendar: a patch applied by CVA6's `toolchain-builder`
has no stage gate. That was an earlier assumption and `docs/pins.md` records its withdrawal.

## Licence

The harness, the scripts and these documents are Apache-2.0. The GCC changes are
GPL-3.0-or-later and live in the fork (`bddinechin/gcc`, branch `cva6-gcc`), which keeps the
boundary visible. The deliverable is an exported patch set, on the same footing as the patch CVA6
already carries in its own Apache-2.0 repository. GCC accepts DCO sign-off, so no copyright
assignment is involved should any of it also go upstream.
