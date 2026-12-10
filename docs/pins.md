# The pins, and why each one is where it is

**Status:** policy and record, 2026-12-06.

Three layers, nothing pinning the same thing twice:

| Layer | Pins | Lives in | Moves when |
| --- | --- | --- | --- |
| Nix flake | Verilator, Python, `dtc`, and what building GCC, binutils, newlib and Spike needs | `flake.nix` + `flake.lock` | an input is bumped deliberately and the gates still pass |
| Bender | CVA6, at an explicit commit — **as a statement, not as a build step** | `Bender.yml` | the pin is raised on purpose, with the reason in the commit message |
| Submodule | the GCC changes, at an exact commit | **`gcc/` in this repository** → `bddinechin/gcc`, branch `cva6-gcc` | a commit in the submodule, then a commit here recording it |

**Bender states the pin; it does not fetch anything.** Corrected 2026-12-07. `Bender.yml` is the
pin of record and `ci/check-pins.py` holds it equal to this document, but nothing here runs
`bender`: CVA6's own flow resolves its RTL dependencies through git submodules and patches
declared in `flows/repo_config/dependencies.yml` (`flows/recipes/git_dependencies.py`), and
`flows/recipes/verilator_testharness_comp.py` invokes `verilator` directly. The resolver had been
provisioned in the flake for a step that does not exist, and was removed — which also sidestepped
nixpkgs' bender 0.32.1 being broken twice over (its `cargo test` SIGSEGVs, and past that its
install phase fails on an empty shell-completion file). The CVA6 checkout is a plain clone at the
recorded commit, read-only, outside this repository.

**GCC is in a submodule, and that submodule *is* the pin.** Changed 2026-12-07, replacing a
three-repository arrangement that was too complicated for what it bought. A submodule records an
exact commit, so the GCC pin is now a git object that git itself enforces, rather than a line of
prose in this document that nothing checked. `ci/check-pins.py` asserts the recorded commit is the
one named below, using `git ls-tree` so the gate still works on a clone that skipped the
submodule.

Earlier versions of this document said GCC was pinned by the flake because "GCC is a tool, so Nix
pins it". That never actually happened — `flake.nix` was never wired to the fork, and the base
lived only in prose here. The submodule does the job the flake was supposed to do.

**Reading the record does not require downloading a compiler.** `git clone` alone gives the
documents in about 300 KB; `git submodule update --init --depth 1 gcc` fetches the tree when you
want to build, which is roughly 1.5 GB and unavoidably so — that figure *is* a depth-1 clone of
one GCC branch.

## The pins, as of 2026-12-06

| What | Pin | Why this one |
| --- | --- | --- |
| CVA6 | `openhwfoundation/cva6` @ `8a90a4833aa0884881d4c53ebf6fddeaff26c24f` (2026-12-05) | A branch head, because it has to be: the newest release is `v5.3.0` (2025-02-03) and `cv32a60x-v6.0.0` (2025-04-23), both older than the `profile_*` targets and the `cook.py` flow. An explicit commit, never the branch name |

