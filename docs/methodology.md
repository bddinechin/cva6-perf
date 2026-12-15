# How a code generator change gets measured

**Status:** procedure, 2026-12-06. Written before anything has been run; every command is read
from the recipe sources at the pin in `docs/pins.md`, not from a transcript. Facts from
`openhwfoundation/cva6` at `8a90a4833aa0884881d4c53ebf6fddeaff26c24f`.

The core is two-wide and in-order with the pairing rules of `docs/microarchitecture.md` §3. On
such a machine **instruction count is not a proxy for cycles in either direction**: a change that
removes an instruction can break a pair and cost a cycle, and a change that adds one can fill a
slot that was empty. Everything below exists because of that sentence.

## 1. The A/B mechanism already exists upstream

This is the part that does not need building. `flows/config/compiler.yml` names toolchains that
`cook.py -c` selects, and its own comment states the purpose:

> `# Reference toolchain used to compile the benchmarks (coremark/dhrystone)`
> `# on every target in CI, so that performance numbers are comparable`
> `# across targets.` → `gcc-15`

So registering the compiler under test as a second named toolchain beside the reference gives
identical RTL, identical target, identical benchmark sources, one variable:

```yaml
# in $CONFIG_DIR/compiler.yml -- set CONFIG_DIR rather than editing the in-tree dummy
gcc-baseline: &gcc_baseline
  TOOLS_PATH: "<the flake's riscv64-none-elf GCC 16.2.0>"
  GCC: "riscv64-none-elf-gcc"
  OBJDUMP: "riscv64-none-elf-objdump"
  NM: "riscv64-none-elf-nm"
  TARGET_TOOLCHAIN: "riscv64-none-elf"

gcc-tuned: &gcc_tuned
  TOOLS_PATH: "<the fork's build>"
  ...
```

`flows/utils/config_loader.py` reads `CONFIG_DIR`, so the pair lives outside the CVA6 checkout
and the checkout stays unmodified — which `docs/pins.md` requires, since a modified checkout is
not the pin any more.

**The first measurement is baseline against baseline, and it must come out at zero.** Two runs of
the same compiler on the same target differing by even one cycle means the harness is
non-deterministic, and every number after that is noise. Do this before the first patch exists.

### Done, 2026-12-07 — and it decomposes into two independent parts

| | |
| --- | --- |
| Pin | `openhwfoundation/cva6` @ `8a90a483`, target `profile_perf64_axi` |
| Compiler | `riscv-none-elf` GCC 17.0.0 from `cva6-gcc` @ `cfbb80afc`, binutils 2.46, newlib 4.4.0 |
| Simulator | Verilator 5.050, `--trace-mode notrace` |
| Workload | `hello-world`, `-march=rv64imafdc_zicsr_zifencei_zba_zbb_zbs_zbc_zbkb -mabi=lp64d` from `isa.yml` |
| **Result** | **4694 cycles**, `*** SUCCESS *** (tohost = 0)` |

**Part 1, compiler determinism.** `cva6s-arm-a` and `cva6s-arm-b` in `$CONFIG_DIR/compiler.yml`
resolve to the same build, so they must produce the same program. They do — `.text`, `.rodata`,
`.data`, `.sdata`, `.bss` and the whole loadable image are byte-identical.

**But a whole-ELF hash is not a valid determinism check, and it failed first.** The two ELFs
differ, in exactly one embedded string: `ccG14CPs.o` against `ccyxUEc0.o`. That is **GCC's random
temporary object filename**, which reaches `.symtab` as a FILE symbol. Nothing executable differs.
So the invariant to test is the **loadable image** — `objcopy -O binary` — or the cycle count
itself; never `md5sum` of the ELF. An A/B that hashes ELFs will report a difference on every
single comparison, and the difference will be noise that looks like signal.

**Part 2, simulator determinism.** The same binary run three times: 4694, 4694, 4694.

So the harness reports zero difference when there is none, in both halves. Only now does a
non-zero difference mean something.

## 2. The three rungs

| Rung | Tool | Answers | Not for |
| --- | --- | --- | --- |
| Correctness | Spike, constrained to the target's own profile | does it run, does it trap, does its commit log match the RTL | anything about cycles |
| Screening | `perf-model/` — the in-tree Python cycle model | is this change worth an RTL run, and *where* did the cycles go | a number you would publish |
| Measurement | Verilator 5.050 through `cook.py`, tracing off | `mcycle`, `minstret`, IPC | finding out why |

### Correctness

`docs/isa-profile.md`. The point there is worth repeating here: the ISS must be run at the
target's own ISA, not a superset, or a compiler emitting out-of-profile instructions passes.
`./cook.py spike-run -t profile_perf64_axi --testname <name>`, and check the log for the
"Spike run disabled" line — `flows/recipes/spike_run.py:141` skips the run silently for
extensions on `tandem.py`'s broken list, and a skipped run reads as a pass.

### Screening — and this is the rung the stale advice omits

`perf-model/` is **in the CVA6 tree**, not something to seek access to. Four files:

| File | What it does |
| --- | --- |
| `model.py` | the cycle model. Issue width is a parameter; its README reports **99.2% accuracy on CoreMark** and a 40% superscalar gain reproduced |
| `cycle_diff.py` | compares the model's cycles against the RTL's. **This is the oracle for `openhw-cv64a6s.md`**: a systematic model-vs-RTL divergence on a loop is a wrong `define_insn_reservation`, and this is how you find which one |
| `profile.py` | a flamegraph attributing cycles to functions *and instructions* |
| `isa.py` | instruction durations |

It is driven by an **RVFI trace with cycle numbers**, which the target already produces
(`CVA6ConfigRvfiTrace: 1` in §1 of `docs/microarchitecture.md`):

```
python3 perf-model/model.py verif/sim/out_<date>/<simulator>/<test>.log
```

Two consequences for this project:

- **Per-instruction cycle deltas come free from a trace you already generate.** There is no need
  to add C++ counters to the Verilator harness to see where a pair was lost; the trace carries
  the cycle column and `profile.py` attributes it. CVA6's hardware performance monitors do not
  expose dual-issue events, so the trace is the better instrument anyway, not just the cheaper one.
- **`cycle_diff.py` validates the GCC machine model against the hardware directly.** GCC's DFA
  and the Python model are two descriptions of the same pipeline. Where they disagree, at least
  one is wrong, and the RTL says which.

### Measurement

`./cook.py` with the Verilator testharness recipes
(`flows/recipes/verilator_testharness_{comp,run}.py`), **tracing off**. Waveform dumping costs
orders of magnitude and buys nothing a trace does not. Benchmarks: CoreMark and Dhrystone are
what upstream's CI already builds with a fixed reference toolchain, so they are directly
comparable; Embench-IoT is the better suite for breadth of *compiler* behaviour and is not
upstream's default. Run both — the first for comparability, the second for coverage.

