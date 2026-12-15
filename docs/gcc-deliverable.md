# The GCC change: what it is, and where it lives

**Status:** plan, 2026-12-06. GCC facts from `gcc-mirror/gcc` at
`8ec9415a039347fa72f4ebbd35cc565965fffbd9`, `BASE-VER` 17.0.0.

## 1. The gap

`gcc/config/riscv/riscv-cores.def` carries `RISCV_TUNE` entries for `generic`, `generic-ooo`,
`rocket`, `sifive-3/5/7-series`, `sifive-p400/p600/p550/p870-d`, `tt-ascalon-x/xg`, `thead-c906`,
`xt-c908/c908v/c910/c910v2/c920/c920v2/c9501fdvt`, `xiangshan-nanhu/kunminghu`,
`spacemit-x60/x100/a100`, `arc-v-rhx-100/rpx-100/rmx-100-series`, `mips-p8700`, `mips-i8500`,
`andes-23/25/45-series` and `size`.

**There is no CVA6 entry, and no `cva6*.md` pipeline model.** Compiling for this core today means
`-mtune=generic`, whose DFA is a one-wide machine. On a two-wide core with the pairing rules of
`docs/microarchitecture.md` §3, that is not a small inaccuracy — the scheduler has no
representation of the second slot at all.

So the work is additive against upstream rather than a change to anything, which is the easiest
kind of contribution to land.

## 1a. There is already a `cva6` tune patch, and it is instructive

**Found 2026-12-06.** CVA6 ships `util/toolchain-builder/gcc-cva6-tune.patch`, applied by hand per
its README (`cd src/gcc && git apply ../../gcc-cva6-tune.patch`). It adds `cva6.md`, a
`cva6_tune_info`, a `RISCV_TUNE("cva6", ...)` line and the enum/attr/include plumbing — so §2's
shape is confirmed a third time. It is **not** in GCC; it lives in the CVA6 tree and is applied
downstream.

It cannot be the starting point, for one hard reason and one soft one. Hard: it is written against
a GCC whose `enum riscv_microarchitecture_type` is `{generic, sifive_7}` and whose `riscv.md` tune
attribute is `"generic,sifive_7"` — GCC 13 vintage. Trunk has seventeen entries, so the patch does
not apply. Soft: `cva6.md` carries `FIXME use a realistic duration instead of 42` for both `idiv`
(42) and every FP operation (42), and its `cva6_tune_info` says `int_mul = 4` where its own DFA
says the multiply reservation is 2 — internally inconsistent, and both numbers disagree with the
RTL (`docs/microarchitecture.md` §4: one register stage, so 2).

But four things in it are worth more than the patch itself.

**It independently confirms three structural facts** read here from the RTL, by a different author
from a different direction:

| `cva6.md` | corresponds to |
| --- | --- |
| `(exclusion_set "cva6_load" "cva6_store")`, "Cannot use load and store units simultaneously" | the single LSU, `docs/microarchitecture.md` §3 |
| `(absence_set "cva6_store" "cva6_branch")`, "When a branch is used, then the store unit is locked" | `fus_busy[1].store` being set when slot 0 is `CTRL_FLOW`, §3 |
| `(exclusion_set "cva6_fpu" "cva6_alu2")`, "Using the FPU prevents from using alu2" | ALU1 sharing the FPU's writeback port, §2 |

**And it is empirical evidence for §4.** The ALU-ALU bypass is in the patch, commented out, with
the reason:

```
;; ALU-ALU forwarding is possible between integer instructions
;;(define_bypass 0 "cva6_int" "cva6_int")
;; Actually disabled as it decreases performance for now
```

That is exactly the failure §4 predicts for the naive representation: a bare `define_bypass 0`
between ALU types captures the latency and discards all three of the real conditions — direction,
adjacency, and the `cpop` exclusion — so the scheduler comes to believe every dependent ALU chain
is free and stops separating anything. Someone tried it and measured it losing. **§4's question is
therefore not academic, and option (1), a plain `define_bypass`, is already known to be wrong.**

**It also argues the naming decision.** `cva6.md` declares `cva6_issue1` and `cva6_alu2`
unconditionally, with `;; if superscalar` comments beside them — one automaton attempting to serve
both configurations, which means a scalar CVA6 gets a two-wide model. That is the failure mode
`openhw-cv64a6s` exists to avoid.

## 2. The three edits