**The CVA6 pin is the commit *plus* CVA6's own patch step, and that is not optional.**
`cook.py git-dependencies` applies `verif/patches/*.patch` to the submodules it checks out —
`hpdcache-bufferable-attribute.patch` among them, which touches 13 files and adds 65 lines to
HPDcache. `flows/recipes/git_dependencies.py` does it idempotently, so a second run is silent. The
consequence: a clean checkout of `8a90a483` that has *not* had `git-dependencies` run against it
has different RTL from the one every measurement in this repository used, and `git status` in the
pinned tree legitimately shows ` M core/cache_subsystem/hpdcache` as a result. That is expected,
not drift — but it means "at the pin" always means "at the pin, after `git-dependencies`".
| RTL target | `profile_perf64_axi` | `SuperscalarEn = 1`, 64-bit, 8 scoreboard entries, BTB present. Named to `cook.py` with `--target`; it is also a Bender target flag in CVA6's own `Bender.yml` |
| Verilator | **5.050**, via nixpkgs `ca62b9d68eb8` | CVA6 pins exactly this in `verif/regress/install-verilator.sh`. 5.050 lived in nixpkgs between `ca62b9d68eb8` (2026-07-15) and `bf22633f5b22` (2026-09-06); nixos-unstable is now at 5.054 and nixos-25.11 at 5.040, so neither channel reproduces it. Pinned apart from everything else, and bumped only when CVA6 bumps its own |
| nixpkgs | `nixos-unstable` | the only channel with a recent enough `pkgsCross.riscv64-embedded` GCC (16.2.0) to be a credible baseline, and it carries `bender` 0.32.1 |
| Baseline GCC | nixpkgs `pkgsCross.riscv64-embedded.buildPackages.gcc`, 16.2.0 | the A/B reference. CVA6's own CI uses a `gcc-15` reference toolchain for the same purpose (`flows/config/compiler.yml`); 16.2.0 is a release branch and closer to what the patch will be reviewed against |
| GCC upstream base | `gcc-mirror/gcc` @ `cfbb80afc7be9a447a175cb44ac74cd28ea08d8d`, `BASE-VER` 17.0.0 (2026-12-06) | the base of `cva6-gcc`. The fork's `master` was fast-forwarded to it from upstream — a fast-forward, so the fork's history carries no merge — and the branch was cut from there. **Trunk, not `lvx-gcc`**: see "Why `cva6-gcc` is cut from trunk" below |
| Target triple | **`riscv-none-elf`** | CVA6's `util/toolchain-builder/config/global.sh` sets `--target=riscv-none-elf`, and `flows/config/compiler.yml` agrees (`TARGET_TOOLCHAIN: "riscv-none-elf"`). **Not `riscv64-none-elf`**: `config.gcc` maps `riscv-*` to xlen=32, so this is a *multilib* toolchain defaulting to rv32 with the rv64 multilibs reached by `-march`. An earlier version of `scripts/` used `riscv64-none-elf` and baked `--with-arch` in, which was wrong on both counts |
| GCC | `gcc/` submodule at the commit `git ls-tree HEAD gcc` reports — `d87f378ac79518f8bdcefc8191263ea6f049cdad` as of 2026-12-07, on `cva6-gcc` | The pin is the submodule. binutils and newlib are *not* submodules: they are unmodified upstream, a tag already names a commit exactly, and submodules for them would add some 650 MB to every clone for no extra precision |
| binutils | **`binutils-2_46`**, deviating from CVA6's `binutils-2_41` | A deliberate correction, not a preference: CVA6's `gcc-master-baremetal.sh` pairs `GCC_COMMIT=master` with `binutils-2_41` (2023), and **that pairing cannot build**. GCC 17 emits `zca`/`zcd`/`zcf` in its `.attribute arch` string — the Zc\* extensions implied by `c` — and 2.41's assembler rejects them: `Error: unknown prefixed ISA extension 'zca'`, on every compilation. `bfd/elfxx-riscv.c` has no `zca` entry before 2.46. See "Two defects in CVA6's toolchain builder" below |
| newlib | `newlib-4.4.0` | `util/toolchain-builder/config/gcc-master-baremetal.sh` |
| GCC configure options | `--target=riscv-none-elf --enable-languages=c --disable-libssp --disable-libgomp --disable-libmudflap`, `CFLAGS=-O2` | `global.sh`'s `GCC_CONFIGURE_OPTS`, verbatim. **No `--with-arch`/`--with-abi`** — the arch comes from the target's `isa.yml` at compile time (`scripts/isa-profile.py`), not from the compiler's default, or the multilib is defeated |
| Spike | CVA6's vendored tree, `verif/core-v-verif/vendor/riscv/riscv-isa-sim` | `verif/regress/install-spike.sh` builds this one and it already captures the intended Spike configuration. The flake provides the build dependencies, not a Spike |

## Two defects in CVA6's toolchain builder, found by replicating it

Both were found by `scripts/build-toolchain.sh` building into a **clean** prefix, which is the
case upstream's own flow does not cover. Both are worth reporting to OpenHW alongside the tune
patch (`docs/gcc-deliverable.md` §5a puts CVA6 toolchain infrastructure in scope).

**1. `gcc-master-baremetal` cannot build.** It pairs `GCC_COMMIT=master` with `binutils-2_41`.
Current GCC emits `zca`/`zcd`/`zcf` in `.attribute arch`, and binutils 2.41 knows none of them, so
the assembler rejects every compilation with `unknown prefixed ISA extension 'zca'`. The config
pins GCC by *branch*, so this broke silently whenever GCC trunk started emitting the Zc names —
exactly the failure mode of tracking a branch rather than a commit (§"Bumping a pin"). Fixed here
by taking binutils 2.46; the real fix upstream is either a newer binutils or a pinned GCC commit.

**2. `build-toolchain.sh`'s stage order needs a pre-populated prefix.** It runs binutils → GCC
(`make all`) → newlib. But `libgcc`'s configure compiles a conftest including `<stdio.h>`, so with
no libc installed it fails with `cannot compute suffix of object files`. Their README sets
`INSTALL_DIR=$RISCV`, a prefix that in practice already holds a toolchain, which is why the bug is
latent. `scripts/build-toolchain.sh` uses the canonical four-stage bootstrap instead — binutils,
`all-gcc`, newlib, then the full GCC build — which **changes the order and not the configuration**:
same triple, same configure options, same multilibs, so nothing affecting code generation differs
from the compiler upstream's script would produce.

## Two things deliberately not pinned here