### Which simulator, and what the second one is for

`cook.py` abstracts the simulator: `flows/recipes/` carries `verilator_testharness_{comp,run}.py`,
`questa_testharness_{comp,run}.py`, and VCS and Xcelium equivalents, all driving the same
TestHarness over the same DUT. So the simulator is a **parameter of a measurement, and must be
recorded with it** — §4 treats a Verilator version bump as invalidating, and a different simulator
certainly is.

Verilator 5.050 is the instrument of record: it is pinned (`docs/pins.md`), it is free, and it is
what CI could run if CI ran simulation. Questa One, where a licence is in reach, is **not a faster
or better version of the same measurement**. Its distinct uses, in order of value:

1. **A cross-check on the Verilator model.** Cycle counts are a property of the RTL, not of the
   simulator, so Verilator and Questa should agree exactly on `mcycle` for the same ELF. **If they
   disagree, one of them is mis-simulating** — most often Verilator's two-state semantics hiding an
   X-propagation that four-state simulation exposes. A disagreement is a finding about the model,
   not a measurement to average.
2. **Four-state semantics**, for anything touching uninitialised state — which includes the
   register file at reset, and therefore anything an LMS prologue reads before it writes.

   This has a concrete, countable instance rather than only a principle. The pinned RTL carries
   **142 concurrent assertions**, and **nine of them are `$isunknown` checks** — in `id_stage.sv`,
   `frontend/instr_queue.sv` and `issue_read_operands.sv`, whose line 1098 reads
   `assert property (@(posedge clk_i) (branch_valid_q) |-> (!$isunknown(...)))`. Under Verilator
   that assertion **cannot fail**, because two-state simulation never produces an X to find. Those
   nine are exactly the ones only a four-state simulator exercises. Note what this is *not*: the
   other 133 assertions are live under Verilator. Verilator 5.050 compiles concurrent assertions
   into the model guarded by `assertOn()` without being passed `--assert`, which the recorded flag
   list does not contain — verified by finding HPDcache's own assertion strings in the generated
   C++. The recipe also sets neither `--x-assign` nor `--x-initial`, so reset state is whatever
   Verilator's default makes it.
3. **The UVM verification environment, which Verilator cannot run at all.**
   `questa-uvm-{comp,run}` and `uvm-run-testlist` drive `verif/core-v-verif` — populated in the
   pinned checkout — and the riscv-dv random generator flows. That is correctness rather than
   performance, and it would be out of scope here but for one thing: **the forged configurations.**
   `docs/reproducing.md` §8 makes new targets by changing one RTL parameter, and
   `docs/microarchitecture.md` §5a draws conclusions from two of them. Those configurations are
   unverified. A benchmark returning the right CRC is weak evidence that a cache write policy
   change is functional, and `CACHE_WT` reaches HPDcache, which holds 39 of the 142 assertions. If
   a forged configuration's cycle counts are going to carry an argument, a UVM regression on it is
   the evidence that it is a working machine and not merely one that completed CoreMark.
4. Nothing else. It is slower, so it is not the throughput instrument.

Two constraints on it, both standing:

- **Never a CI gate.** Nothing licensed runs in CI, by design. A gate that only passes on a
  machine with a licence is not a gate.
- **Never the only source of a published number**, because a reader cannot reproduce it. A Questa
  number is worth recording as corroboration of a Verilator number, not instead of one.

Whether CVA6's `questa_testharness_*` recipes drive Questa One's `vsim` unchanged, or need
adjusting for it, is unverified — see §6.

## 3. Reading the counters without perturbing them

`PerfCounterEn` and `RVZihpm` are 1, so `mcycle`/`minstret` and `mhpmcounter*` are available. But
from `docs/microarchitecture.md` §3: **a CSR access blocks the other issue slot entirely, in both
directions.** A `csrr` pair bracketing a region of interest is therefore not free, and on a short
kernel the instrumentation is a measurable part of what is being measured.

So: use CSR reads for whole-benchmark numbers, where the bracket is amortised, and use **the
trace's cycle column** for anything loop-sized. They are not interchangeable and the difference
grows exactly where the interesting measurements are.

## 3a. First CoreMark, and a negative result — 2026-12-07

`profile_perf64_axi` as pinned (HPDcache, `CACHE_WB`, `NrLoadPipeRegs = 0`), Verilator 5.050,
`riscv-none-elf` GCC 17.0.0 from `cva6-gcc`, `-O3 -funroll-all-loops`, `ITERATIONS=1`. Cycles are
CoreMark's own region of interest, taken from the trace between `start_time` and `stop_time`
rather than from the whole-program total.

