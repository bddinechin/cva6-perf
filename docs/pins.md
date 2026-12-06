# The pins, and why each one is where it is

**Status:** policy and record, 2026-12-06.

Three layers, nothing pinning the same thing twice:

| Layer | Pins | Lives in | Moves when |
| --- | --- | --- | --- |
| Nix flake | Verilator, `bender`, the baseline GCC, Python, Spike's build dependencies | `flake.nix` + `flake.lock` | an input is bumped deliberately and the gates still pass |
| Bender | CVA6, at an explicit commit | `Bender.yml` | the pin is raised on purpose, with the reason in the commit message |
| Fork | the GCC changes | `bddinechin/gcc`, branch `cva6-gcc` | a rebase onto a new upstream base, as its own piece of work |

**GCC is a tool, so Nix pins it — not Bender.** That is the one place this repository's shape is
not obvious: the thing being developed is a compiler, and the layering rule still puts it with
the compilers rather than with the RTL. The flake therefore names two GCCs, the baseline and the
fork, and they differ only in source.

## The pins, as of 2026-12-06

| What | Pin | Why this one |
| --- | --- | --- |
| CVA6 | `openhwfoundation/cva6` @ `8a90a4833aa0884881d4c53ebf6fddeaff26c24f` (2026-12-05) | A branch head, because it has to be: the newest release is `v5.3.0` (2025-02-03) and `cv32a60x-v6.0.0` (2025-04-23), both older than the `profile_*` targets and the `cook.py` flow. An explicit commit, never the branch name |
| RTL target | `profile_perf64_axi` | `SuperscalarEn = 1`, 64-bit, 8 scoreboard entries, BTB present. A `bender` target flag in CVA6's own `Bender.yml`, so Bender selects it |
| Verilator | **5.050**, via nixpkgs `ca62b9d68eb8` | CVA6 pins exactly this in `verif/regress/install-verilator.sh`. 5.050 lived in nixpkgs between `ca62b9d68eb8` (2026-07-15) and `bf22633f5b22` (2026-09-06); nixos-unstable is now at 5.054 and nixos-25.11 at 5.040, so neither channel reproduces it. Pinned apart from everything else, and bumped only when CVA6 bumps its own |
| nixpkgs | `nixos-unstable` | the only channel with a recent enough `pkgsCross.riscv64-embedded` GCC (16.2.0) to be a credible baseline, and it carries `bender` 0.32.1 |
| Baseline GCC | nixpkgs `pkgsCross.riscv64-embedded.buildPackages.gcc`, 16.2.0 | the A/B reference. CVA6's own CI uses a `gcc-15` reference toolchain for the same purpose (`flows/config/compiler.yml`); 16.2.0 is a release branch and closer to what the patch will be reviewed against |
| GCC upstream base | **undecided**; `gcc-mirror/gcc` @ `8ec9415a039347fa72f4ebbd35cc565965fffbd9`, `BASE-VER` 17.0.0 (2026-12-06) is trunk at the time of writing, and the fork's own `master`/`trunk` sit at `e64a38ccd203` (2026-08-02) | the base for the `cva6-gcc` branch. See § below: the fork also carries `lvx-gcc`, which already has the LMS work to simplify from |
| Spike | CVA6's vendored tree, `verif/core-v-verif/vendor/riscv/riscv-isa-sim` | `verif/regress/install-spike.sh` builds this one and it already captures the intended Spike configuration. The flake provides the build dependencies, not a Spike |

## Two things deliberately not pinned here

- **cvfpu**, `axi`, `common_cells`, `tech_cells_generic` — transitive through CVA6's own
  `Bender.yml`, which resolves them. Not pinned individually.
- **Questa and any other licensed simulator.** Verilator 5.050 is the instrument of record and
  the only simulator pinned here; nothing licensed runs in CI. Questa One may be available
  depending on where this repository is cloned, and where it is, it serves as a cross-check on the
  Verilator model rather than a substitute for it — `docs/methodology.md` §2 says what for. A
  licensed tool is a local installation with its own environment, so the flake provides everything
  else and the shell inherits it from the machine.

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
- **The base of `cva6-gcc` is undecided**, and it is not a cosmetic choice:

  | Base | For | Against |
  | --- | --- | --- |
  | the fork's `master`/`trunk`, `e64a38ccd203` | close to submittable; nothing foreign in the tree | four months behind upstream trunk, and carries no LMS to simplify from |
  | `lvx-gcc`, `3bad0841c4a9` | **already has the LVX LMS**, which is the thing being simplified | 599 commits ahead and **953 behind** `master`, 109 files changed, and a whole `gcc/config/lvx` backend that cannot go upstream with a RISC-V `-mtune` |

  The branch does not exist yet and `flake.nix` does not name the fork, so nothing depends on
  the answer until it is given.
- **Licensing is unsettled.** The harness and documents here are Apache-2.0. The GCC changes are
  GPL-3.0-or-later by necessity and live in the fork, which keeps the two apart — but whether
  this repository should carry the exported patch series for publication, and under which
  licence, is not decided. GCC accepts DCO sign-off now, so no copyright assignment is needed.