- **cvfpu**, `axi`, `common_cells`, `tech_cells_generic` — transitive through CVA6's own
  `Bender.yml`, which resolves them. Not pinned individually.
- **Questa and any other licensed simulator.** Verilator 5.050 is the instrument of record and
  the only simulator pinned here; nothing licensed runs in CI. Questa One may be available
  depending on where this repository is cloned, and where it is, it serves as a cross-check on the
  Verilator model rather than a substitute for it — `docs/methodology.md` §2 says what for. A
  licensed tool is a local installation with its own environment, so the flake provides everything
  else and the shell inherits it from the machine.

## Why `cva6-gcc` is cut from trunk and not from `lvx-gcc`

Decided 2026-12-06, and worth recording because the opposite was proposed first.

The fork already carries `lvx-gcc`, whose head commit is LMS work — so branching from it would
inherit the implementation that this project's LMS is meant to be a simplification of. That is a
real attraction and it was the wrong call anyway, for two reasons.

**The scheduling model comes first and has no LVX content in it.** `openhw-cv64a6s.md`, a `tune_info` and
one `RISCV_TUNE` line are additive against upstream (`docs/gcc-deliverable.md` §2). A branch
carrying `gcc/config/lvx` — 47 files — and sitting far behind trunk costs that work everything
and buys it nothing.

**Correction, 2026-12-06:** an earlier version of this paragraph said 953 commits behind, taken
from GitHub's `compare/master...lvx-gcc`. That figure is wrong. The merge base is `8351875a5e2`,
not the fork's old `master`, because `lvx-gcc` was branched from a different point — the real gap
was about 5300 commits. The number did not change the decision, but it was measured against the
wrong base and is recorded here because the compare endpoint will mislead the same way next time.
What mattered instead: only 34 of the branch's 599 commits touch any non-LVX file, which is why
the rebase onto `cfbb80afc7be` replayed with zero conflicts.

**The LMS refactor's deliverable is a patch series against trunk, not a branch state.** The plan
is to refactor LMS in `lvx-gcc` and promote its core to a target-independent pass. A branch does
not have to descend from `lvx-gcc` to receive a pass that lives in `gcc/` — it takes the series
when the series exists. So the dependency between the two lines of work is one-way and late, and
the branch topology should not encode it as a chain:

| Branch | Base | Carries | Submittable as |
| --- | --- | --- | --- |
| `cva6-gcc` | `master`, i.e. trunk at `cfbb80afc7be` | the scheduling model | its own series, alone |
| `lvx-gcc` | unchanged | the refactor, where the implementation and its six LMS tests live | the extracted generic pass, as a series against trunk |
| a third, later | `cva6-gcc` plus that series | CVA6S as the generic pass's second consumer | — |

`trunk` in the fork is a separate stale branch at `e64a38ccd203` (2026-08-02) and was left alone;
`master` is the one that was refreshed, since it is the fork's default and upstream's.

**Timing — superseded 2026-12-06.** This paragraph used to put the plan behind GCC's stage 1
(≈ April 2027, GCC 17 having been in general bugfixing since 2026-11-16). The recipient is now
the OpenHW Foundation (`docs/gcc-deliverable.md` §5a), and a patch applied by CVA6's
`toolchain-builder` has no release-cycle gate, so nothing here is sequenced around the GCC
calendar. The measurement work in `docs/methodology.md` now paces itself rather than a release
date. The stage calendar re-applies only to the two generic `sched-deps.cc` bug fixes, which go to
GCC directly and, being bug fixes, need no window anyway.

## Bumping a pin

1. `nix develop` — `bender` comes from the flake, so the resolver is the one CI runs.
2. Edit the one entry, with an explicit commit.
3. `bender update` only when you mean to move a pin; read the `Bender.lock` diff before
   committing it. An unexplained lock change is a finding, not noise.
4. `python3 ci/check-pins.py` — the pins recorded in this document, `Bender.yml` and `flake.nix`
   must agree. They are written in three places because three tools read them; the gate is what
   keeps the three equal.
5. One commit, with the reason for the new commit in the message — what it fixes or brings, not
   "bump deps". **A CVA6 bump invalidates every cycle count measured against the old pin**, which
   is the whole reason this is a separate commit from any codegen change.

## Open items

- `Bender.lock` does not exist yet; nothing has been resolved.
- `flake.nix` does not yet name the fork, so the two GCCs it is supposed to provide are still
  one. The branch exists and is at its base, so nothing has diverged yet to provide.
- **Licensing is unsettled.** The harness and documents here are Apache-2.0. The GCC changes are
  GPL-3.0-or-later by necessity and live in the fork, which keeps the two apart — but whether
  this repository should carry the exported patch series for publication, and under which
  licence, is not decided. GCC accepts DCO sign-off now, so no copyright assignment is needed.