| tune | ROI cycles | CoreMark/MHz |
| --- | --- | --- |
| `rocket` (the compiler's default, `RISCV_TUNE_STRING_DEFAULT`) | 211,330 | **4.732** |
| `openhw-cv64a6s` | 212,154 | **4.714** |

`CoreMark/MHz = iterations × 1e6 / ROI cycles`, which is clock-independent — the score the
benchmark itself prints is fictional here, since `core_portme.c:105` divides by 1e6 with the
comment *"Pretend we use 1 MHz clock"*, and the console does not work anyway (CVA6 compiles it
`-DNOPRINT -DHAS_PRINTF=0`).

**The pipeline model is 0.4% slower than the default tune.** The simulator is deterministic, so
824 cycles on 211k is a real difference in generated code and not noise; the tuned binary is also
2.5% smaller, so it is producing different, denser code that runs marginally worse.

**The most likely cause is the one measured effect the model omits.** Dependent ALU chains cost
0.50 cycles per operation on this hardware (`docs/microarchitecture.md` §5a) and the model says
1.0, because it does not represent the ALU0→ALU1 bypass. A scheduler believing a dependent ALU
pair costs a full cycle will separate them, spending issue slots on distance the hardware does not
need — on exactly the dependent integer code CoreMark's list and state kernels contain. That makes
`docs/gcc-deliverable.md` §4 the largest known defect rather than an open question, and it now has
a measured size attached.

Secondary candidates, both still **open** in §3: `branch_cost = 3` is a guess and CoreMark is
branch-heavy; `int_div = 34` is a placeholder.

### Decomposed against three other tunes — the model works, and loses the gain to stalls

Same RTL, same `march`/`mabi` from `isa.yml`, same `-O3 -funroll-all-loops`; only `-mtune` varies.
Dual-issue and occupancy counted from the trace, where two commits sharing a cycle stamp were
co-issued.

| tune | ROI cycles | CM/MHz | insns | dual-issue cycles | occupied | idle |
| --- | --- | --- | --- | --- | --- | --- |
| `generic` | 211,330 | **4.732** | 255,874 | 85,680 (50.3%) | 170,194 | 41,136 |
| `rocket` | 211,330 | 4.732 | 255,874 | 85,680 | 170,194 | 41,136 |
| `generic-ooo` | 215,715 | 4.636 | 255,105 | 81,361 (46.8%) | 173,744 | 41,971 |
| `openhw-cv64a6s` | 212,146 | 4.714 | 256,191 | **92,505 (56.5%)** | 163,686 | **48,460** |

**`generic` and `rocket` are identical here** — same cycles, instructions and co-issue counts.
They share the `generic` pipeline model and their `tune_info` differences do not bite on this code,
so the compiler's default behaviour on CVA6 is `generic.md`'s one-wide machine.

**The pairing rules work.** `openhw-cv64a6s` co-issues in 92,505 cycles against `generic`'s 85,680
— **8.0% more** — and commits the same work in 6,508 fewer *occupied* cycles. A one-wide model
cannot do that, so §3 of `docs/microarchitecture.md` is earning its keep.

**The gain is lost to stalls.** Idle cycles rise from 41,136 to 48,460, +7,324: the schedule is
denser where it issues and emptier elsewhere. Net +0.39% on total cycles. So the resource model is
right and something in the *latency* model is wrong — which points at the omitted ALU bypass,
where the model says 1.0 and the hardware does 0.50. A scheduler told a dependent ALU pair costs a
full cycle tries to fill the gap between producer and consumer, and when it has nothing to put
there the slot goes empty: a stall manufactured by a cost error rather than by the hardware.

**And the control validates the method.** `generic-ooo` is 2.08% *worse* with the lowest co-issue
rate of the four, so an inappropriate DFA costs real cycles on this core. The model is not failing
because pipeline descriptions do not matter here.

### With the ALU0→ALU1 bypass modelled — the sign flips, and two kernels still lose

`(define_bypass 0 "cv64a6s_alu_op" "cv64a6s_alu_op")` added to `openhw-cv64a6s.md`, which is
option 1 of `docs/gcc-deliverable.md` §4 — the optimistic form, letting the scheduler believe
*every* dependent ALU pair co-issues. `cpop` carries its own reservation, so it is structurally out
of reach of the bypass and no guard function is needed. Both arms recompiled and rerun with the
same compiler build, so the `generic` column is a control rather than a carried-over number.

| tune | ROI cycles | CM/MHz | insns | dual-issue | occupied | idle |
| --- | --- | --- | --- | --- | --- | --- |
| `generic` (control, rebuilt) | 211,330 | 4.732 | 255,874 | 85,680 (50.3%) | 170,194 | 41,136 |
| `openhw-cv64a6s`, no bypass | 212,146 | 4.714 | 256,191 | 92,505 (56.5%) | 163,686 | 48,460 |
| `openhw-cv64a6s` **+ bypass** | **211,018** | **4.739** | 256,203 | **92,763 (56.8%)** | 163,440 | 47,578 |

**The control reproduced exactly.** `generic` came back at 211,330 cycles, 255,874 instructions and
85,680 dual-issue cycles — identical to the earlier run on the earlier compiler. Restructuring
`riscv_tune_param` changed no code generation outside the new tunes, and the simulator is
deterministic, which is what makes the 1,128-cycle difference below readable.

**The bypass is worth 1,128 cycles and flips the sign.** `openhw-cv64a6s` is now 312 cycles
*faster* than the default tune rather than 824 slower: 4.739 against 4.732, +0.15%. It bought 882
of those cycles back as idle time and the rest as co-issue.

**It is not the whole defect.** Idle cycles are still 47,578 against `generic`'s 41,136 — **+6,442**
— so the tuned schedule continues to stall far more than the one-wide schedule and only wins
because it co-issues 6.5 points more often. §4's bypass was one latency error, not the latency
error.

**Where the remaining stalls are.** Stall cycles attributed to the symbol of the commit that ends
each gap, both arms, ROI only:

| symbol | share of ROI | stalls, tuned | stalls, `generic` | Δ stalls | Δ occupied | net |
| --- | --- | --- | --- | --- | --- | --- |
| `matrix_test` | 37.2% | 6,882 | 6,533 | +349 | +110 | **+459** |
| `core_bench_list` | 26.9% | 9,872 | 6,012 | +3,860 | −5,365 | −1,505 |
| `core_state_transition` | 24.9% | 22,105 | 19,366 | +2,739 | −1,523 | **+1,216** |
| `core_bench_state` | 4.4% | 4,554 | 5,482 | −928 | +438 | −490 |
| `core_list_mergesort` | 3.4% | 2,604 | 2,360 | +244 | −615 | −371 |

Two kernels are *losses*, and they are not the ones the bypass addresses:

- **`core_state_transition` costs +1,216 cycles.** It is `for (; *str && state != CORE_INVALID;
  str++)` around a switch — branch-dense, with data-dependent control flow. Pairing gains 1,523
  occupied cycles there and stalls give back 2,739. `branch_cost = 3` is still a guess
  (`docs/gcc-deliverable.md` §3) and this is the kernel that would expose it.
- **`matrix_test` costs +459 cycles and gains nothing from pairing** (+110 occupied). Its inner
  loop is the unrolled MAC of `matrix_mul_matrix_bitextract`, two `mul` per step into an
  accumulation chain. Every integer multiply and divide latency in the model is still
  **PROVISIONAL**. A benchmark where 37% of the work is multiply-bound and co-issue gains nothing
  is pointing at those numbers.

So the next two measurements are `mul`/`div` latency and the taken-branch penalty, by the same
micro-benchmark route as §5a of `docs/microarchitecture.md`, not another model guess.

### With `-fsched2-use-superblocks` — the tuning advantage grows six-fold

`-fdump-passes` on the CoreMark build settles what sched2 was actually doing: `rtl-sched2 : ON`,
but `tree-tracer : OFF`, `rtl-bbpart : OFF`, `rtl-loop2_doloop : OFF`, `rtl-sms : OFF`. And
`schedule_insns` calls `sched_rgn_init (reload_completed)`, whose parameter is `single_blocks_p` —
so after reload it takes `find_single_block_region ()` and schedules **one basic block at a time**.
The dumps confirm it: sched1 emits a REGIONS table (503 regions of one block and one of eight);
sched2 emits none and schedules 446 blocks individually.

`-fsched2-use-superblocks` routes `rest_of_handle_sched2` to `schedule_ebbs ()` instead. These are
extended basic blocks, **not** superblocks — no tail duplication, so no merged exits — but they do
give the post-reload scheduler a window larger than one block. The flag is in `common.opt` with no
`Init()` and no entry in any `-O` level table in `opts.cc`, so it is off at every level.

| tune | flag | ROI cycles | CM/MHz | insns | dual-issue | occupied | idle |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `generic` | — | 211,330 | 4.732 | 255,874 | 85,680 (50.3%) | 170,194 | 41,136 |
| `generic` | `-fsched2-use-superblocks` | 210,738 | 4.745 | 258,545 | 87,538 (51.2%) | 171,007 | 39,731 |
| `openhw-cv64a6s` | — | 211,018 | 4.739 | 256,203 | 92,763 (56.8%) | 163,440 | 47,578 |
| `openhw-cv64a6s` | `-fsched2-use-superblocks` | **208,838** | **4.788** | 259,006 | 91,809 (54.9%) | 167,197 | 41,641 |

**The flag is worth 3.7× more to the tuned model than to the default.** It buys `generic` 592
cycles (−0.28%) and `openhw-cv64a6s` 2,180 (−1.03%). So the advantage of the pipeline model over
the compiler's default goes from 312 cycles (0.15%) to **1,900 cycles (0.90%)** — six-fold — purely
by widening the region the scheduler may reorder within.

**That is the expected shape of the effect, and it is the argument for the superblock work.** A
dual-issue resource model can only pay off where there is independent work within reach of the
issue window. A post-RA basic-block scheduler in this code has almost none: CoreMark's hot kernels
are a 6-instruction pointer chase and a switch with tiny arms. The model was right and the window
was too small.

**The residual idle cycles were mostly this, not a latency error.** Idle falls 47,578 → 41,641,
−5,937, which closes almost all of the +6,442 gap against `generic` that the ALU bypass had left:
the tune now idles 505 cycles more than `generic` rather than 6,442.
Per-symbol, for `openhw-cv64a6s`:

| symbol | stalls, single-block | stalls, EBB | Δ |
| --- | --- | --- | --- |
| `core_state_transition` | 22,105 | 17,067 | **−5,038** |
| `matrix_test` | 6,882 | 5,947 | −935 |
| `core_bench_list` | 9,872 | 9,811 | −61 |

`core_state_transition` — the branch-dense FSM — accounts for five sixths of the gain, and its
stalls now sit *below* `generic`'s 18,324 rather than 2,739 above. Correcting `branch_cost` was the
wrong next move: the scheduler was not mispricing those branches, it was forbidden from looking
across them.

**`core_bench_list` is untouched, and that is checkable rather than inferred.** Its hot loop
disassembles byte-identically with and without the flag:

```asm
80002e1a: ld   a5,0(a5)      ; finder = finder->next
80002e1c: beqz a5,80002e2a
80002e1e: ld   a4,8(a5)      ; finder->info
80002e20: ld   a3,8(sp)      ; the key, spilled and reloaded each iteration
80002e22: lh   t0,2(a4)      ; info->idx
80002e26: bne  t0,a3,80002e1a
```

One block, a three-deep dependent load chain, 2,895 iterations. At the measured 2-cycle load-to-use
through an address operand that is a 6-cycle floor, and no scheduling region of any shape can beat
it. EBB formation did move the prologue's `li` initialisations up across three early-exit branches,
which is where the +2,803 executed instructions come from — speculative motion into a hotter
block, paid for several times over.

**Dual-issue went *down* while cycles improved**, 56.8% → 54.9% of occupied cycles. Co-issue rate
is a diagnostic, not the objective; §4's rule applies to it as much as to anything else here.

**Open decision for the deliverable.** `riscv_option_override` already sets
`param_sched_pressure_algorithm`, `param_sched_autopref_queue_depth`, `param_cycle_accurate_model`
and `flag_fold_mem_offsets` through `SET_OPTION_IF_UNSET`, so turning `flag_sched2_use_superblocks`
on for this tune would use an idiom already in the file. But **no backend in GCC sets that flag**,
which means we would be the first and a reviewer will ask why. The answer is the measurement above
rather than a preference. Recorded in `docs/gcc-deliverable.md` §2c.

### Enabled in the backend, and the equivalence checked — 2026-12-07

`riscv_override_options_internal` now implies the flag for this microarchitecture:

```c
  if (riscv_microarchitecture == openhw_cv64a6s && !opts->x_optimize_size)
    SET_OPTION_IF_UNSET (&global_options, &global_options_set,
			 flag_sched2_use_superblocks, 1);
```

Three axes checked out of the built compiler with `-Q --help=optimizers`, not inferred: enabled at
`-O3` for `openhw-cv64a6s`, `-lp1` and `-lp2` and disabled for `generic`; disabled at `-Os` for all
three, because `flag_schedule_insns_after_reload` is `OPT_LEVELS_2_PLUS` so sched2 does run there
and the wider window costs about 1% of text; and disabled when `-fno-sched2-use-superblocks` is
given, so the user override still wins.

The measurement that matters is equivalence — enabling it in the backend must do *exactly* what
passing it on the command line did, and nothing more:

| build | ROI cycles | insns | occupied | idle | dual-issue | reproduces |
| --- | --- | --- | --- | --- | --- | --- |
| `-mtune=openhw-cv64a6s` | 208,838 | 259,006 | 167,197 | 41,641 | 91,809 | the flag passed explicitly, every field |
| ... `-fno-sched2-use-superblocks` | 211,018 | 256,203 | 163,440 | 47,578 | 92,763 | the compiler before this change, every field |
| `-mtune=generic` | 211,330 | 255,874 | 170,194 | 41,136 | 85,680 | unchanged |

All three `*** SUCCESS *** (tohost = 0)`. So the backend default is the flag and the `-fno-` path is
the old compiler, both exactly.

### A note on the numbers above, and why they moved by ones

Every figure in §3a now comes from `scripts/roi-profile.py`. The first tables were built from
ad-hoc shell pipelines, and re-extracting the preserved traces with the script moved several
figures by one to fifteen cycles — `generic`'s idle count from 41,137 to 41,136, `generic-ooo`'s ROI
from 215,730 to 215,715. The cause is dull and worth stating anyway: a cycle span measured as
`last - first` and a stall total summed over inter-commit gaps disagree at the endpoints, and two
pipelines written a day apart disagreed about which. No conclusion here turns on fifteen cycles,
but a document that quotes two conventions cannot be checked, so the tool is now the only source
and the tables were renumbered to it.

### The write-through plus load-register configuration — 2026-12-09

Requested by the `cva6-multi` project, whose D9 of 2026-12-09 pins CVA6S with HPDcache in
write-through and one register in the load return path: write-through because HPDcache 6.1.0
restricts uncorrectable-ECC recovery to that policy, and the load-pipe register for frequency.
Neither is in the 4.788 figure above, so that figure does not describe the configuration the chip
would be built from.

Four RTL targets forged as `docs/reproducing.md` §8, a 2×2 in the two parameters. **The compiled
ELF is reused across targets rather than recompiled** — the compile directory is copied and the
image `cmp`-ed before each run — so the RTL is the only variable.

| `CacheWritePolicy` | `NrLoadPipeRegs` | target | ROI cycles | Δ vs pin | CM/MHz |
| --- | --- | --- | --- | --- | --- |
| `CACHE_WB` | 0 | `profile_perf64_axi` | 208,838 | — | 4.788 |
| `CACHE_WT` | 0 | `perf64_wt` | 208,847 | **+9** | 4.788 |
| `CACHE_WB` | 1 | `perf64_lp1` | 243,292 | +34,454 | 4.110 |
| `CACHE_WT` | 1 | `perf64_wt_lp1` | 243,308 | +34,470 | 4.110 |

**The two changes are additive to within 7 cycles.** 9 + 34,454 = 34,463 against 34,470 measured.
Write-through does not hide the load register and the load register does not hide write-through, so
they can be reasoned about separately.

**Write-through costs 9 cycles on CoreMark, and the micro-benchmark badly over-predicted it.**
Occupied cycles (167,197) and dual-issue count (91,809) are *bit-identical* to the pin; only idle
moved. §5a of `docs/microarchitecture.md` has stores at 1.81 → 2.67 cycles and the whole
micro-benchmark at 3947 → 4284, which reads as +8.5% — but that benchmark contains a dedicated
back-to-back store stream, and CoreMark's stores are interleaved with work the single LSU has spare
slots for. §5a already carries this caveat for the *load* figure — "not a prediction for real
code" — and it applies to the store figure for exactly the same reason. **This is a statement about
CoreMark, not about write-through**: a store-saturating workload would pay the full price.

**The extra load cycle is not absorbed at all.** Of its +32,801 cycles, +32,801 is idle and only
+1,669 is occupied. Per symbol, against the pin:

| symbol | pin | `perf64_lp1` | Δ |
| --- | --- | --- | --- |
| `core_bench_list` | 9,811 | 28,549 | **+18,738** |
| `core_state_transition` | 17,067 | 23,310 | +6,243 |
| `matrix_test` | 5,947 | 11,278 | +5,331 |

57% of it lands in one kernel, and the mechanism is visible in the disassembly: `core_bench_list`'s
hot loop is `ld a5,0(a5); beqz; ld a4,8(a5); ld a3,8(sp); lh t0,2(a4); bne` — three dependent loads,
so one cycle of load-to-use costs three per iteration. About 5,686 iterations × 3 ≈ 17,000 against
+18,738 measured.

### The pessimistic load latency wins even where it is wrong

`-mtune=openhw-cv64a6s-lp1` carries `load_latency = 3` for exactly this RTL (§3a of
`docs/gcc-deliverable.md`). Measured on both:

| RTL | `openhw-cv64a6s` | `openhw-cv64a6s-lp1` | `generic` |
| --- | --- | --- | --- |
| pin, load-to-use **2** | 4.788 | **4.829** | 4.732 |
| `perf64_wt_lp1`, load-to-use **3** | 4.110 | **4.162** | 4.096 |

On the load-register RTL the matching tune recovers **3,008 cycles, 1.24%**, which is the expected
result and the right thing to ship there.

**The unexpected result is the first row.** On the pinned RTL, where loads really do take two
cycles, the tune that *wrongly* believes they take three is **1,740 cycles faster** — 4.829 against
4.788. Idle falls 41,641 → 36,187 while occupied rises 167,197 → 170,911 and co-issue falls
91,809 → 88,087. Over-stating the latency makes the scheduler hoist loads further from their uses;
the stalls it avoids are worth more than the co-issue it gives up.

So **an accurate latency is not the same thing as the latency that schedules best**, and
`openhw_cv64a6s_tune_info`'s `load_latency = 0` — meaning "take the DFA's 2" — is now a question
rather than a default. `docs/gcc-deliverable.md` §3 records it as open. One benchmark is not enough
to change it, and Embench is the next instrument (§2).

### Two load-pipe registers, and the slope — 2026-12-09

Asked for by `cva6-multi` so the frequency owner can read a slope rather than a single trade.
`perf64_wt_lp2` forged as write-through with `NrLoadPipeRegs = 2`, so all three points sit on the
write-through line the chip would actually be built on, with the best measured tune at each.

| `NrLoadPipeRegs` | load-to-use | ROI cycles | Δ vs 0 | CM/MHz | best tune | frequency to break even |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | 2 | 207,105 | — | **4.829** | `…-lp1` | — |
| 1 | 3 | 240,300 | +33,195 | **4.162** | `…-lp1` | **+16.0%** |
| 2 | 4 | 285,268 | +78,163 | **3.506** | base | **+37.7%** |

**The trade worsens with each register, in both directions.** The first costs 33,195 cycles, the
second 44,968 — 35% more than the first — because idle rises 36,194 → 68,275 → 117,335 and at the
third L1D cycle there is little slack left to absorb into. In frequency terms the first register
needs +16.0% and the second a *further* +18.7% on top (4.162 ÷ 3.506). A frequency owner reading
this should not extrapolate the first trade linearly; it is the cheaper of the two.

### The optimum modelled load latency is 3, whatever the hardware does

The same sweep run the other way — the three tunes' `load_latency` values against the three RTL
latencies — because §3a's earlier surprise deserved a second and third point:

| RTL load-to-use | tune says 2 (base) | tune says 3 (`…-lp1`) | tune says 4 (`…-lp2`) |
| --- | --- | --- | --- |
| **2** (the pin) | 4.788 | **4.829** | 4.797 |
| **3** (`perf64_wt_lp1`) | 4.110 | **4.162** | 4.122 |
| **4** (`perf64_wt_lp2`) | **3.506** | — | 3.505 |

Three things fall out, and they tell one story.

**At load-to-use 2 and 3 the best model says 3** — over-stating by one where the hardware is 2,
exactly right where it is 3. Over-stating by *two* is worse than by one (4.797 against 4.829), so
this is a peak and not a monotone preference for pessimism.

**At load-to-use 4 the model stops mattering at all**: telling the compiler 2 and telling it 4
differ by 4 cycles in 285,000. The machine is latency-bound there, every dependent chain is
exposed, and no schedule the DFA can reach changes the outcome.

**So the mechanism is slack, not accuracy.** A modestly pessimistic latency makes the scheduler
hoist loads further from their uses; the stalls that avoids are worth more than the co-issue it
gives up, until either the exaggeration costs more co-issue than it saves (model 4 on hardware 2)
or there is no slack left to buy (hardware 4). `docs/gcc-deliverable.md` §3 carries what this means
for the shipped tune.

### What it means for the requirement it was asked for

`cva6-multi`'s REQ-L0-03 asks 6000–7000 CoreMark at 1.2 GHz, i.e. 5.00–5.83 CM/MHz. With the best
available tune the new configuration gives **4.162 CM/MHz, so 4,994 CoreMark at 1.2 GHz** — 17% under
the floor, against 4% under at the old configuration's best of 4.829.

The load register was taken for frequency, so the figure that decides it is a ratio, not a
difference: **it must buy at least 16.0% frequency** (4.829 ÷ 4.162) to break even on CoreMark.
Below that it is a net loss at the requirement level. Whether it does is a synthesis question and
nothing here can answer it.

**Reading the tables above after 2026-12-10.** Every CoreMark figure in §3a up to this point was
measured with `branch_cost = 3`, which is why `openhw-cv64a6s` appears throughout as 4.788. The
sweep below changed the shipped value to 1 and the current figure is **4.854**. The older tables
are left as they were measured: they are dated records, and the comparisons inside each one are
still valid because both arms of each shared a compiler.

### Sweeping branch_cost, and why the micro-benchmark does not settle it — 2026-12-09

`riscv.opt` exposes `-mbranch-cost=N` and `riscv_option_override` only falls back to
`tune_param->branch_cost` when it is zero, so this sweep needed no compiler rebuild — the command
line overrides the tune exactly. Same ELF recipe as §3a otherwise.

| `branch_cost` | ROI cycles | CM/MHz | insns | occupied | idle | `.text` |
| --- | --- | --- | --- | --- | --- | --- |
| **1** | **206,017** | **4.854** | 254,960 | 162,688 | 43,329 | 22,064 |
| 2 | 208,513 | 4.796 | 259,006 | 167,835 | 40,678 | 21,516 |
| 3 (shipped) | 208,838 | 4.788 | 259,006 | 167,197 | 41,641 | 21,494 |
| 4 | 208,622 | 4.793 | 260,282 | 168,387 | 40,235 | 21,920 |
| 6 | 208,998 | 4.785 | 260,282 | 168,892 | 40,106 | 21,916 |
| 8 | 212,273 | 4.711 | 262,786 | 170,289 | 41,984 | 21,912 |

**Only the ends carry signal.** Across 2, 3, 4 and 6 the spread is 485 cycles — 0.23% — and it is
not monotonic: 3 is worse than both 2 and 4. That is the code-layout lottery §4 warns about, not a
trade being made well or badly, and it means **the shipped 3 cannot be defended as measured and
cannot be faulted either**. At the ends the differences are real: 1 is **1.35% better** and 8 is
1.6% worse. At 1, GCC executes 4,046 fewer instructions and occupies 4,509 fewer cycles, so it is
suppressing if-conversion rather than rearranging it.

**This contradicts the hardware measurement, and the contradiction is the finding.**
`docs/microarchitecture.md` §5b measures the mispredict penalty at about 6 cycles and shows that
removing an unpredictable branch bought 3.09 cycles for 2.5 instructions — which argues for a
*high* `branch_cost`. CoreMark says the lowest value wins.

Both are true because they are about different branches. `BRANCH_COST(speed_p, predictable_p)` is
`((!(speed_p) || (predictable_p)) ? 2 : riscv_branch_cost)`, so this field is consulted **only
where GCC believes a branch is unpredictable**. The target's predictor is PH_BHT with 256 entries
and 4 history bits (`rtl_cfg_pkg.sv:68-70`) and it reads CoreMark's branches better than GCC's
profile-less heuristic does. So the low value is not a statement that branches are cheap on CVA6S
— they are not, 6 cycles when missed — it is a statement that **GCC's unpredictability judgement
on this target is usually wrong, and if-conversion acting on it is usually a loss**.

That is a legitimate thing for a tune to encode, and **1 is now what the tune carries.** It is
the only value with a measurement behind it: 3 was a guess that happened to land in the flat band,
and keeping a guess in preference to a measured value because the measurement is uncomfortable is
not caution, it is just the guess surviving. The caveat is recorded rather than used as a reason
not to act — a workload with genuinely unpredictable branches would want a higher number, CoreMark
has almost none, and this should be revisited against a second workload with a different branch
profile.

**Verified by equivalence, not by inspection — 2026-12-10.** With `branch_cost = 1` in all three
`openhw_cv64a6s` tunes, a default `-mtune=openhw-cv64a6s` build reproduces the explicit
`-mbranch-cost=1` build's **loadable image byte-for-byte** (`objcopy -O binary`, not the ELF — §1
explains why the ELF is the wrong invariant), and the run reproduces the sweep exactly:

| | ROI cycles | CM/MHz | insns | occupied | idle | dual-issue |
| --- | --- | --- | --- | --- | --- | --- |
| swept `-mbranch-cost=1` | 206,017 | 4.854 | 254,960 | 162,688 | 43,329 | — |
| the tune's own default | **206,017** | **4.854** | 254,960 | 162,688 | 43,329 | 92,272 (56.7%) |

`-Q --help=target` confirms the three `openhw-cv64a6s` tunes resolve to 1 while `generic` stays at
4 and `rocket` at 3, so nothing outside this microarchitecture moved. **4.854 against `generic`'s
4.732 is +2.58%**, where the pipeline model alone was worth +1.18%.

Where the 2,821 cycles came from is worth recording, because it is not where the sweep's
instruction counts suggested. `core_bench_list` gives up 6,513 occupied cycles and takes on 5,315
stalls; `core_state_transition` sheds 2,511 stalls. So suppressing if-conversion helped the
branch-dense state machine, as expected, and in the pointer-chasing kernel it traded occupancy for
stalls at a net profit — the loads were already the critical path, so arithmetic removed from
around them was free.

**This is the second time the same shape has appeared.** §3a's load-latency sweep found the best
model says 3 where the hardware says 2; this finds the best `branch_cost` is the one that most
suppresses a transformation the hardware does not need. In both cases the accurate number and the
best-scheduling number differ, and in both the mechanism is that GCC is reasoning about a machine
property it cannot see — slack in one case, branch predictability in the other. Two instances is
not a pattern, but it is the question Embench would be bought to answer, and
`docs/gcc-deliverable.md` §3 now frames both that way.