| File | Edit |
| --- | --- |
| `gcc/config/riscv/openhw-cv64a6s.md` | new. The DFA: `define_automaton`, `define_cpu_unit` for the two issue slots, ALU0/ALU1, the single LSU, the single multiplier and the FPU; a `define_insn_reservation` per `type` attribute; `define_bypass` for the ALU0→ALU1 path |
| `gcc/config/riscv/riscv.cc` | new `static const struct riscv_tune_param openhw_cv64a6s_tune_info`, and `openhw_cv64a6s` added to `enum riscv_microarchitecture_type` |
| `gcc/config/riscv/riscv-cores.def` | `RISCV_TUNE ("openhw-cv64a6s", openhw_cv64a6s, openhw_cv64a6s_tune_info)`, and optionally a `RISCV_CORE` entry |
| `gcc/config/riscv/riscv.md` | one line: `(include "openhw-cv64a6s.md")` |

A `RISCV_CORE` entry is worth considering because the identifying values are known from
`config/target/profile_perf64_axi/spike.yaml`: `mvendorid` 1538 (`0x602`) and `marchid` `0x3`.
That is what `-mcpu=` and `--with-arch` native detection need.

**Confirmed against a working example, 2026-12-06.** A local GCC 14.2.1 tree (`~/kv4-csw/gcc`)
adds a `kalray_kv5` tune for a 4-issue in-order RV64G core, and its diff against pristine 14.2.0
is exactly this five-point shape and nothing more: `kalray-kv5.md` (108 lines),
`kalray_kv5_1_tune_info` in `riscv.cc`, one `RISCV_TUNE` line, the `riscv-opts.h` enum member, and
the `riscv.md` tune attribute plus `include`. So §2 is not inferred from reading the backend — it
is the established shape for adding a tune to it. That example adds **no** `RISCV_CORE` entry, so
it offers `-mtune=` and no `-mcpu=`; here we can do better, because the identity above is
published.

### Naming: decided

**`openhw-cv64a6s`** — file `openhw-cv64a6s.md`, pipeline-model enum `openhw_cv64a6s`, tune string
`"openhw-cv64a6s"`. Decided 2026-12-06; this document and the rest of the repository use it
throughout.

Two reasons, and the second is the substantive one:

1. **The form matches the backend.** Upstream's `riscv-cores.def` tune strings are
   lowercase-with-hyphens (`sifive-7-series`, `thead-c906`, `xt-c908`, `spacemit-x60`,
   `mips-p8700`, `arc-v-rhx-100-series`); the pipeline-model enum uses underscores; the `.md` file
   uses hyphens. `kalray-kv5.md` / `kalray_kv5` / `"kv5-1"` follows that. Every tune added to this
   backend since `thead-c906` also carries a vendor prefix, which a bare `cva6s` did not.
2. **The name carries the configuration, not the family.** `cv64a6` names the 64-bit CVA6 family,
   of which `SuperscalarEn` is set by 16 of 33 targets and unset by 17
   (`docs/microarchitecture.md` §1). A scalar `cv64a6` wants `issue_rate = 1` and one ALU — a
   different *DFA*, not merely a different `tune_info` — so one tune named for the family cannot
   serve both, and the superscalar configuration is the entire subject of this work. Hence the
   trailing `s`.

**`CVA6S` remains the name of the hardware**, and is not affected by this: the core configuration
is CVA6S, the GCC tune that targets it is `openhw-cv64a6s`, and `GLOSSARY.md` keeps them distinct.
This repository is called `cva6-perf`, which names the activity rather than the deliverable: by
volume it is a measurement harness whose output is a GCC patch, and nothing in it is specific to
GCC being the compiler measured.

## 2b. Written, 2026-12-06

`bddinechin/gcc` `cva6-gcc` commit `72c4539be` — `openhw-cv64a6s.md` (279 lines) plus the four
wiring edits of §2. What it does and does not claim:

**The co-issue restrictions are the deliverable.** Three rules are not expressible as a shared
unit and they are what distinguishes this from §1a's patch:

```
(absence_set "cv64a6s_alu0, cv64a6s_alu1" "cv64a6s_branch")
(absence_set "cv64a6s_st" "cv64a6s_branch")
(exclusion_set "cv64a6s_fpu" "cv64a6s_alu1")
```

