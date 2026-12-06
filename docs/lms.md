# Late Modulo Scheduling on CVA6S

**Status:** plan, 2026-12-06. Written before any code exists, which is the right time: the
placement decision constrains everything after it. GCC facts are from `gcc-mirror/gcc` at
`8ec9415a039347fa72f4ebbd35cc565965fffbd9`, `BASE-VER` 17.0.0.

The goal is software pipelining of inner loops for CVA6S, late — after register allocation —
simplified relative to the LVX implementation. This document records what GCC already has, what
it does not, and the two decisions that are already settled.

## 1. What GCC has today, and why it is not LMS

GCC ships a Swing Modulo Scheduler in `gcc/modulo-sched.cc` (3386 lines), behind
`-fmodulo-sched`. Two properties of it as found:

**It is early, not late.** `pass_sms` is at `passes.def:520` — inside the loop-optimisation
region, *before* `pass_ira` (526) and `pass_reload` (527):

```
520:  NEXT_PASS (pass_sms);
521:  NEXT_PASS (pass_live_range_shrinkage);
522:  NEXT_PASS (pass_sched);
      ...
526:  NEXT_PASS (pass_ira);
527:  NEXT_PASS (pass_reload);
```

So the existing pass is EMS. It schedules pseudos, and it creates new ones: `generate_reg_moves`
inserts register copies to carry values whose lifetime exceeds the initiation interval, and
leaves the allocator to deal with the result. **Nothing about `-fmodulo-sched` becomes LMS by
being configured differently.** LMS is a new pass in a different place.

**It is gated on `doloop`.** `doloop_register_get` (`modulo-sched.cc:339`) returns NULL
immediately if `!targetm.code_for_doloop_end` (line 347), and `sms_schedule` bails at line 1473
with "SMS doloop_register_get failed". The RISC-V backend contains **zero** occurrences of
`doloop_end` — so `-fmodulo-sched` is a silent no-op on RISC-V today. Only ten targets in
`gcc/config` define the pattern, and the list is revealing: `ia64`, `c6x`, `arc`, `pru`, `v850`,
`bfin`, `pdp11`, `xtensa`, `arm/thumb2`, `aarch64`.

## 2. Two decisions, already settled

**The `doloop` gate is incidental, and we are not going to emulate it.** Line 350 of
`modulo-sched.cc` is, verbatim:

```c
/* TODO: Free SMS's dependence on doloop_condition_get.  */
```

That is upstream's own statement that the count register is an artefact of how SMS generates its
prologue, epilogue and kernel-only versioning — not something modulo scheduling requires. A
modulo scheduler that handles while-loops needs no trip count known at entry, so for a
while-loop-capable LMS the gate simply does not arise. The alternative — a `define_insn_and_split`
in `riscv.md` carrying a decrement-and-branch until a late split — is **available and would work**
(§3 shows the split point is already there), but it buys satisfying a gate we are not going to be
standing behind. Recorded as the fallback, not the plan.

**LMS goes immediately before `pass_split_before_sched2`.** The post-reload sequence already
provides everything the placement needs:

```
541:  NEXT_PASS (pass_thread_prologue_and_epilogue);   <- sets epilogue_completed
548:  NEXT_PASS (pass_regrename);                      <- du-chains over hard registers
553:  NEXT_PASS (pass_reorder_blocks);
      <- LMS here
554:  NEXT_PASS (pass_split_before_sched2);            <- the late split, already exists
555:  NEXT_PASS (pass_sched2);                         <- the DFA, openhw-cv64a6s.md
```

Three things fall out of this and are the reason for choosing it over any other post-RA slot:

- **The late split point is not something we add.** `pass_split_before_sched2` (554) is distinct
  from `pass_split_after_reload` (536), and `pass_thread_prologue_and_epilogue` (541) sits
  between them. So a pattern whose split condition is `reload_completed && epilogue_completed`
  survives the first split pass and expands at the second — the standard idiom, and exactly the
  "late split" needed if the fallback in §2 is ever taken.
- **`pass_regrename` has already run** and its machinery is reusable. `regrename.cc` builds
  def-use chains over *hard* registers and knows which are dead at each point. Post-RA modulo
  scheduling cannot create pseudos, so modulo variable expansion has to find free hard registers
  — and `regrename.h` already exposes the analysis that answers it. This is the single biggest
  reason LMS is cheaper post-`regrename` than anywhere earlier.