### The break-even on one compiler, and the second load register — 2026-12-10

`branch_cost = 1` left the earlier break-even's numerator and denominator on different compilers,
which `cva6-multi` asked to have reunited. Re-measured with the shipped tune at each L1D latency,
all three tunes tried at each so the best is measured rather than assumed:

| target | `base` | `-lp1` | `-lp2` | best |
| --- | --- | --- | --- | --- |
| `profile_perf64_axi` — L1D 2 | **4.854** | 4.848 | 4.843 | 4.854 |
| `perf64_wt_lp1` — L1D 3 | 4.157 | 4.174 | **4.174** | 4.174 |
| `perf64_wt_lp2` — L1D 4 | 3.515 | **3.548** | 3.541 | 3.548 |

| | break-even frequency |
| --- | --- |
| first load-pipe register | **16.3%** |
| both registers | **36.8%** |
| the second one alone | **+17.6%** on top of the first |

**The matching tune stops mattering at longer latencies.** At L1D 3 the `-lp1` and `-lp2` tunes
tie, and at L1D 4 the `-lp1` tune beats the `-lp2` one that was built for it. The spread across
tunes at a given latency is 0.1-0.9%, against 14-27% between latencies, so the hardware dominates
and the §3a load-latency sweep's finding — that the best model is not the accurate one — is
visible here too but no longer worth acting on separately.

