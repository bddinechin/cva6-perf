# gcc-cva6s

Tuning the GCC RISC-V code generator to **CVA6S**, the dual-issue in-order superscalar
configuration of the OpenHW CVA6 core, and adding **Late Modulo Scheduling** for its inner loops.

**The recipient is the OpenHW Foundation.** CVA6 already applies a GCC tune patch downstream
through `util/toolchain-builder`; the deliverable here is a patch set that supersedes it. Upstream
GCC has pipeline models for seventeen RISC-V microarchitectures and none for CVA6, so compiling
for this core today means `-mtune=generic` — a machine model with no second issue slot in it.

**The inclusion test is narrow and deliberate:** a change goes in only if CVA6 needs it, meaning
it describes CVA6's microarchitecture or it is an optimization directly targeting that
microarchitecture. `docs/gcc-deliverable.md` §5a states it and works it through case by case,
including what that rules *out*.

This repository holds **the record, the pins and the harness**. It holds no RTL and no GCC source:
the RTL is pinned through Bender, and the compiler lives in a fork pinned through Nix
(`docs/pins.md`).

| | |
| --- | --- |
| `docs/microarchitecture.md` | What CVA6S is, read out of the pinned RTL rather than the paper: the derived superscalar parameters, the two non-interchangeable ALUs, **the dual-issue pairing table**, latency, and what each fact becomes in GCC |
| `docs/gcc-deliverable.md` | The change itself — `openhw-cv64a6s.md`, `openhw_cv64a6s_tune_info`, one `RISCV_TUNE` line — field by field, with the open fields marked as open; and why the ALU bypass is an ordering property that `define_bypass` cannot express |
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

**The toolchain is built; nothing has been measured.**

Built and verified, 2026-12-06 — `riscv-none-elf` GCC 17.0.0 from `cva6-gcc` at `cfbb80afc`, with
binutils 2.46 and newlib 4.4.0, eight multilibs with `libgcc.a` and `libc.a` for each. It selects
`rv64imafdc/lp64d` for the target's own `march`/`mabi`, links a static bare-metal ELF, and stamps
`Tag_RISCV_arch` with every extension `isa.yml` asks for. `-mtune=openhw-cv64a6s` returns
*unknown cpu*, which is the gap this repository exists to close, now confirmed by running the
compiler rather than by reading `riscv-cores.def`.

**The measurement harness works and has been shown to report zero when there is nothing to
report.** Verilator 5.050 model of `profile_perf64_axi` built, CVA6's vendored Spike built,
`hello-world` compiled at the target's own `isa.yml` profile and run on the RTL: **4694 cycles**,
`*** SUCCESS ***`, with a 5926-line RVFI trace. Two toolchain arms resolving to one compiler give
a byte-identical loadable image, and three runs of it give 4694 cycles each — `docs/methodology.md`
§1 has the detail, including why a whole-ELF hash is the wrong invariant.

**Still not measured:** any benchmark beyond hello-world, and any comparison between two
*different* compilers. `-mtune=openhw-cv64a6s` has never been shown to be faster than
`-mtune=generic` on anything.

The compiler branch is `bddinechin/gcc` at `cva6-gcc`, cut from trunk at
`cfbb80afc7be` (`BASE-VER` 17.0.0) and currently identical to it. `flake.nix` does not name it
yet, so the two GCCs it is meant to provide are still one.

## Order of work

1. The harness, with a baseline-against-baseline run that must come out at zero cycles difference
   (`docs/methodology.md` §1). Nothing is measurable until that holds.
2. `openhw-cv64a6s.md`, checked with GCC's own `pipeline-checker` and then against the RTL with the
   in-tree Python cycle model's `cycle_diff.py` — the one place two independent machine models
   cross-check each other.
3. `openhw_cv64a6s_tune_info`, filling in `docs/gcc-deliverable.md` §3's open fields, each with the
   measurement that produced it.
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