- **`pass_sched2` runs straight after**, with the CVA6S DFA. LMS produces the kernel; sched2
  schedules what LMS did not pipeline, using the same `openhw-cv64a6s.md` reservations. One machine model,
  two consumers.

### What GCC already provides for superblocks

Worth knowing before writing any region-walking code, because two of the three pieces exist:

| Piece | Where | State |
| --- | --- | --- |
| Superblock **formation** (tail duplication) | `gcc/tracer.cc`, `pass_tracer`, `-ftracer` | exists, but is a **GIMPLE** pass — it runs far before RA, and its traces reach RTL as ordinary CFG shape |
| Superblock **scheduling** post-RA | `gcc/sched-ebb.cc`, `schedule_ebbs()` | exists and is already wired in: `common.opt:2908` defines `-fsched2-use-superblocks`, and `sched-rgn.cc:3778` makes `pass_sched2` call `schedule_ebbs()` instead of `schedule_insns()` under it |
| Dependence analysis over a region | `gcc/sched-deps.cc` | shared by all the schedulers, reusable as-is |
| **Modulo** reservation table, II search over recurrences, kernel/prologue/epilogue, MVE, side-exit compensation | — | **none of it.** This is the pass |

So the region machinery is not the work. The work is the modulo part plus the compensation code,
and `sched-ebb.cc` is the model for how to walk the region post-RA.

## 3. What CVA6S specifically asks of the kernel

From `docs/microarchitecture.md`, the constraints that shape the scheduling problem — these are
what make this a different problem from pipelining for a VLIW:

| Constraint | Consequence for the kernel |
| --- | --- |
| Two issue slots, in order | II is bounded below by ⌈insns / 2⌉, and by the resource bound below |
| **One LSU** | II ≥ (loads + stores). This is usually the binding constraint in a pipelined loop, and it means memory operations, not ALU work, set II |
| One multiplier | II ≥ multiplies |
| Branch only in slot 0, and a branch blocks ALU and store in slot 1 | the loop-closing branch costs most of a slot. A kernel with an odd instruction count pays for it twice |
| ALU0 → ALU1 same-cycle bypass, **producer-first and adjacent only** | the one place a dependence costs 0 cycles instead of 1 — but it is an *ordering* property, so the kernel's intra-cycle operation order is load-bearing, not just its cycle assignment |
| Every other cross-slot RAW breaks the pair | a dependent pair in the same cycle is a stall unless both are ALU ops |
| An FP result in flight steals slot 1 | in an FP kernel the machine is effectively one-wide for integer address arithmetic. Do not count on folding pointer updates into FP cycles |
| `NrRgprPorts = 4` | two GPR sources per slot |
| No rotating registers | modulo variable expansion is unavoidable for any value live > II |

The ALU-bypass row is the one that distinguishes this target. A modulo scheduler normally emits a
cycle assignment and lets the slot assignment fall out; here the *order within the cycle* changes
the cost, so the slot assignment has to be part of the result.

## 4. What "simplified relative to LVX" is taken to mean

Recorded so it can be argued with rather than assumed:

- **Inner loops only**, no nested pipelining.
- **Superblock bodies**, not single basic blocks. A superblock — single entry, multiple exit,
  formed by tail duplication — is an acceptable loop body, so a loop with control flow in it is
  still a candidate. What is given up by having no predication is narrower than that: predication
  would allow merging *both* arms of a branch into one kernel (a hyperblock); tail duplication
  only puts the likely path in the kernel and leaves the unlikely one off-trace. So Zicond being
  worthless (`docs/isa-profile.md` §3) costs nothing here — if-conversion was never the
  mechanism.
- **Tail duplication is the only route to a superblock on current trunk, not one of two.**
  Verified 2026-12-06: `ftree-loop-if-convert` and `ftree-loop-if-convert-stores` are now
  `Common Ignore` in `common.opt:2044-2051` — *"Does nothing. Preserved for backward
  compatibility."* — with zero mentions left in `doc/invoke.texi`, and
  `pass_if_conversion::gate` is `return flag_tree_loop_vectorize || fun->has_force_vectorize_loops`
  with `execute` filtering further on `!loop->dont_vectorize`. **Tree if-conversion now exists
  only in service of the loop vectorizer.** It still opens at plain `-O2`, where the vectorizer is
  on, but `-O2 -fno-tree-vectorize` gets none at all, and there is no longer any way to ask for it
  on its own. This costs this project nothing — §4 never wanted if-conversion, and Zicond is
  declared worthless in `docs/isa-profile.md` §3 — but it closes an alternative a reader might
  otherwise assume is available, and it means control flow reaches RTL intact, which is what tail
  duplication needs anyway.