**The earlier cross-compiler figure held up.** 16.0% became 16.3% and 37.7% became 36.8%; the
prediction put to me was that `branch_cost = 1` would help *more* at longer latencies and drop the
break-even below 16.0%. It did not: the gain was +0.52% at L1D 2, +0.29% at L1D 3 and +1.20% at
L1D 4, so the ordering is not monotonic and the break-even moved the other way by 0.3 points. Not
a refutation of anything, but not the predicted direction either, and it is recorded because it
was offered as falsifiable.

### Replacement policy does not show on CoreMark, by construction

`docs/microarchitecture.md` §5c has the measurement and `micro/replacement.c` is the instrument.
The short version for this document: PLRU against RANDOM is **9 cycles in 240,521** on CoreMark at
a 3-cycle load, and 0 cycles with the `-lp1` tune. That is not a null result about the policy — it
is a statement about the benchmark. CoreMark's 2000 bytes of data against a 32 KiB 8-way L1D leave
almost no conflict misses to decide, and §5c's purpose-built walks show the policy is worth −22%
and +29% on two different access patterns.

**This is the clearest instance so far of §4's rule.** A measurement is only as good as the
workload's ability to exercise what is being varied, and the check for that belongs *before* the
run, not in the interpretation of a flat result afterwards.

### Embench across 18 benchmarks, and what CoreMark was over-stating — 2026-12-15

