# How this repository is structured, and why

**Status:** policy, 2026-12-06. Written at the same time as the first documents, which is the
only time it can be written honestly: once a layout exists, the reasons get reconstructed to fit
it.

This repository contains no RTL, no GCC source, and not one measurement. That is three
conspicuous absences, and each is a decision. This document is the reasons.

## 1. The shape, in one table

| | Holds | Does not hold |
| --- | --- | --- |
| This repository, `bddinechin/cva6-perf` | the record, the pins, the harness, the gates, **and the GCC changes as the `gcc/` submodule** | RTL, benchmark logs |
| `bddinechin/gcc`, branch `cva6-gcc` | the GCC changes — reached *through* the submodule, not cloned separately | anything CVA6-specific that is not compiler source |
| `openhwfoundation/cva6`, pinned commit | the RTL, the ISA profile, the simulation flow, the cycle model | — |

**Simplified 2026-12-07 to one repository plus one submodule.** It was three repositories and two
loose clones, which was more structure than the work justified: the GCC base lived in prose that
nothing enforced, and reproducing the setup meant four separate clones. Now `git clone` gives the
record, `git submodule update --init --depth 1 gcc` gives the compiler, and the pin is a git object
rather than a sentence.

Three repositories still, each answering one question: *what did we decide and why*, *what did we
change in the compiler*, *what are we compiling for*.

## 2. Three layers of pinning, and nothing pinned twice

**Nix pins the tools, Bender pins the IP, and a fork exists only where we change someone else's
source.** Everything else follows from that sentence.

| Layer | Pins | Lives in |
| --- | --- | --- |
| Nix flake | Verilator, `bender`, the baseline GCC, the fork's GCC, Python, Spike's build dependencies | `flake.nix` + `flake.lock` |
| Bender | CVA6, at an explicit commit | `Bender.yml` |
| Fork | the GCC changes | `bddinechin/gcc`, branch `cva6-gcc` |

The layers do not overlap, and that is the property to protect. The one place this is
counter-intuitive is **GCC itself: the thing being developed is a compiler, and a compiler is a
tool, so Nix pins it.** Putting it under Bender because it is "the work" would mean two pinning
systems with opinions about the same kind of object, which is how the two stop agreeing.

Standing answers to things that have been proposed and will be again:

- **A submodule for the GCC changes** — **yes, since 2026-12-07.** This reverses nothing below:
  the answers here are about *upstream RTL* and about *splitting our own project*, and neither
  describes a submodule holding the one thing we modify. What makes it work is that a submodule
  records an exact commit, so for our own fork it replaces a prose pin with an enforced one —
  whereas for CVA6 it would compete with Bender for the same job.
- **A submodule for CVA6** — still no, and for that reason. Two pinning systems with separate
  opinions, and Bender is what CVA6 already describes itself with.
- **Vendoring a copy of CVA6** — no. A copy has no upstream commit, so it defeats the pin, and it
  is how a local modification stops being visible as one.
- **Nix pinning the RTL as well as the tools** — no. It would work, and it would put the same
  commit identifier in two files with no mechanism keeping them equal.
- **Tracking `main` instead of a commit** — no. During integration, a break caused by someone
  else's push destroys the ability to attribute a regression to your own last change, which is
  the thing most worth protecting when the integration is the deliverable. Currency is a decision
  with a date on it, not a default.
- **A patch series in this repository instead of a fork** — considered, and reopenable. The fork
  was chosen because the flake then names two GCCs that differ only in source, which is what makes
  an A/B measurement mean anything, and because it keeps GPL-3.0-or-later source out of an
  Apache-2.0 tree. `docs/pins.md` records that publishing an exported series here is undecided.

## 3. Why the record exists before the code

Every document here was written before the thing it describes. `docs/microarchitecture.md`
precedes any `openhw-cv64a6s.md`; `docs/methodology.md` precedes any measurement; `docs/lms.md` precedes
any pass. This is deliberate, for three reasons that have each already paid off in the writing:

1. **The first entry sets the pattern every later one copies.** A policy written after the fifth
   `define_insn_reservation` is a description of five accidents.
2. **Writing the microarchitecture down found things.** The five RTL parameters the target's
   `march` string does not expose (`docs/isa-profile.md` §3), the ALU bypass being an *ordering*
   property rather than a latency (`docs/gcc-deliverable.md` §4), `SpeculativeSb` being derived
   rather than configured, and `RASDepth = 2` — none of these would have surfaced from writing a
   pipeline model first and measuring afterwards. They surfaced from having to cite a file for
   every claim.