- **Side-exit compensation is the real cost**, and it is what scales with the number of exits. An
  exit taken from the middle of a pipelined kernel leaves in-flight future iterations that must be
  completed or undone in the off-trace block. This, not the scheduling, is where superblock modulo
  scheduling without predication gets expensive — **and it is already implemented** in `lvx-gcc`,
  whose suite carries `lms-exit-liveout.c` and `lms-exit-liveout-sink.c`. §5 revises the plan
  accordingly: this is not a problem to solve here.
- **No rotating registers**, so MVE by kernel unrolling, with the unroll factor driven by the
  longest lifetime over II.
- **No speculative loads**, so a while-loop kernel cannot hoist a load above the exit test
  without a safety argument. This is the main thing that limits II on a while loop here.

Each of these is a simplification that costs performance and is taken on purpose. Which of them
is the first to be worth reversing is a measurement, not a judgement.

## 5. Order of work, and where the implementation comes from

Revised 2026-12-06. This is not a from-scratch pass. **An LMS implementation already exists** in
`bddinechin/gcc` on branch `lvx-gcc`, as `gcc/config/lvx/lvx-lms.{cc,h}` registered through
`gcc/config/lvx/lvx-passes.def`, with six test cases under `gcc/testsuite/gcc.target/lvx/`. It
also patches three generic files — `gcc/haifa-sched.cc`, `gcc/modulo-sched.cc`,
`gcc/sched-deps.cc` — so it already leans on the shared scheduler infrastructure rather than
duplicating it.

The plan is therefore to **refactor that implementation and promote its core to a
target-independent pass**, with CVA6S as the second consumer. The order:

1. `openhw-cv64a6s.md` and `openhw_cv64a6s_tune_info` first (`docs/gcc-deliverable.md`), on `cva6-gcc`. LMS consumes
   the DFA; a modulo scheduler against a wrong machine model produces a confidently wrong II. This
   is also where the hook requirement in §6 gets discovered rather than guessed.
2. The measurement loop standing up (`docs/methodology.md`), with a baseline recorded. An II
   improvement that does not show up in `mcycle` is the normal outcome on a machine with one LSU,
   and there is no way to know that without the baseline.
3. The refactor, in `lvx-gcc`: split the core out, leaving a hook surface.
4. CVA6S as the generic pass's second consumer.

**Why that order is structural and not just a preference.** A pass extracted from one target is
target-independent by assertion; the hook surface is discovered by a second consumer. CVA6S is an
unusually good second consumer because it differs from LVX on exactly the axes a modulo
scheduler's target dependence lives on: no predication, no rotating registers, asymmetric issue
slots, one LSU.

### Where the hook boundary probably falls

Read off the existing suite's names, so this is a hypothesis with evidence rather than a guess:

Corrected 2026-12-06 against the implementation rather than inferred from filenames, which got
one of three wrong:

| `lvx-gcc` test | Side of the boundary |
| --- | --- |
| `lms-exit-liveout.c`, `lms-exit-liveout-sink.c` | **generic** — exit live-out sets and the drain copies |
| `lms-index-iv.c` | **generic** — an anti-dependence between instances one iteration apart |
| `lms-tie-wraps.c` | **generic** — a tied operand whose union wraps the back edge, which LVX refuses |
| `lms-wide-halves.c` | **generic mechanism, LVX-specific test.** A multi-register value whose halves are defined separately must not be held as one range, or the store's read orders before the next iteration's load. The test needs 256-bit vectors; CVA6S wants a **register-pair analogue** covering the same mechanism |
| `sched-predication-spec-cache.c` | **neither — it is not LMS at all.** See below |

`sched-predication-spec-cache.c` was read here as the clearest LVX-side hook. That was wrong. It
pins two independent **bug fixes in generic `gcc/sched-deps.cc`**, and it sits under
`gcc.target/lvx` only because LVX is the last target setting the flag combination that reaches
them — c6x was the other user and is gone:

1. `change_spec_dep_to_hard` clears a bit in `spec_dependency_cache`, which is allocated only
   under `DO_SPECULATION`. Under `DO_PREDICATION`, `dep_spec_p` counts a `REG_DEP_CONTROL`
   dependence as speculative and `update_dep` can turn one into a `REG_DEP_ANTI` — so the cache is
   reached with a NULL base, and `sched2` segfaults.