Asked for by the `cva6-multi` project, whose break-even for the third L1D cycle rested on CoreMark
alone, a benchmark whose hot kernel is three dependent loads deep. **These figures are an
Embench-derived ratio at reduced iteration counts, not an Embench score** — `scripts/embench.sh`
explains why in its header, and that wording should travel with any number taken from here.

Route (b) of `docs/gcc-deliverable.md` §2c's two options: reduced scale factors, the pin untouched.
Embench's `build_all.py`, its architecture configs and its reference scoring are all bypassed,
because none are needed to get cycle counts for one fixed binary across RTL builds —
`cook.py sw-compile` compiles the sources the way CoreMark already is. Every
`LOCAL_SCALE_FACTOR` is divided by 8 in a scratch copy of the source and **the rewrite is printed**,
because `-D` cannot override a later `#define` and a silent change to what a benchmark does is the
thing most likely to invalidate this later.

One compiler throughout, `branch_cost = 1`; the longer-latency arms reuse the shorter arm's ELFs
with the image `cmp`-ed before each run, so the RTL is the only variable. 72 runs, two tunes by two
L1D latencies by 18 benchmarks.

| | one tune throughout | best tune at each |
| --- | --- | --- |
| geomean | **9.23%** | 9.95% |
| median | **8.70%** | 8.70% |
| range | **0.08% – 23.92%** | 0.07% – 25.95% |
| CoreMark, for comparison | — | 16.30% |

**CoreMark over-states the cost of the first load-pipe register by about 1.8×**, and sits above 15
of the 18. So on a realistic mix the register must buy **9.2%** frequency rather than 16.3% — a
materially easier decision than the single-benchmark figure implied, and the measured confirmation
of a suspicion that was previously only argued.

**The spread is the deliverable, not the geomean.** Least to most sensitive, one tune throughout:

| benchmark | | benchmark | | benchmark | |
| --- | --- | --- | --- | --- | --- |
| `aha-mont64` | **0.08%** | `md5sum` | 7.06% | `wikisort` | 11.81% |
| `statemate` | 2.27% | `nettle-sha256` | 7.26% | `crc32` | 12.58% |
| `matmult-int` | 3.28% | `huffbench` | 8.57% | `sglib-combined` | 12.63% |
| `picojpeg` | 4.45% | `nettle-aes` | 8.70% | `edn` | 13.65% |
| `tarfind` | 5.28% | `qrduino` | 9.33% | `depthconv` | 20.84% |
| `slre` | 5.92% | `ud` | 11.32% | `nsichneu` | **23.92%** |

**Only one benchmark is effectively insensitive.** `aha-mont64` at 0.08% is 64-bit modular
arithmetic that barely touches memory. Everything else pays something, so "these are insensitive to
load latency entirely" is a statement about one benchmark and not about a class — which is the
opposite of what a reader would hope for and is why it is stated plainly.

**Two columns, because they answer different questions.** "One tune throughout" isolates the
hardware and is the figure for someone deciding whether to add a register. "Best tune at each"
answers what a shipped product would deliver if the compiler were retuned per configuration, and
therefore folds a compiler effect into a cache question. At 18 benchmarks they nearly converge,
9.23% against 9.95% — but they did **not** converge at five, where `matmult-int` alone made them
8.40% and 12.55%. The `-lp1` tune swings that one benchmark by 18% at a 2-cycle load and costs 1.2%
at 3 cycles; with five points that looked like a trend and with eighteen it is visibly a single
outlier.

### `xgboost` is excluded, for a reason worth stating

It fails in all four arms with `*** FAILED *** (tohost = 2147483647) after 2000013 cycles` — the
2,000,000-cycle cap at `rvfi_tracer.sv:54`. Its `LOCAL_SCALE_FACTOR` is already **1**, so route (b)
has nothing left to reduce, and the only remedy is raising `+time_out`, which means modifying the
pinned checkout. So it is 18 of 19, and the exclusion is structural rather than a dropped
inconvenience.

Note how it failed: the harness checks for `*** SUCCESS ***` rather than parsing a cycle count, so
a run killed at the cap is reported as a failure. Had it reported 2,000,013 cycles as a result,
`xgboost` would have appeared as the most load-latency-insensitive benchmark in the suite — both
arms identical, because both were truncated at the same cap. That is the failure mode §4 is about,
and it was designed against rather than noticed afterwards.

### What a 1.8× over-statement says about single-benchmark tuning

Every tuning decision in §3a before this point rested on CoreMark. Three of them now have a second
opinion: `branch_cost`, the load-latency model, and this break-even. Only the last has been checked,
and it moved by a factor of 1.8. That is not a reason to distrust the other two, but it is a
measured example of the size of the error a single benchmark can carry, and it belongs in any
argument about whether `branch_cost = 1` or `load_latency = 3` should be shipped on CoreMark's
evidence alone.

### Both tune fields swept across the 18, and one decision reversed — 2026-12-15