A branch blocks an ALU operation *and* a store in the other slot, but not a load, a multiply or an
FP operation — so the first set names the ALUs and a store marker rather than everything.
`cv64a6s_st` is not a pipeline resource; it exists so that rule can name stores without naming
loads. The exclusion encodes ALU1 having no writeback port of its own. A CSR access reserves both
issue ports. (`absence_set` wants a **comma**-separated unit list; a space-separated one fails with
`unit 'a b' in absence set is not declared`, which reads like a declaration problem.)

**Latencies are marked structural or `PROVISIONAL`**, in the `.md` and in `tune_info` alike, since
the two are descriptions of one machine. §3's open rows are the provisional ones, and they are
conspicuous in the source rather than quietly plausible.

**The ALU bypass is deliberately absent**, for the reason §1a and §4 give jointly: it is an
ordering property, a type-keyed `define_bypass` discards all three of its conditions, and someone
has already measured that losing. `cpop` keeps its own reservation anyway so the bypass cannot
later be modelled as applying to it.

**Verified:** `pipeline-checker` passes; the `sched2` dump confirms the reservations are consulted
(`cv64a6s_issue`, `_alu`, `_lsu`, `_st`, `_branch` all appear); a loop with several memory
operations schedules differently from `-mtune=generic` at the *same instruction count*, so the
model changes ordering rather than selection; ten optimisation-level and tune combinations compile
and link without ICE. **Not verified:** that any of it is *faster*. No cycle has been measured, and
`docs/methodology.md` §1's baseline-against-baseline check has still not been run.

## 2c. Where the post-reload scheduler runs, and how wide its window is

Two separable decisions, both measured rather than argued, and both **open**.

### Widening the window: `-fsched2-use-superblocks`

`schedule_insns` calls `sched_rgn_init (reload_completed)`, and that parameter is
`single_blocks_p` — so the post-reload scheduler takes `find_single_block_region ()` and works one
basic block at a time. `-fsched2-use-superblocks` routes `rest_of_handle_sched2` to
`schedule_ebbs ()` instead, which gives extended basic blocks: a window wider than one block, but
**not** superblocks — no tail duplication, so no merged exits.

`docs/methodology.md` §3a measures it as worth 2,180 CoreMark ROI cycles to this tune against 592
to the compiler's default, which takes the model's advantage from 0.15% to 0.90%. That ratio is the
point: a dual-issue resource model can only pay where independent work is inside the issue window,
and a post-RA basic block in this code often holds none.

| for | against |
| --- | --- |
| Measured 3.7× more valuable here than to the default tune | **No backend in GCC sets this flag.** We would be first, and a reviewer will ask why |
| `riscv_option_override` already sets `param_sched_pressure_algorithm`, `param_sched_autopref_queue_depth`, `param_cycle_accurate_model` and `flag_fold_mem_offsets` through `SET_OPTION_IF_UNSET`, so the idiom is in the file | It changes a target-independent pass's behaviour from the backend, which is exactly the class of change §5a's inclusion test treats with suspicion |
| It is a one-line `SET_OPTION_IF_UNSET` gated on the tune, and a user `-fno-` still wins | One benchmark, one iteration. §4 of `docs/methodology.md` applies |

### Moving the pass: sched2 from machine-dependent reorg

A target may decline the generic post-reload scheduler and run it itself, later. The precedent is
not exotic:

- **c6x** needs no new hook at all. `c6x_option_override` saves `flag_schedule_insns_after_reload`
  into a file-static and zeroes the global; `c6x_reorg` then does its own scheduling and bundling.
  `flag_modulo_sched` is captured and zeroed the same way.
- **ia64** gates its own `ia64_reorg` on the saved flag, recomputing what it needs.
- **LVX** (`lvx-csw/lvx-gcc`, `gcc/config/lvx/lvx.cc:14133`) adds a `TARGET_DELAY_SCHED2` hook to
  `target.def`, which `pass_sched2::gate` consults, and then runs the whole late pipeline inside
  `lvx_machine_dependent_reorg`: `compute_bb_for_insn ()`, superblock formation for inner loops,
  LMS taking ownership of its blocks, `df_analyze`, register renaming through inner loops,
  `schedule_ebbs ()`, bundle debug fixup, and `variable_tracking_main ()` again.

**`pass_free_cfg` running first is not an obstacle.** It is undone by `compute_bb_for_insn ()`,
which is the first thing both `ia64_reorg` and `lvx_machine_dependent_reorg` do. The real cost is
the rest of the list: variable tracking has already run at its normal place, so a target that
reorders code afterwards has to re-run it, and `pass_late_compilation`'s own comment — *"No
target-independent code motion is allowed beyond this point"* — becomes a convention the target is
knowingly overriding rather than a wall.