2. `add_dependence` calls `REGNO` on a condition that need not be a register.

**Correction, 2026-12-06.** This document previously said the second one hits "any target without
condition codes, RISC-V included". That is wrong, and `sched-deps.cc` on trunk settles it: the
first three lines of `add_dependence` are

```c
  if (dep_type == REG_DEP_CONTROL
      && !(current_sched_info->flags & DO_PREDICATION))
    dep_type = REG_DEP_ANTI;
```

so without `DO_PREDICATION` the dependence is demoted *before* the `REG_DEP_CONTROL` block that
contains the faulting `REGNO`. Both faults are therefore reachable only with predication enabled.
"Any target without condition codes" describes who hits it **among targets that enable
predication** — a non-register condition is what such a target has instead of a condition-code
register — not a wider set. CVA6 does not enable it, so neither fault reaches us, and
`docs/gcc-deliverable.md` §5a is right to put both out of this series.

Both are generic bug fixes, so they are **postable now and are not stage 1 material** — they do
not wait on the LMS promotion or on April 2027. This is the one piece of the whole plan with no
scheduling constraint on it.

Two more hooks are implied by §3 rather than by a test: **how a register is acquired for modulo
variable expansion** (RISC-V has `regrename.cc`'s du-chains over hard registers and nothing else),
and the intra-cycle ordering in §6.

### Coexisting with SMS: decided, and the mechanism already exists

Decided 2026-12-06. **CMS does not replace, extend or deprecate `modulo-sched.cc`.** The two
coexist, and the one invariant is that *SMS and CMS are never both active on a given loop*. The
objective behind that: if another target is convinced by CMS, it reuses it — so the pass must be
adoptable without anything being taken away from anybody.

The enforcement needs **no new flag, no option-processing change and no SMS modification**,
because SMS already marks its own output and the post-RA passes already honour the mark:

| Where | What |
| --- | --- |
| `modulo-sched.cc:1197-1208` | `mark_loop_unsched` — comment: *"Mark LOOP as software pipelined so the later scheduling passes don't touch it"* — sets `BB_DISABLE_SCHEDULE` on **every block of the loop body** |
| `modulo-sched.cc:1177`, `:1192` | the prologue and epilogue destination blocks get it too |
| `basic-block.h:174-176` | **`BB_FLAGS_TO_PRESERVE` includes `BB_DISABLE_SCHEDULE`**, so `clear_bb_flags` does not clear it. This is why it survives to post-RA where a `struct loop` field would not: SMS finalises its own loop tree at `modulo-sched.cc:1780`, and nothing between reload and `sched2` maintains one |
| `sched-rgn.cc:3015-3020` | region predicate over the flag |
| `sched-ebb.cc:634-635`, `:650-651` | skips marked blocks, and will not extend an EBB into one |
| `regrename.cc:775-779` | skips them under `include_all_block_p = false`, dump message *"avoid disrupting the sms schedule of bb %d"* |

**So the gate is: CMS skips any loop containing a `BB_DISABLE_SCHEDULE` block.** That is not a new
convention invented for this — it is the established one, and `sched2` and `regrename` already do
exactly it for exactly this reason. The upstream story reduces to "we add a pass, we touch nothing,
and we honour the existing marker", which asks a reviewer to agree about nothing.

Two notes:

- **The one hole is `-freschedule-modulo-scheduled-loops`** (`common.opt:2469`,
  `flag_resched_modulo_sched`, off by default). All three marking sites are gated on
  `! flag_resched_modulo_sched` — including the `mark_loop_unsched` call at `:1756` — so under that
  flag SMS deliberately leaves its kernel unmarked, and a gate on the flag alone would re-pipeline
  it. Mutual exclusion makes this unreachable in practice, but if the gate is to be sound
  unconditionally rather than by default it costs one extra condition and still no SMS change.
- **It composes with MVE register acquisition for free.** `regrename_analyze (bitmap bb_mask, bool
  include_all_block_p)` already takes the switch, and §5 notes RISC-V has `regrename.cc`'s
  du-chains and nothing else for finding a dead hard register post-RA. Passing
  `include_all_block_p = false` applies the same exclusion to the register-acquisition step
  without a second mechanism.

### The recipient is OpenHW, which changes the framing

**Settled: a second pass, reusing nothing from `modulo-sched.cc`.** An earlier version of this
section argued the opposite — that the promotion should be framed as making the existing modulo
scheduler usable post-RA, because upstream would resist a second one. The decision went the other
way, and the evidence supports it:

- **SMS is dormant.** `gcc/ddg.cc`, the dependence graph the pass is built on, has had nothing but
  copyright-year bumps since 2023. `modulo-sched.cc` since 2025 has one functional change (a
  `doloop` condition fix, PR, 2025-04-25) and otherwise only tree-wide refactors passing through.
- **The precedent for bypassing it is already in the tree, from the closest target.**
  `c6x.cc:235-236` saves `flag_modulo_sched` into `c6x_flag_modulo_sched` and sets it to zero:
  the VLIW target disabled SMS and wrote its own modulo scheduling. Of the four targets that
  reference the flag, c6x and m68k (`:719`, `:743`) switch it *off*, and aarch64 (`:8618`) and
  arm (`thumb2.md:1635`) only gate a `doloop_end` pattern on it. Nobody is positively relying on
  SMS's internals.
- And the coexistence invariant is enforced by the existing `BB_DISABLE_SCHEDULE` marker, above,
  so "a second pass" costs upstream no new mechanism.

**Timing, corrected 2026-12-06.** Earlier versions of this section put the generic pass behind GCC
stage 1 (≈ April 2027). That is no longer the governing constraint: `docs/gcc-deliverable.md` §5a
records the recipient as the OpenHW Foundation, and a patch applied by CVA6's `toolchain-builder`
has no release-cycle gate. The stage calendar matters only if and when any of this is also
submitted to GCC — worth keeping the work in a shape that permits it, but not worth sequencing
around.

The two `sched-deps.cc` bug fixes are the one piece that *should* go to GCC directly rather than
through OpenHW, because they are not CVA6 changes: they are generic bugs on the `DO_PREDICATION`
path, which CVA6 does not take. §5a's inclusion test puts them out of this contribution and into
their own patches, and as bug fixes they need no window.

**What the OpenHW recipient means for the promotion itself.** The argument for a second pass
rather than extending SMS was aimed at GCC reviewers. OpenHW is a different audience with a
different question: not "why two modulo schedulers in GCC" but "what does this foundation now have
to maintain". That makes the case *stronger*, not weaker — the pass touches nothing upstream owns,
coexists with SMS through a marker SMS already sets, and can be dropped without unpicking
anything. But it also raises the bar §5a sets: the generic core must be the minimum CVA6 needs,
with each hook traceable to a CVA6 requirement, because every line of it becomes OpenHW's to
carry.

## 6. Open items

- **Whether `pass_sched2` needs to be taught not to undo LMS.** The kernel's intra-cycle order
  carries the ALU-bypass property; a subsequent list-scheduling pass over the same block could
  reorder a producer/consumer pair and lose it. Whether sched2 must skip LMS-produced kernels, or
  whether the DFA can be written so it has no reason to reorder them, is undecided and is the
  first real design question.
- **The generic core will inherit the exit-handling assumptions, and one of them is already known
  wrong.** Recorded 2026-12-06 from the `lvx-gcc` rebase, because §5 puts exit handling on the
  *generic* side of the boundary, so this is a bug this project would consume rather than someone
  else's. Rebasing onto a newer middle end surfaced a latent fault: the port's
  `lvx_lms_jump_taken_stays_p` returns true when a block has no non-fallthru successor — which is
  exactly the *unconditional* jump case — so it steered jumps with no condition into an inverting
  arm. `invert_jump_1` asserts on `invert_exp_1`'s result, and `invert_exp_1` returns false for
  anything whose `SET_SRC` is not an `IF_THEN_ELSE`, so an unconditional jump there is an
  assertion failure rather than the refusal the calling code was written to handle. The fix is an
  `any_condjump_p` guard ahead of each call, turning the ICE into an ordinary declined loop.

  The lesson for the promotion, not the fix: **a generic core must guard on the predicate it
  actually needs (`any_condjump_p`) rather than infer it from CFG shape**, and the hook surface
  should state what the core may assume about a loop's exits instead of leaving it implicit. The
  fault was unreachable on the old base and latent for weeks, which is the form this class of bug
  takes.
- **How much compensation code a superblock kernel actually costs on this target**, per side exit,
  and at what exit count it stops paying. The mechanism exists in `lvx-gcc`; the cost on a
  two-wide machine with one LSU is a different number and is unmeasured.
- **The ordering hook exists already, one level below where this document looked for it.** The
  LVX engine's `schedule_at_ii` returns an `auto_vec<int> sigma` — one date per operation, no slot
  and no intra-cycle order. But `lvx_lms_slot_order` is a separate computed stage that produces a
  total order within each run of operations sharing a date, as a topological sort, **and it can
  fail** — "a cycle's reads and writes cannot be linearised" — rejecting that interval and sending
  the II ladder to the next one. So order is already part of the result rather than a consequence
  of it; it is just computed after `sigma`. That function is the natural hook, with the present
  sort as the default.

  Note why it exists there: **correctness, not performance.** A VLIW bundle reads all its sources
  before writing its results, while emitted RTL is a sequential stream, so a reader must be
  emitted before a same-cycle writer or it reads the new value. And LVX never chooses a slot
  either — a main syllable encodes its steering, and the slot is just its position among the
  bundle's syllables of that steering. So **a hook returning an order rather than a slot fits both
  cores**, and CVA6S derives its slots from the order the same way LVX does.

- **LMS cannot see an `ivdep`, and that is a property of GCC rather than of this plan.** Reported
  by the `lvx-gcc` session 2026-12-06. `pass_rtl_loop_done` (`passes.def:496`) names `PROP_loops`
  in `properties_destroyed`, so the loop structure is freed and every later
  `loop_optimizer_init` rebuilds it through `flow_loops_find`/`alloc_loop`, where
  `ggc_cleared_alloc` zeroes `safelen`. **No post-RA pass in GCC has ever been able to observe an
  `ivdep` or a `safelen`.** Since §2 places LMS after reload, it inherits that blackout: every
  loop looks as if the user asserted nothing.

  **Applied 2026-12-06**, as `bddinechin/gcc` `cva6-gcc` commit `bf5c060d5`: `loop-init.cc` stashes
  the value as the structure is freed and restores it as the structure is rebuilt, rather than
  stopping that pass destroying the property, which would change what every later pass may assume.
  Keyed by `INSN_UID` and not block index (indices are reused), recording every insn of the header
  and not the first (reload prepends insns), and scoped to one function (UIDs are per-function, and
  restoring another function's entry would assert an independence the user never claimed).

  **It could not be taken alone.** `loop-unroll.cc` leaves `safelen` undivided across an unroll,
  which is latent *only because* the field is destroyed before any consumer reads it — so carrying
  it past that point makes the overstatement live, and an overstated `safelen` is unsound in the
  direction that matters. So the commit also adds `adjust_loop_safelen` to `cfgloop.h` and calls it
  for each of the three unroll decisions. The tree-side companions are deliberately not taken:
  upstream clearing the field on vectorize means a vectorized loop arrives at loop2 with nothing to
  carry, which merely loses the annotation.

  Verified as far as it can be with no consumer: `-O3` output for an ivdep loop and its unannotated
  twin is byte-identical before and after — which is the required result, since nothing reads the
  field yet — and `-O2`/`-O3`/`-funroll-loops`/`-fmodulo-sched`/`-Os` compile without ICE. Functional
  verification waits on LMS being the consumer.

  Note the direction of the bound while we are here: `cfgloop.h` states `safelen` as a half-open
  range, so separations up to `safelen - 1` are safe, and an S-stage kernel's largest overlapping
  separation is `S - 1`. The test is `safelen >= stage_count`. Getting it wrong by one in the
  permissive direction accepts schedules that are not safe.

- **The RecMII hazard, which constrains how the bypass may be modelled.** This is the sharpest
  open question and it is not optional. The generic core builds its arc set and derives RecMII up
  front, and the II ladder starts at `max(RecMII, ResMII)`. A latency that only improves when the
  schedule happens to place the pair adjacently **cannot go in the arc set**, because it
  invalidates the bound the search started from — the same hazard as reinstating an optimistically
  dropped dependence, which LVX measured and rejected for this reason. Two sound options:

  1. model the bypass **pessimistically** in the arcs, and treat a fired one as a bonus realised at
     emission; or
  2. model it **optimistically**, and make the adjacency a **constraint the order hook must
     guarantee**, failing like the linearisation check when it cannot.

  What it must not be is a latency that changes after RecMII is computed. This bears directly on
  `docs/gcc-deliverable.md` §4: the DFA-level choice and the LMS-level choice are the same
  question asked twice, and option 3 there — separate reservation classes per slot — is the one
  that composes with option 2 here.
- No measurement of how many loops in the benchmark set are even candidates. Worth doing before
  the pass, not after.