`scripts/embench.sh --extra` sweeps a flag the tune does not carry, so `branch_cost` needed no
compiler rebuild; `load_latency` is swept by the three tunes against one unchanged RTL, which is a
comparison of three *models* of the same machine. 18 benchmarks, `xgboost` excluded as before.

#### branch_cost: 1 was wrong, and 4 is now shipped

| | `bc=1` (was shipped) | `bc=2` | `bc=4` (now) | `bc=8` |
| --- | --- | --- | --- | --- |
| geomean, all 18 | — | −0.93% | **−1.12%** | −0.97% |
| median, all 18 | — | −0.01% | +0.01% | +0.01% |
| geomean, excluding `matmult-int` | — | +0.46% | +0.26% | +0.42% |
| benchmarks won | 7 | 6 | 2 | 3 |

**The geomean is one benchmark, and so is the decision.** `matmult-int` runs 282,199 cycles at 1 and
220,458 at 2, 4 and 8 alike — **21.9%** — while the other seventeen are flat to a fraction of a
percent. Exclude it and every alternative is slightly *worse* than 1; include it and 1 is the only
value that falls off a cliff. The median says the field barely matters; the cliff says which value
not to pick.

**The price, stated rather than discovered.** `slre` — a branch-dense regex matcher, the workload a
low `branch_cost` is genuinely right for — is **4.20% worse** at 4 than at 1. CoreMark drops from
4.854 to **4.7934** CM/MHz, measured, still +1.30% over `generic`'s 4.732. The trade is a
single-benchmark optimum for behaviour that holds across a suite.

**This reverses §3a's own decision of 2026-12-10.** That entry set 1 from a CoreMark sweep and
recorded the caveat that one benchmark whose branches predict well is not a licence to suppress
if-conversion for everyone. The caveat was the whole story. The entry stands as written — it was
right about its evidence and explicit about its limits — and this supersedes it.

#### load_latency: the CoreMark result does not survive, and the question is closed

| | `=2` (accurate, shipped) | `=3` | `=4` |
| --- | --- | --- | --- |
| geomean, all 18 | — | −0.76% | +1.14% |
| geomean, excluding `matmult-int` | — | **+0.36%** | +1.15% |
| benchmarks won | **10** | 6 | 2 |
| worst single regression | — | +3.34% (`qrduino`) | **+13.96%** (`md5sum`) |

So the striking earlier finding — that a model claiming 3 beats the accurate 2 on hardware that
does 2 — was a **single-benchmark artefact**. `matmult-int` is 18.0% faster with the pessimistic
model and nothing else in the suite behaves that way; CoreMark's hot kernel is a three-deep pointer
chase and responds the same, which is why CoreMark alone said 3. Two benchmarks of one shape are
not grounds for shipping a latency the hardware does not have. `load_latency = 0` stands, and
`docs/gcc-deliverable.md` §3 no longer lists it as open.

#### What `matmult-int` being the hinge for both actually means

The same benchmark decides both sweeps, in the same direction: it gains enormously from anything
that hands the scheduler more slack — a pessimistic load latency, or a branch cost high enough to
stop if-conversion eating the slack it has. It is a dense integer matrix multiply, a tight
dependent accumulation over strided loads. Seventeen other workloads are indifferent.

Two consequences worth carrying forward. **A tune fitted to CoreMark is a tune fitted to that
shape**, because CoreMark's dominant kernel shares it — which is the mechanism behind the 1.8×
over-statement measured in the Embench entry above, not a coincidence alongside it. And **a geomean
over 18 benchmarks is not robust when one of them moves 20%**: the median and the
leave-one-out figure were what made both of these readable, and neither sweep should have been
reported on its geomean alone.

**This number is not a reportable CoreMark score.** EEMBC requires a run of ten seconds or more and
this is one iteration. CVA6's own `coremark.py` also uses `iterations = 1`, so its CI figures carry
the same caveat. It is sound for A/B comparison on identical RTL and useless as a published
figure.

## 4. What invalidates a measurement

Recorded because each of these has to be its own commit, never folded into a codegen change:

- **A CVA6 pin bump.** Different RTL, different cycles. `docs/pins.md`.
- **A Verilator bump.** Pinned to 5.050 because CVA6 pins it; a different simulator version is a
  different measurement even on identical RTL.
- **A target change.** `profile_perf64_axi` has `SuperscalarEn = 1`; 17 of the 33 targets do not,
  and a number from one says nothing about the other.
- **An `-march` change.** Including adding an extension the RTL implements but `isa.yml` omits
  (`docs/isa-profile.md` §3) — that is an ISA change masquerading as a tuning change.
- **A baseline GCC bump.** The A/B is against a stated compiler, not against "upstream".
- **An assertion the candidate exploits and the baseline cannot see.** Added 2026-12-06 from the
  LVX work, where it was learned the hard way. If the tuned arm acts on `#pragma GCC ivdep` or
  `safelen` and the baseline arm cannot observe it, the measurement is of the pragma and not of the
  compiler change — and it overstates the candidate hardest on exactly the loops where the
  assertion matters most. **A baseline that cannot see an assertion its rival exploits is not a
  baseline.** Either both arms see it, or neither does, or the difference is stated beside the
  number. The same rule covers flags: two arms differing in anything but the change under test are
  not an A/B.

## 5. Order, and why

1. The harness, with §1's baseline-against-baseline zero result. Nothing is measurable until this
   holds.
2. `openhw-cv64a6s.md`, validated with `pipeline-checker` and then against the RTL with `cycle_diff.py`.
   This is the one place the two rungs cross-check each other.
3. `openhw_cv64a6s_tune_info`, filling in `docs/gcc-deliverable.md` §3's open fields, each with the
   measurement that produced it.
4. LMS (`docs/lms.md`), which consumes all of the above.

## 6. Open items

- **The compiler exists; nothing has been measured.** A `riscv-none-elf` GCC 17.0.0 is built and
  installed (README, "State"), so §1's `TOOLS_PATH` is now a real path. Still not run:
  `bender checkout`, the Verilator build, the Spike build, any benchmark, and §1's
  baseline-against-baseline zero check — which remains the first thing to do. Every simulation
  command here is still read from the recipes rather than from a transcript.
- Whether `perf-model/model.py` works unmodified for a 64-bit superscalar target, or whether its
  README's instructions for emitting cycle numbers into the trace need the target's own patch.
- Whether Embench-IoT builds against this target's `link.ld` and bare-metal environment without
  work. CVA6's CI does not run it.
- Whether `flows/recipes/questa_testharness_*.py` work with Questa One unchanged. The recipes
  predate the rebranding and have not been read against it. Availability is also
  clone-location-dependent, so the Verilator path has to stand alone regardless.
- No baseline recorded. §1's zero test is the first thing to do and has not been done.