**What this would be for.** Not the EBB window, which `-fsched2-use-superblocks` already buys at
the normal place. It is for ordering: a pass that must own blocks *before* sched2 sees them — LMS —
and a superblock former that must run after the generic post-RA passes have finished moving code.
That is precisely why LVX is built this way, and `docs/lms.md` §2 should be read against it rather
than in isolation.

**Which route for CVA6, if either.** The c6x form, because it needs no `target.def` change. A new
target-independent hook is the same class of change as the `reorder2_reconsider_disabled_bb_p` that
was removed from this branch, and §5a's test would reject it: nothing outside `config/riscv` should
move for a CVA6 tune unless the CVA6 microarchitecture cannot be described without it. Delaying
sched2 can be done entirely inside `riscv_option_override` and `riscv_reorg`, so it must be.

**Status: the first half is implemented, the second is not.**
`riscv_override_options_internal` implies `flag_sched2_use_superblocks` for this microarchitecture
when not optimising for size, through `SET_OPTION_IF_UNSET` so `-fno-sched2-use-superblocks` still
wins. `docs/methodology.md` §3a records the equivalence check: the backend default reproduces the
explicitly-passed flag in every field, and the `-fno-` path reproduces the compiler before the
change in every field. The `-Os` guard is there because `flag_schedule_insns_after_reload` is
`OPT_LEVELS_2_PLUS`, so sched2 does run at `-Os`, and the wider window costs about 1% of text.

**What a reviewer will still ask**, and the answer we have: no other backend sets this flag, and
ours is one benchmark at one iteration on one RTL configuration. That is an argument for measuring
a second workload before proposing it, not for leaving a measured 0.75% on the table meanwhile. It
is one gated line and reverts to a one-line deletion.

**The pass move stays unimplemented**, and has a precedent but no requirement until LMS exists.

## 3. `openhw_cv64a6s_tune_info`, field by field

The fields are `struct riscv_tune_param` at `riscv.cc:280`. Each value below is traceable to a
row of `docs/microarchitecture.md` §5; the ones marked **open** are not yet derivable from
anything read so far and must not be guessed into the first patch.

| Field | Value | From |
| --- | --- | --- |
| `issue_rate` | **2** | `NrIssuePorts = 2` |
| `int_mul` | **{2, 2}** | `core/multiplier.sv`: one register stage, unconditionally ready |
| `int_div` | **open** | `core/serdiv.sv` is iterative with an LZC-seeded counter, so latency is data-dependent. The field takes one number; which number needs a measured distribution |
| `fp_add`, `fp_mul`, `fp_div` | **open** | cvfpu at rev `3eb6afe`; latencies not yet read out |
| `branch_cost` | **open** | BTB 32, BHT 256 × 4-bit history, **`RASDepth = 2`**. The shallow RAS is the unusual part and the reason not to copy another core's value |
| `has_ras` | **true, with a caveat** | the RAS exists but is two deep, so it predicts returns correctly only to a call nesting of two. Setting it true is right; relying on it for inlining heuristics is not |
| `memory_cost` | **open** | D-cache 32 KiB/8-way, `MEM_HPDCACHE_AXI`, `NrLoadPipeRegs = 0` |
| `fmv_cost` | **open** | needs the cvfpu read-out |
| `use_divmod_expansion` | **open** | genuinely open, not merely unmeasured: a data-dependent divider changes the answer relative to a fixed-latency one |
| `overlap_op_by_pieces` | likely **true** | 128-bit (16 B) D-cache line, two-wide issue, one LSU. The one LSU is the argument against clustering, so this needs the measurement |
| `cpop`/`cpopw` reservation | **separate from the other ALU types.** The `kalray_kv5` model lumps `cpop` into one 1-cycle ALU group; CVA6S cannot, because `cpop` is excluded from the ALU bypass (`docs/microarchitecture.md` §2), so it needs its own reservation or the bypass gets modelled as applying to it |
| `fusible_ops` | **none initially** | fusion now lives in `gcc/config/riscv/riscv-fusion.cc`. No CVA6S fusion is known; inventing one before measuring is backwards |
| `function_align`, `jump_align`, `loop_align` | **open** | `FETCH_WIDTH = 64` with RVC means 2–4 instructions per fetch, so a loop crossing a fetch boundary may cost. Unmeasured |
| `int_reassoc_width` | **2** as a first value | two issue slots |
| `small_loop_unroll_*` | **open** | interacts directly with LMS (`docs/lms.md`); do not tune these before that pass exists |
| `vec_costs`, `vector_units`, `prefer_agnostic` | n/a | `RVV = 0` |

