# The ISA profile, and running the ISS against it

**Status:** record and procedure, 2026-12-06. Facts from `openhwfoundation/cva6` at
`8a90a4833aa0884881d4c53ebf6fddeaff26c24f`, target `profile_perf64_axi`.

The requirement is to check the correctness of GCC extension work against an ISS configured to
the CVA6 extension profile — not to a permissive superset. The distinction is the whole point:
**an ISS run with a superset ISA silently accepts a compiler that emits out-of-profile
instructions**, which is precisely the bug class an ISS is supposed to catch.

## 1. Upstream already states the profile, per target, in two machine-readable files

This does not need to be derived from the RTL parameters. Each target directory carries both:

| File | What it is | Read by |
| --- | --- | --- |
| `config/target/<target>/isa.yml` | the `march`/`mabi` pair the software must be built with | `flows/utils/target_config.py:235` (`read_config_or_exit_isa`) |
| `config/target/<target>/spike.yaml` | the full Spike parameter tree — ISA, privilege modes, memory map, CSR masks | `flows/recipes/spike_run.py:108`, passed as `--param-file` |

For `profile_perf64_axi`, `isa.yml` is two lines:

```yaml
march: rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zbc_zbkb
mabi: lp64d
```

and `spike.yaml` carries the same string as both the top-level `isa:` and the `core_configs[0].isa:`,
with `priv: MSU`, `marchid_override_value: 0x3`, `mvendorid_override_value: 1538`, a 4 KiB boot ROM
at `0x1_0000` and 1 GiB of DRAM at `0x8000_0000`.

**So `isa.yml` is the single source of truth for `-march`, and `spike.yaml` is the same profile
expressed for the ISS.** Both are pinned by `Bender.yml`. `scripts/isa-profile.py` reads them and
prints the `-march`/`-mabi` for GCC and the Spike invocation, so the two can never drift in this
repository — and it diffs the two `isa:` strings against `isa.yml`, which is the gate that keeps
upstream's three copies equal.

## 2. How the ISS runs

Spike is **not** taken from nixpkgs. CVA6 vendors its own at
`verif/core-v-verif/vendor/riscv/riscv-isa-sim`, and `verif/regress/install-spike.sh` builds it
into `tools/spike` — the comment in that script is explicit that the vendored tree "already
captures the desired Spike config". The flake therefore provides Spike's *build dependencies*
(a host C++ toolchain, `dtc`, Boost, autoconf) and not a Spike.

`flows/recipes/spike_run.py` then invokes it as, in substance:

```
tools/spike/bin/spike --steps=2000000 --log-commits \
    --param-file config/target/profile_perf64_axi/spike.yaml <elf>
```

driven as `./cook.py spike-run --target profile_perf64_axi --testname <name>`, with the ELF built
first by `./cook.py sw-compile -t profile_perf64_axi -c <toolchain> --out <name> <sources>`. The
`-c` flag names a toolchain from `flows/config/compiler.yml`, which is where the GCC under test is
registered — see `docs/methodology.md`.

Two gotchas worth knowing before the first run:

- `spike.yaml`'s `core_configs[0].extensions:` is **`cv32a60x`** even for this 64-bit target. That
  names a Spike extension plugin, not the config; whether it is the right one for a 64-bit
  superscalar target is **unverified** and is the first thing to check if CSR behaviour disagrees.
- `flows/utils/tandem.py` exposes `spike_broken_extensions()`, and `spike_run.py:141` **disables
  the Spike run entirely** when the target's ISA names an extension on that list. A silently
  skipped ISS run reads as a pass. Check the log for the "Spike run disabled" message.

## 3. The finding: the hardware implements more than the profile declares

Comparing `rtl_cfg_pkg.sv` against `isa.yml` for this target, the RTL enables five things the
`march` string does not:

| RTL parameter | In `isa.yml`'s `march`? | Evidence it is really implemented |
| --- | --- | --- |
| `RVZiCond: bit'(1)` | **no** | `core/decoder.sv:1044-1058` decodes `czero.eqz`/`czero.nez`; `core/alu.sv:383-387` executes them |
| `ZKN: bit'(1)` | partly — `zbkb` only, no `zknd`/`zkne`/`zknh` | `core/aes.sv` exists and is instantiated |
| `RVZiCbom: bit'(1)` | **no** | — |
| `RVZicntr: bit'(1)` | **no** | — |
| `RVZihpm: bit'(1)` | **no** | — |

Consequences, in both directions:

- **For codegen: nothing.** Zicond is treated here as **not worth pursuing**, and this entry
  exists to record the discrepancy, not an opportunity. It has been tried before on other targets
  without helping, and the arithmetic on this one agrees: the select idiom is
  `czero.eqz t0,a,c` + `czero.nez t1,b,c` (these two pair, both being ALU ops) + `or rd,t0,t1`,
  which depends on both and so pairs with nothing useful — the ALU0→ALU1 bypass forwards one
  result, not two. Three instructions and two cycles against a branch that costs approximately
  nothing when the 256-entry/4-bit-history BHT predicts it. `min`/`max`/`abs`, the usual first
  customers for a conditional move, are already covered better by Zbb, which `march` does enable.
  **Nothing in this repository depends on Zicond.** `docs/lms.md` takes superblock loop bodies,
  formed by tail duplication, so if-conversion was never the mechanism it needed.

- **For correctness.** Because `spike.yaml`'s `isa:` matches `isa.yml`, the ISS is *stricter* than
  the hardware on these five points. That is the right default — it catches GCC emitting
  out-of-profile instructions — but it also means **evaluating Zicond requires extending both
  strings together**, and extending only `-march` produces an illegal-instruction trap in Spike
  that is a configuration artefact, not a compiler bug.

`scripts/isa-profile.py --compare-rtl` prints this table from the pinned files rather than from
this document, so it stays true across a pin bump.

## 4. Where the ISS sits in the loop

Correctness only. Spike is not cycle-accurate and nothing here pretends otherwise; cycle counts
come from Verilator or the Python model (`docs/methodology.md`). What the ISS answers:

1. does the ELF built by the GCC under test execute to completion under the target's own profile;
2. does it execute **without** an illegal-instruction trap, which is the out-of-profile check;
3. does its commit log agree with the RTL's. `--log-commits` exists for this, and CVA6's
   `flows/utils/tandem.py` is the step-and-compare side of it.

(3) is the strongest correctness signal available and costs one extra flag. It is also the only
one of the three that catches a GCC bug that produces a *valid* instruction sequence computing
the wrong thing.

## 5. Open items

- Whether `extensions: cv32a60x` is correct for a 64-bit target (§2).
- Whether CVA6's step-and-compare (`tandem.py`) is wired for `profile_perf64_axi` or only for the
  `cv32a6*` targets. Not checked.
- Nothing has been run. Every command in §2 is read from the recipe sources, not executed.