3. **It makes being wrong cheap.** Two thirds of `docs/gcc-deliverable.md` §3 is marked **open**
   because it is not known yet. A table with honest holes in it is more useful than a complete
   table that is quietly guessed, and it says what to measure next.

The corollary is a rule, not a style: **every document ends with what in it is unverified.** A
document whose last section is missing is claiming more than it has.

## 4. Why every claim cites a file and a commit

The documents read like they are over-cited. `core/alu_wrapper.sv`, `passes.def:520`,
`modulo-sched.cc:347`, `common.opt:2908`. The reason is specific to this project rather than
general good practice:

- **Upstream is not what we build.** CVA6 is configured per target, and parameters that look
  settable are derived. `SpeculativeSb` is not in the target configuration at all — it follows
  `SuperscalarEn` in `build_config_pkg.sv`, and reading only `rtl_cfg_pkg.sv` gets it wrong. A
  claim about "CVA6" that does not name a target and a commit is usually false about both.
- **Published accounts of this core are stale.** The simulation flow is now `cook.py`, not
  `cva6.py` with `DV_SIMULATORS`; the cycle model is in-tree rather than something to request
  access to. Secondary sources were wrong about both.
- **A pin bump has to be auditable.** When CVA6 moves, the question is which claims are now
  suspect. A citation answers it; a paraphrase does not.

## 5. Why the gates are Python and nothing else

`ci/` holds two scripts, both standard library, and `.github/workflows/checks.yml` installs
nothing. Not building GCC, not running a simulator, not running a benchmark.

The gates check **the record's internal consistency**: that the pins agree across `Bender.yml`,
`flake.nix`, `flake.lock` and `docs/pins.md`, and that the documents' paths and `§N` references
resolve. That is the part that rots silently — a renamed section or an un-relocked flake breaks
nothing visible for months.

What that buys, concretely: a gate that needs a licence, a toolchain or a multi-gigabyte download
is one that gets disabled the first time it is inconvenient. These run on a clean runner in
seconds, so they stay on. **A check that only passes on one machine is a procedure, not a gate**,
and `docs/methodology.md` §2 keeps Questa on that side of the line for the same reason.

Both gates have been negative-tested — made to fail on a drifted pin, a stale lock and a dead
glossary entry — because a gate that has only ever passed is not known to work.

## 6. Why no measurement is committed

No logs, no cycle counts, no result files; `.gitignore` excludes them. Measurements belong in
documents, with the pin, the target, the simulator and the toolchain that produced them stated
next to the number.

The reason is `docs/methodology.md` §4: a CVA6 bump, a Verilator bump, a target change, an
`-march` change or a baseline GCC bump each invalidate every number measured before it. A
committed log carries none of that context and is indistinguishable from a current one. A number
in a document with its conditions beside it either still holds or visibly does not.

This is also why **a pin bump is always its own commit**, never folded into a codegen change: a
regression has to be attributable to the integration or to the bump, never to both.

## 7. One home for each thing

The documents cross-reference heavily and repeat almost nothing. `docs/isa-profile.md` §3's
finding is stated once and cited from three places; the pairing table lives only in
`docs/microarchitecture.md` §3.

The alternative — restating a fact wherever it is relevant — produces copies that diverge, and the
reader cannot tell which is current. `ci/check-docs.py` enforces the references this costs, so a
renamed section fails a gate instead of leaving a dangling pointer.

The same rule puts `scripts/isa-profile.py` where it is: the ISA profile is stated by upstream in
`isa.yml` and `spike.yaml`, so the script **reads those files** rather than restating their
contents. `--compare-rtl` reproduces `docs/isa-profile.md` §3's table from the pinned files, so
the document can be wrong and the tool will say so.

## 8. What would change the shape

Recorded so the layout can be argued with:

- **If the GCC changes need to be published as a series from here**, this repository gains a
  `patches/` directory and the fork becomes the development tree rather than the source of record.
  `docs/pins.md` holds that open.
- **If a second target joins** — a 32-bit superscalar, say — the single `profile_perf64_axi`
  assumption in `scripts/isa-profile.py` and `docs/microarchitecture.md` has to become a
  per-target structure. The script already takes `--target`; the documents do not.
- **If LMS turns out to need RTL changes** to be worth it, that is a fourth repository and not a
  directory here. This one would pin it.
- **If measurements become numerous enough** that prose stops holding them, they get a committed
  data file with the pin and toolchain as columns — but not before, because the schema would be
  guessed.