Two-thirds of the table is open. That is the honest state before any measurement, and it is why
`docs/methodology.md` comes before any of these values get written down.

## 3a. Three tunes, one pipeline model

Added 2026-12-07, in `cva6-gcc`. Load-to-use latency on CVA6 is a per-target RTL parameter rather
than a microarchitectural property (`docs/microarchitecture.md` §5a), so one tune cannot serve
every superscalar configuration:

```
RISCV_TUNE("openhw-cv64a6s",     openhw_cv64a6s, openhw_cv64a6s_tune_info)      /* NrLoadPipeRegs 0, latency 2 */
RISCV_TUNE("openhw-cv64a6s-lp1", openhw_cv64a6s, openhw_cv64a6s_lp1_tune_info)  /* 1, latency 3 */
RISCV_TUNE("openhw-cv64a6s-lp2", openhw_cv64a6s, openhw_cv64a6s_lp2_tune_info)  /* 2, latency 4 */
```

All three share **one** pipeline model, as `sifive-p550` and `sifive-p870-d` share `sifive_p600`'s.
They differ in a single new `riscv_tune_param` field, `load_latency`, which the existing
`TARGET_SCHED_ADJUST_COST` hook applies as a correction against
`OPENHW_CV64A6S_DFA_LOAD_LATENCY` — a constant defined beside the tune parameters so the `.md` and
the cost model cannot drift apart. Only true data dependences are adjusted; an anti- or
output-dependence on a load does not wait for its data.

The variants are written out as **full positional initialisers**, as every other tune in the
backend is. A `constexpr` copy-and-override was tried first and removed: it saved 48 lines of
duplicated defaults and cost a construct no reviewer of this file would expect to meet. Moving
`load_latency` to sit beside `memory_cost` meant adding one positional entry to all 24 existing
initialisers, which is mechanical and reviewable in a way the helper was not.

**Open, and newly so: whether the base tune's `load_latency = 0` is right.** `0` means "take the
DFA's 2", which is what the pinned RTL does. `docs/methodology.md` §3a sweeps all three tunes
against all three RTL latencies and finds the best model says **3** at both load-to-use 2 and 3 —
4.829 against the accurate model's 4.788 on the pin — while over-stating by two is worse than by
one, and at load-to-use 4 the model stops mattering at all.

The mechanism is slack rather than accuracy: a modestly pessimistic latency hoists loads further
from their uses, and the stalls that avoids outweigh the co-issue it costs. **An accurate latency
is therefore not the latency that schedules best**, which makes this a question rather than a
default.

Three reasons not to act on it yet. It is **one benchmark**, and CoreMark's hot kernel is a
three-deep pointer chase that weights load latency unusually heavily — Embench is the instrument
that would settle it (`docs/methodology.md` §2). It would mean **shipping a tune that states
something false about the hardware**, which a reviewer is entitled to object to even if it is
faster, so the justification would have to be the measurement and labelled as such in the source.
And the honest form of the change might not be `load_latency` at all but a scheduler-pressure
parameter, since what is wanted is slack rather than a wrong latency.

**And `branch_cost` has now produced the same shape**, which is why this is framed as one question
rather than two. `docs/methodology.md` §3a sweeps it: the hardware's mispredict penalty is about
six cycles, which argues for a high value, while CoreMark is fastest at **1**, the value that most
suppresses if-conversion. Both hold, because `BRANCH_COST` is consulted only where GCC *believes*
a branch is unpredictable, and this core's 256-entry PH_BHT reads CoreMark's branches better than
GCC's profile-less heuristic does. 2 through 6 are indistinguishable and not even monotonic, so
the 3 that stood here was a guess inside that band; **the tune now carries 1**, which is the only
value the sweep supports, with the one-workload caveat recorded in the source beside it.

Two fields, then, where **the accurate number and the best-scheduling number differ, and in both
cases because GCC is reasoning about a machine property it cannot observe** — slack before the
load, predictability at the branch. `branch_cost` has since been set to 1 on CoreMark's evidence;
`load_latency` has not been touched.

**Embench has since been run, and it bears on how much to trust either.** `docs/methodology.md`
§3a covers 18 of its 19 benchmarks and finds CoreMark over-stating one quantity — the break-even
for a load-pipe register — by a factor of **1.8**. That quantity is not `branch_cost` or
`load_latency`, so neither is refuted. But it is a measured example of how large a single
benchmark's error can be, and it is the honest thing to put beside a tune field that was set from
CoreMark alone. The remaining work on both fields is to sweep them across those 18 rather than
across one.

**What this approach cannot do, and it is worth knowing before relying on it.** Store occupancy
lives in the `.md` reservation, which `genautomata` fixes at build time; no runtime hook lengthens
a unit reservation. A configuration with `NrStorePipeRegs != 0` therefore needs its own
reservations and a second microarchitecture enum value, sharing the rest through a multi-valued
`eq_attr`. Latency is correctable after the fact; occupancy is not.

## 4. The hard part: the ALU bypass is an ordering property

`define_bypass` expresses "a result from insn A reaches insn B in N cycles". The CVA6S ALU bypass
is not that. From `docs/microarchitecture.md` §2–§3, it fires only when:

- both instructions are ALU ops, and neither is `cpop`/`cpopw`; **and**
- the producer is in slot 0 and the consumer in slot 1 — there is no reverse path; **and**
- they are adjacent, i.e. actually issued as a pair.

A `define_bypass` with a latency of 0 between ALU types captures the *latency* and loses all three
conditions, so the scheduler would believe any dependent ALU pair is free in either order. The
candidate answers, none chosen yet:

1. `define_bypass` with a `guard` function that checks the producer/consumer types and excludes
   `cpop` — captures two of the three conditions, still not the ordering.
2. `TARGET_SCHED_REORDER` / `TARGET_SCHED_REORDER2` to bias the ready list so the producer is
   emitted first when both are ALU ops. This is where the ordering condition can actually live.
3. Two reservation classes for ALU ops — one for slot 0, one for slot 1 — so the automaton itself
   distinguishes the slots, and let `define_bypass` apply only between them.
4. **`TARGET_SCHED_MACRO_FUSION_PAIR_P`**, reusing the fusion machinery RISC-V already has in
   `riscv-fusion.cc`. `target.def` documents the hook as putting the pair "into a sched group" so
   they "will not be scheduled apart" (`SCHED_GROUP_P (insn) = 1`, `sched-deps.cc:2872`/`:2881`),
   consulted when both insns are `single_set` — which two ALU ops are. The construct is **not**
   macro-op fusion in hardware terms (`docs/microarchitecture.md` §2 sets out why: two issue
   slots, two scoreboard entries, two writebacks, the producer's `rd` actually written), but it is
   fusion-shaped from the scheduler's side, and this hook is GCC's existing way to say "keep these
   two adjacent because the hardware rewards it".

(3) is the most faithful and the most likely to deadlock the automaton if written carelessly; (4)
is the cheapest and reuses machinery that already exists. This
is the main design question in `openhw-cv64a6s.md` and should be settled with the pipeline checker and a
hand-written micro-benchmark before anything else in §3 is filled in.

Option (4) deserves a caveat the others do not: `SCHED_GROUP_P` is a *hard* constraint, so the
scheduler then cannot separate the pair even where separating them pays — slotting a load between
them, say. Real fusion makes a pair unconditionally cheaper, so gluing it is always safe; this
bypass pays only if the pair co-issues, and §3's pairing table has cases where it will not. How
often that over-constraint costs more than the bypass gains is unmeasured.

### The cheap bypasses to not forget

Separate from §4's hard question, and taken from the `kalray_kv5` example: all three of its
`define_bypass` entries have one form — producer → **store**, guarded by
`riscv_store_data_bypass_p`:

```
(define_bypass 2 "kalray_kv5_load" "kalray_kv5_store" "riscv_store_data_bypass_p")
```

A store needs its *data* operand a cycle later than its address, so the producer→store latency
drops by one. A standard idiom, applies to CVA6S unchanged, costs three lines, and is independent
of everything hard here. Worth writing first, so the DFA is doing something useful before §4 is
settled.

**It is also the same question the modulo scheduler asks.** `docs/lms.md` §6 records the
constraint from the LVX engine: a modulo scheduler derives RecMII from its arc set up front, so a
latency that only improves when the pair lands adjacently cannot live in the arcs — it must either
be modelled pessimistically and collected as a bonus at emission, or modelled optimistically with
adjacency as a *constraint* an ordering stage guarantees. Option (3) here, separate reservation
classes per slot, is the one that composes with the optimistic choice there, because it makes the
slot distinction visible to the automaton rather than to a guard. Settling §4 one way and
`docs/lms.md` §6 the other way is the mistake to avoid.

## 5. The gate that is free

`gcc/config/riscv/pipeline-checker` is a stdlib-only Python script, new in GCC 2025–2026. It
parses a pipeline model and a base `.md`, computes the set of `type` attribute values in
`riscv.md`, subtracts the tune-independent ones, and exits 1 printing the ones the model fails to
consume:

```
$ gcc/config/riscv/pipeline-checker gcc/config/riscv/openhw-cv64a6s.md
All available types are consumed by the pipemodel.
```

An incomplete DFA silently falls back for the unmatched types, which is exactly the failure that
produces a plausible-looking but wrong schedule. Running this is one line in CI and needs nothing
licensed — see `.github/workflows/checks.yml`.

## 5a. Who this is for, and the test for what goes in

**Decided 2026-12-06. The recipient is the OpenHW Foundation, not the GCC project.** That is a
change of plan and it changes several things recorded earlier in this repository.

**It fits what OpenHW already does.** CVA6 carries `util/toolchain-builder/gcc-cva6-tune.patch`
and applies it downstream by hand (§1a), to whatever GCC the toolchain builder fetches — the
`gcc-master-baremetal` config tracks `master`. So the natural deliverable is a patch set
contributed to the CVA6 repository, superseding that patch, and it does not wait on anything.

**The biggest consequence: the GCC release calendar stops governing.** Earlier versions of these
documents put the whole plan behind GCC's stage 1 (≈ April 2027) because a new `-mtune` and a new
target-independent pass are both new functionality. A downstream patch applied by
`toolchain-builder` has no such gate. Upstreaming remains desirable and the work should stay in a
shape that permits it, but it is no longer the critical path, and no part of the plan should be
sequenced around it.

### The inclusion test

**A change goes in only if CVA6 needs it.** Concretely: it describes CVA6's microarchitecture, or
it is an optimization that directly targets that microarchitecture — superblock scheduling and
modulo scheduling being the two named examples. Everything else is somebody else's patch.

Applied to what is already decided:

| | |
| --- | --- |
| **In** — `openhw-cv64a6s.md`, `openhw_cv64a6s_tune_info`, the `RISCV_TUNE` line, the enum, the `include` | they *are* the microarchitecture description |
| **In** — a `RISCV_CORE` entry with CVA6's `mvendorid`/`marchid` | identifies the core; §2 |
| **In** — superblock scheduling enablement | an optimization targeting a two-wide in-order machine; `docs/lms.md` |
| **In** — modulo scheduling, *including* the target-independent core it requires | the borderline case, and it resolves inwards: CVA6 cannot have modulo scheduling without a pass to do it. But it goes in as *the minimum CVA6 needs*, with every hook justified by a CVA6 requirement and no residue from the target it was extracted from (`docs/lms.md` §5) |
| **Out** — the LVX backend and anything under `gcc/config/lvx` | another target |
| **Out** — modifications to upstream's SMS (`modulo-sched.cc`, `ddg.cc`, the `-fmodulo-sched-*` flags, the `reorder2_reconsider_disabled_bb_p` hook) | CVA6 does not use SMS; it only has to coexist with it, which `docs/lms.md` achieves with the existing `BB_DISABLE_SCHEDULE` marker and no change to SMS at all. Removed from the KVX tree on 2026-12-06 for this reason |
| **Out** — the complex-number representation work (target hooks for complex RTL, `pass_remap_complex`, moving `pass_lower_complex` past the vectorizer) | nothing to do with CVA6. Removed from the KVX tree on 2026-12-06 |
| **In, conditionally** — a `safelen`/`ivdep` carrier across `pass_rtl_loop_done` | the one generic change this series plausibly needs. `passes.def:496` destroys `PROP_loops`, and the rebuild zeroes `safelen`, so **no post-RA pass can see an `ivdep`** — which means LMS refuses loops the user asserted safe (`docs/lms.md` §6). Infrastructure for a CVA6 optimization rather than a general nicety, so the test admits it. It should still be posted to GCC on its own merits, since the consumer need is general |
| **Out** — the two generic `sched-deps.cc` fixes (`spec_dependency_cache` NULL base, `add_dependence` calling `REGNO` on a non-register condition) | real bugs, and the second one does reach any target without condition codes. But they are on the `DO_PREDICATION` path, which CVA6 does not take. **These go to GCC directly, as their own bug-fix patches** — `docs/lms.md` notes they need no release-cycle window |
| **Out** — changing `RISCV_TUNE_STRING_DEFAULT` to this core | a vendor-toolchain decision, not a core description. A CVA6 SDK may want it; the contribution must not |

### The contribution should also fix how the patch is applied

Not a code change, but in scope and worth proposing alongside: today §1a's patch is applied by a
line in a README — `cd src/gcc && git apply ../../gcc-cva6-tune.patch` — against a GCC the
`gcc-master-baremetal` config tracks by *branch* (`GCC_COMMIT=master`). A patch applied by hand to
a moving target is a patch that silently stops applying, which is most of why the existing one is
stale.

Three small things would fix it, and all three are CVA6 infrastructure for the CVA6 tune:

1. a config pinning a GCC **commit** the patch is known to apply to, the way
   `gcc-14.1.0-baremetal.sh` pins `releases/gcc-14.1.0` rather than a branch;
2. `get-toolchain.sh` or `build-toolchain.sh` applying it, so it is not something a reader has to
   notice; and
3. a check that it applied — a patch that failed to apply currently produces a working toolchain
   with none of the tuning in it, which is the worst outcome available because every measurement
   taken with it looks valid.

(3) is the one that matters for this repository specifically: `docs/methodology.md` §1's A/B is
meaningless if the "tuned" arm silently has no tuning. Verifying it is why
`scripts/isa-profile.py` prints the `-mtune` it expects.

There is now a document enumerating the alternative: the `lvx-gcc` work keeps
`lvx-csw/docs/gcc-upstream-candidates.md`, ten generic GCC changes with the fault, why no in-tree
target hits it, pin status and a posting order. **That is the list to read before deciding what
this series carries**, and the default answer for every item on it is "to GCC directly, not through
OpenHW" — the `safelen` carrier being the exception above.

The test has teeth in one direction worth stating: **it is not "everything we have that works".** A
patch set containing a second target, a reworked SMS and a complex-number rewrite is not a CVA6
contribution with extras, it is four contributions a reviewer has to separate — and the reviewer
here is a foundation that has to maintain whatever it takes.

### What this does not change

The naming (§2a) stays `openhw-cv64a6s`. The vendor prefix is arguably redundant in OpenHW's own
repository, but the family-against-configuration argument is unaffected by who receives it, and
keeping an upstream-shaped name costs nothing and avoids a rename if the work is ever submitted to
GCC. The `s` still carries the configuration.

## 6. Where the source lives

**`bddinechin/gcc`, branch `cva6-gcc`**, a fork of `gcc-mirror/gcc` with the upstream base recorded
in `docs/pins.md`. Rebased onto a new base, never merged from it: a fork whose history is a
sequence of merges cannot answer "what have we actually changed", which is the one question a
fork exists to answer and the one a patch reviewer asks first.

This repository pins that fork in `flake.nix` and holds no GCC source. The two reasons:

- The flake names **two** GCCs, baseline and fork, differing only in source. That is what makes
  an A/B measurement meaningful, and it only works if the fork is a pin like any other.
- GCC is GPL-3.0-or-later; the harness here is Apache-2.0. Keeping them in separate repositories
  keeps that boundary where it is visible.

**The deliverable to OpenHW is an exported patch set**, in the shape their
`util/toolchain-builder/gcc-cva6-tune.patch` already has — so §5a's recipient decision settles
what `docs/pins.md` previously left open about publishing a series here: the series is the
product, and the fork is where it is developed. Note that CVA6's repository is Apache-2.0 while a
GCC patch is GPL-3.0-or-later; the existing patch sits there on exactly that footing, so the
precedent is theirs and established.

GCC accepts DCO sign-off, so no copyright assignment is needed should any of it also go upstream.

## 7. Open items

- Nothing in §3 marked **open** has been measured.
- The ALU-bypass representation (§4) is undecided and blocks the rest.
- The branch `cva6-gcc` does not exist yet, and its base is undecided — `docs/pins.md` records
  the two candidates. `flake.nix` does not yet name the fork at all.
- Whether to submit as one `-mtune=openhw-cv64a6s` patch or split the DFA from the tune parameters. Upstream
  convention is one series; the DFA is reviewable on its own and the tune values are not, since
  they rest on measurements made with it.
