# What CVA6S is, read out of the RTL

**Status:** record, 2026-12-06. Every fact below is read from
`openhwfoundation/cva6` at commit `8a90a4833aa0884881d4c53ebf6fddeaff26c24f`, target
`profile_perf64_axi`, and is cited to the file it came from. Nothing here is taken from
arXiv 2505.03762, which describes **CVA6S+** — CVA6S plus branch prediction, register renaming and
forwarding improvements — because that paper describes a design and the pin describes the machine
we compile for
(`docs/pins.md`, and the standing rule that upstream is not what we build).

`§1` is the configuration. `§2` is the structure. `§3` is the pairing table, which is the whole
reason this document exists. `§4` is latency. `§5` turns all of it into GCC parameters.

## 1. The configuration

There is no "CVA6S core" and no CVA6S branch. `SuperscalarEn` is a per-target RTL parameter on
`main`, set by 16 of the 33 targets under `config/target/`. We compile for one of them.

From `config/target/profile_perf64_axi/rtl_cfg_pkg.sv`:

| | |
| --- | --- |
| `XLEN` | 64 |
| `SuperscalarEn` | **1** |
| `ALUBypass` | **1** |
| `NrCommitPorts` | 2 |
| `NrScoreboardEntries` | 8 |
| `RVF`, `RVD`, `RVA`, `RVB`, `RVC` | 1 |
| `ZKN`, `RVZiCond`, `RVZiCbom`, `RVZicntr`, `RVZihpm`, `RVZifencei` | 1 |
| `RVV`, `RVH`, `RVZCB`, `RVZCMP`, `RVZCMT`, `CvxifEn` | 0 |
| `NrLoadBufEntries` | 16 |
| `MaxOutstandingStores` | 7 |
| `NrLoadPipeRegs`, `NrStorePipeRegs` | 0 |
| `RASDepth` | **2** |
| `BTBEntries` | 32 |
| `BPType`, `BHTEntries`, `BHTHist` | `PH_BHT`, 256, 4 |
| I-cache | 16 KiB, 4-way, 128-bit line |
| D-cache | 32 KiB, 8-way, 128-bit line, `CACHE_WB` |
| `MemSubsystem` | `MEM_HPDCACHE_AXI` |
| `MmuPresent`, `RVS`, `RVU` | 1 (Sv39; ITLB 16, DTLB 16, shared TLB 64) |
| `PerfCounterEn`, `CVA6ConfigRvfiTrace` | 1 |

`RVV` is 0, so none of this is vector work. `RVB` and `RVZiCond` are 1, so Zba/Zbb/Zbs and
`czero.*` are in the instruction selection space.

Three parameters that matter are not in that file at all — they are **derived** in
`core/include/build_config_pkg.sv`, and reading only the target config gets them wrong:

| Derived | Value when `SuperscalarEn` | Line |
| --- | --- | --- |
| `FETCH_WIDTH` | 64, and `SuperscalarEn` is then gated on `INSTR_PER_FETCH > 1` | 48, 55 |
| `NrIssuePorts` | 2 | 57 |
| `SpeculativeSb` | **1** — it *follows* `SuperscalarEn`, it is not independently set | 58 |
| `NrALUs` | **2** | 60 |
| `NrRgprPorts` | **4**, not 6. The 6-port variant is present but commented out at line 106 | 105 |
| `NrWbPorts` | 4 (5 with CVXIF, which is off) | 21, 107 |

`NrRgprPorts = 4` across two issue slots means **two GPR source operands per slot**. That is a
structural ceiling, not a scheduling preference.

## 2. The structure: the two ALUs are not interchangeable

From `core/alu_wrapper.sv`, which is 48 lines of substance and worth reading whole:

- ALU0 is instantiated `HasBranch(1'b1)`; ALU1, under `if (CVA6Cfg.SuperscalarEn)`, is
  instantiated `HasBranch(1'b0)`. **A branch resolves only in slot 0.** The second slot
  physically cannot take one.
- ALU1's `operand_a` and `operand_b` are rewritten combinationally from `result_o[0]` —
  ALU0's result — under `alu_bypass_i.rs1_from_rd` and `.rs2_from_rd`. So **ALU0's result reaches
  ALU1 in the same cycle, and only in that direction.** There is no ALU1 → ALU0 path.
- ALU1's `fu_data_cpop_i` is wired to the *unbypassed* `fu_data_i[1]`. **`cpop` and `cpopw` are
  outside the bypass**, which `core/issue_read_operands.sv:311` then makes explicit.

And from `core/ex_stage.sv:510-514`, the second ALU has no writeback port of its own: it shares
the FPU's. `fpu_valid_o = fpu_valid || |alu2_valid_i`, and `fpu_early_valid_i` sets
`fus_busy[0].alu2`. **An FP result in flight takes the second ALU slot away.**

### The ALU0 → ALU1 bypass, in detail

Worth setting out at length, because "bypass" undersells it and the name misleads.

**It is not a pipeline bypass.** Ordinary forwarding routes a *registered* result from a later
stage back to an earlier one, cutting a latency from N cycles to 1. This routes ALU0's
**combinational output** into ALU1's operand mux inside the same clock period —
`core/alu_wrapper.sv`, in an `always_comb`:

```systemverilog
fu_data_bypass = fu_data_i[1];
if (alu_bypass_i.rs1_from_rd) fu_data_bypass.operand_a = result_o[0];
if (alu_bypass_i.rs2_from_rd) fu_data_bypass.operand_b = result_o[0];
```

`result_o[0]` is ALU0's result and `fu_data_bypass` is ALU1's input, so within one cycle:

```
  operands ──> ALU0 ──> result_o[0] ──┬──> writeback (slot 0)
                                      │
                                      └──> mux ──> ALU1 ──> result_o[1]
  operands ──────────────────────────────> mux
```

The two ALUs are **serially composed within one clock period**. The producer's latency *as seen by
the consumer* is not 1 cycle, it is **zero**: two dependent instructions execute and retire in the
same cycle. `alu_bypass_t` is two bits — `rs1_from_rd`, `rs2_from_rd` (`core/include/ariane_pkg.sv:532-534`)
— so it can feed either or both of ALU1's operands. `add t0,a,b` then `add t1,t0,t0` fires both.

**It fires only when all of these hold** (`core/issue_read_operands.sv`):

1. `ALUBypass = 1` and `SuperscalarEn = 1`. Both hold for this target (§1), and
   `build_config_pkg.sv:61` makes `ALUBypass` conditional on `SuperscalarEn`.
2. Both slots are ALU ops and neither is `cpop`/`cpopw` — line 311:
   ```systemverilog
   assign is_alu_bypass =
     (issue_instr_i[0].fu == ALU && issue_instr_i[1].fu == ALU) &&
     !((issue_instr_i[0].op inside {CPOP, CPOPW}) || (issue_instr_i[1].op inside {CPOP, CPOPW}));
   ```
3. A real RAW across the slots: `rs1` or `rs2` of slot 1 equals `rd` of slot 0, non-zero, same
   register file class, and slot 1 is not taking an immediate in that position (lines 619-643).
4. **The pair actually co-issues** — line 1055 is what makes this strict:
   ```systemverilog
   assign alu_bypass_n = &issue_ack_o ? alu_bypass : '0;
   ```
   `&issue_ack_o` is the AND-reduction over both slots. If only slot 0 issued, the bypass is
   zeroed. `alu_bypass_q` then carries it across the issue→EX boundary, so it is live in the cycle
   where both instructions execute.

**Why it is an ordering property and not a latency.** There is no `result_o[1]` → ALU0 path; the
mux exists only on ALU1's inputs. Slot 0 takes the earlier instruction in program order, so the
bypass fires only when *the producer immediately precedes the consumer in program order and the
two issue as a pair*. Swap them, or separate them by one instruction, and nothing forwards. This
is why it cannot be expressed as a `define_bypass`, which is keyed on instruction types and yields
a latency: the benefit here is a function of slot assignment and adjacency, which are facts about
the schedule rather than about the pair.

**What it costs when it does not fire.** The `else` branches at lines 626 and 638 raise
`stall_raw[1]`: slot 1 does not issue and goes alone the next cycle. So the ALU-to-ALU case is the
*only* exception the hardware makes — `load`→use, `mul`→use and FP→use all lose the pair.

**Why `cpop` is carved out.** `alu2_i` has two operand sources: `.fu_data_i(fu_data_bypass)`,
muxed, and `.fu_data_cpop_i(fu_data_i[1])`, which is the raw unmuxed input. The popcount datapath
takes its operand on a port the mux does not reach — almost certainly timing, since popcount is
the long pole in that ALU and another mux in front of it would eat the frequency the whole
construct is spending.

**What it buys.** Dependent ALU chains are ubiquitous: address arithmetic, shift-add sequences,
Zba's `sh1add`/`sh2add`, bit manipulation. Without this they serialise to 1 IPC on a two-wide
machine and the second slot idles on exactly the code that most wants it. This is the mechanism
that recovers issue width on dependent code, and it is why operand forwarding is one of the three
improvements the CVA6S+ paper counts.

**What it costs.** Two ALUs in series in one clock period is a long path. That `ALUBypass` is a
parameter at all, and that `cpop` is excluded, both point at the frequency being paid for. And
per the paragraph above this one, an in-flight FP result takes ALU1 — and with it the bypass —
away entirely.

### Is it macro-op fusion?

A reasonable reading, and the answer is **no on the mechanism, yes on the part that matters to a
compiler** — which makes the question more useful than a flat answer either way.

**Not fusion, mechanically.** Nothing is fused. The two instructions stay separate everywhere:

| | real macro-op fusion | the CVA6S bypass |
| --- | --- | --- |
| detected at | decode or predecode | **issue** (`issue_read_operands.sv`) |
| issue slots used | one | **two** |
| scoreboard entries | one | **two** |
| writeback ports | one | **two** — ALU0's own, and ALU1 on the FPU's |
| commit ports | one | **two** (`NrCommitPorts: 2`) |
| the producer's `rd` | often never materialised | **written to the register file** |
| what the pair becomes | a single internal operation | still two operations, plus 2 bits of mux control |

Resource consumption is *unchanged*. Fusion's win is that the pair gets cheaper; this bypass's win
is only that the pair stops being serialised. A better descriptive name is dependent-pair
chaining, or same-cycle ALU cascading.

**But fusion-like in every respect a compiler sees.** Both are pattern-matched on an *adjacent,
ordered* pair with type restrictions; both are invisible to the ISA; and both are produced by
instruction *placement* rather than instruction selection — so the compiler's job has the same
shape in both cases. GCC's mechanism for "keep this pair adjacent because the hardware rewards it"
is exactly the macro-fusion hook, `TARGET_SCHED_MACRO_FUSION_PAIR_P`, documented in `target.def`
as: *"the scheduler will put them into a sched group, and they will not be scheduled apart"*,
implemented as `SCHED_GROUP_P (insn) = 1` at `sched-deps.cc:2872` and `:2881`, and consulted when
both insns are `single_set` — which two ALU ops are. RISC-V already has the infrastructure in
`gcc/config/riscv/riscv-fusion.cc` and `fusible_ops` in `riscv_tune_param`.

So the reading is wrong about the hardware and right about the modelling, and the modelling is the
actionable half: `docs/gcc-deliverable.md` §4 carries it as a candidate representation. Note also
that the fusion hook supplies **adjacency without touching latency**, which is precisely the
"model it optimistically and make adjacency a constraint" option that `docs/lms.md` §6 records —
reached with existing generic machinery rather than anything new.

**One caveat before adopting the framing.** `SCHED_GROUP_P` is a *hard* constraint: the scheduler
then cannot separate the pair even where separating them would be better — slotting a load between
them, say. Real fusion makes a pair unconditionally cheaper, so gluing it is always safe. This
bypass only pays *if the pair co-issues*, and §3's table has cases where it will not. Treating it
as fusion therefore risks over-constraining the scheduler, and how often that costs more than the
bypass gains is unmeasured.

## 3. The pairing table

This is the authoritative statement of what may dual-issue with what, from the `fus_busy[1]`
block at `core/issue_read_operands.sv:364-431`, evaluated with `SpeculativeSb = 1` because §1
shows it follows `SuperscalarEn`.

Two rules hold unconditionally: **CSR never issues in slot 1**, and **CVXIF never issues in
slot 1**. Then, by what is in slot 0:

| Slot 0 | Slot 1 may **not** be | Effect |
| --- | --- | --- |
| `CSR` | anything (`fus_busy[1] = '1`) | a CSR access is a one-wide region |
| `CTRL_FLOW` | `ALU`, `CTRL_FLOW`, `CSR`, `STORE` | a load, a multiply or an FP op still pairs with a branch; an ALU op or a store does not |
| `ALU` | `ALU`, `CTRL_FLOW`, `CSR` — *unless* `use_alu2[0]`, in which case only `alu2` | the ALU-pair case, see below |
| `MULT` | `MULT` | one multiplier |
| `FPU`, `FPU_VEC` | `FPU`, `FPU_VEC`; plus `LOAD`/`STORE` if slot 1 is an FP load or store | one FPU |
| `LOAD`, `STORE` | `LOAD`, `STORE`; plus `FPU`/`FPU_VEC` if slot 0 was an FP load or store | **one LSU** |
| `NONE` | `NONE` | |

Note what the `CTRL_FLOW` row says, since it is the opposite of the usual intuition: with
`SpeculativeSb` the machine *will* speculate a second instruction past a branch, but only one
that is neither an ALU op, a branch, a CSR access, nor a store. The store buffer cannot be
partially flushed, which is why stores are excluded.

### The RAW rule across slots, and the one exception

From `core/issue_read_operands.sv:619-643`. If `rd` of slot 0 equals `rs1` or `rs2` of slot 1
(non-zero, and the same register file class), then:

- if `is_alu_bypass` — defined at line 311 as **both slots `ALU` and neither op in
  `{CPOP, CPOPW}`** — the operand is forwarded and **the dependent pair issues together**;
- otherwise `stall_raw[1]` is raised and **the pair breaks**: slot 1 goes alone the next cycle.

So the machine has exactly one same-cycle dependent-pair capability, and it is ALU-to-ALU,
producer-first. Everything else — `load` → use, `mult` → use, `FPU` → use — costs the pair.

## 4. Latency

- **Multiply.** `core/multiplier.sv` has a single `always_ff` stage and `mult_ready_o` is
  unconditional ("just a dumb pipelined multiplier", `core/mult.sv:47-49`). Latency 2, fully
  pipelined, throughput 1.
- **Divide.** `core/serdiv.sv` is iterative: a counter seeded from a leading-zero count
  (`cnt_d = load_en ? div_shift[...] : cnt_q - 1`), with `IDLE`/`DIVIDE`/`FINISH` states. The
  latency is **data-dependent**, and short operands finish early.
- **Multiply beats divide for the result bus.** `core/mult.sv:49` is
  `assign div_ready_i = (mul_valid) ? 1'b0 : 1'b1`. A multiply in flight delays a division's
  writeback, so mixed multiply/divide code has a hazard that neither instruction's own latency
  predicts.
- **FPU** is cvfpu, pinned by CVA6's own `Bender.yml` at `openhwgroup/cvfpu` rev `3eb6afe`.
  Latencies are a cvfpu parameter question and are **not yet read out**; see §6.

## 5. What each fact becomes in GCC

The point of §1–§4. The left column is a fact with a file behind it; the right column is the
GCC knob it constrains. `docs/gcc-deliverable.md` turns this into the actual edits.

| RTL fact | GCC consequence |
| --- | --- |
| `NrIssuePorts = 2` | `issue_rate = 2` in `riscv_tune_param` |
| Branch only in ALU0 (`HasBranch`) | the DFA's branch reservation takes slot 0; a branch cannot be the second of a pair |
| `CTRL_FLOW` in slot 0 blocks `ALU` and `STORE` in slot 1 | **do not** place an ALU op or a store immediately after a branch — it will not pair. A load or multiply will |
| CSR serialises both ways | an `mcycle` read around a region of interest costs more than its latency suggests; see `docs/methodology.md` §4 |
| ALU0 → ALU1 same-cycle bypass, one direction | a dependent ALU pair costs 1 cycle, not 2 — **but only producer-first and adjacent**. This is an ordering property, so `define_bypass` alone does not capture it |
| `cpop`/`cpopw` outside the bypass | they need their own reservation; a dependent `cpop` pair stalls where any other ALU pair would not |
| every other cross-slot RAW breaks the pair | load-use and mult-use want ≥1 independent instruction between them, which is ordinary list-scheduling — but the *cost* of getting it wrong is a lost slot, not just a bubble |
| one LSU | two memory ops never pair. Clustering loads is actively wrong here; interleave memory with ALU work |
| one multiplier | two multiplies never pair |
| FP in flight steals ALU2 | in FP-heavy regions the machine is effectively one-wide for integer work. Scheduling integer address arithmetic *into* an FP region does not buy a slot |
| `NrRgprPorts = 4` | two GPR sources per slot; no three-source GPR pairing to hope for |
| multiply latency 2, pipelined | `int_mul = {2, 2}` as a first value |
| divide iterative, data-dependent | `int_div` is an average, not a bound. Whether `use_divmod_expansion` pays is an open measurement, not a guess |
| D-cache line 128 bit (16 B) | `by_pieces` and `overlap_op_by_pieces`; the natural block move is 16 B |
| `RASDepth = 2` | `has_ras` is nominally true, but **two deep**. A call nest deeper than two mispredicts on return, which is most real code |
| BTB 32, BHT 256 × 4-bit | what `branch_cost` has to represent |
| `NrScoreboardEntries = 8`, `MaxOutstandingStores = 7` | the window the scheduler is filling |

## 5a. Measured on the RTL, 2026-12-07

`micro/latency.c` run on a Verilator 5.050 model, read out of the RVFI trace by
`scripts/trace-latency.py` rather than printed (the harness console cannot be used — see
`docs/reproducing.md` §7). Each figure is net of a loop overhead derived from the ALU test rather
than assumed. 20 iterations, 4 KiB working set warmed first, so loads are **hits**.

| cycles per operation | `CACHE_WB` (the pin) | `CACHE_WT` | WB + `NrLoadPipeRegs=1` |
| --- | --- | --- | --- |
| dependent load (load-to-use) | **1.91** | 1.91 | **2.91** |
| independent loads (throughput) | **0.93** | 0.93 | 0.93 |
| dependent `addi` chain | **0.50** | 0.50 | 0.50 |
| independent `addi` chain | 0.53 | 0.53 | 0.53 |
| load then dependent use | 1.00 | 1.00 | 1.48 |
| stores | **1.81** | **2.67** | 1.81 |
| whole benchmark (cycles) | 3947 | 4284 | 4595 |

**Load-to-use latency is 2.** §4 previously had no figure and `openhw-cv64a6s.md` guessed 3.

**The ALU0→ALU1 bypass fires, and it is worth a factor of two.** A *dependent* `addi` chain costs
0.50 cycles per operation — the same as an independent one at 0.53 — with 180 of 183 occupied
cycles retiring two instructions. Dependence between adjacent ALU operations is free. The
pipeline model does not represent this, so GCC costs such a chain at 1.0; `docs/gcc-deliverable.md`
§4 is therefore worth a factor of two on dependent integer code rather than a tidiness question.

**One load return-path register costs exactly one cycle of load-to-use latency and nothing else.**
`NrLoadPipeRegs` adds registers to that path, "to trade-off IPC vs. cycle time"
(`core/load_store_unit.sv:536-538`). Forging one in moved the dependent chain 1.91 → 2.91 and left
throughput, both ALU rates and stores unchanged to two decimals. A technique that responds by
exactly the right amount to a known one-cycle perturbation is measuring what it claims to.

**Stores cost about two cycles, and the write buffer is not why.** This was first explained here as
write-buffer throttling (`cbufEntries = 7` under write-back). **That was wrong, and `CACHE_WT`
disproved it**: removing the write-back path made stores *worse*, 1.81 → 2.67, so the buffer is
mitigating the cost rather than causing it. The residual is structural, and matches HPDcache's own
description of the `lowLatency` option CVA6 sets unconditionally — *"Enable fast loads. Perform
loads in 1 cycle at the cost of structural hazard for stores"*
(`hpdcache_pkg.sv`, set at `cva6_hpdcache_subsystem.sv:209` and `:366`). The two-cycle store is
the price of the fast load, deliberately.

### Multiply, divide and branches, measured — 2026-12-09

`micro/muldivbr.c`, same method as above: `-O2`, numbers read from the RVFI trace by
`scripts/trace-latency.py`, differences taken against a control that shares the loop so the
overhead cancels. These replace the three figures `openhw-cv64a6s.md` still marked
`PROVISIONAL`.

**The multiplier is latency 2 and pipelined, and both halves of that needed separate tests.**

| | cycles per op |
| --- | --- |
| dependent `mul` chain | **1.96** |
| independent `mul` stream | **1.11** |
| dependent `mulh` chain | 1.96 |

A dependent chain gives the latency and an independent stream gives the throughput; only the
second distinguishes "one register stage" from "pipelined", and `core/mult.sv`'s description of
itself as "just a dumb pipelined multiplier" is accurate on both counts. `mulh` takes the same
path as `mul`.

**Division costs one cycle per quotient bit, and is therefore not one number.** `core/serdiv.sv`
is iterative with `cnt_d = (load_en) ? div_shift : cnt_q - 1` (line 165), and `div_shift` comes
from the difference in leading zeros between the operands — so the cost tracks the *quotient's*
bit length, not the operand width.

| quotient bits | 0 | 8 | 29 | 63 |
| --- | --- | --- | --- | --- |
| cycles per divide | ~2.7 | **7.9** | **28.9** | **62.9** |

Linear across the whole range, on a base of about 2.7, so **3 to 66 cycles end to end**. Divide
by zero is short-circuited and costs the base. Independent divides cost the same as dependent
ones, so the divider has no overlap at all and throughput equals latency — one serial unit, as
`div_ready_i = mul_valid ? 0 : 1` implies.

This is good news for real code and bad news for the model. Ordinary program divisions have small
quotients and so are far cheaper than the worst case; but a `define_insn_reservation` must name one
occupancy, `genautomata` fixes it at build time, and no hook varies it per operand. 34 is kept
because it is the cost of a 31-bit quotient, which is what 32-bit integer division produces.

**A mispredicted branch costs about 6 cycles.** The same instruction sequence over a constant
array and over a random one, so the difference is the pipeline flush and nothing else:

| | cycles/iteration | instructions/iteration |
| --- | --- | --- |
| predictable branch | 5.505 | 7.00 |
| unpredictable branch | **8.095** | 6.50 |
| branchless equivalent | **5.006** | 9.00 |

The random arm executes **2,056 fewer** instructions and takes **10,607 more cycles** over about
2,048 mispredicts, which puts the penalty at **5.7 to 6.2 cycles** depending on what one charges
for the taken jump the predictable arm executes and the random arm half-skips. Six cycles is the
depth of this frontend, which is the expected answer and the reason to believe the number.

Note the third row, because it is the one that matters for the compiler: **removing the
unpredictable branch bought 3.09 cycles for 2.5 extra instructions.** `docs/methodology.md` §3a
shows why that does *not* settle what `branch_cost` should be.

**Two traps, recorded because both produced a plausible non-result first.** Written as C loops the
branch tests were if-converted at `-O3` into exactly the branchless third row, measuring nothing.
Rewritten in assembly, `-fipa-icf` then merged the two identical bodies: the build emitted
`t_branch_pred.constprop.0` and no `t_branch_rand` at all, which would have given two identical
measurements of one function. `noinline` does not prevent that and `noipa` does; all ten symbols
are now checked distinct before the run.

### The configuration risk, and what it costs

**Load-to-use latency is a per-target RTL parameter, not a property of CVA6S.** The superscalar
targets disagree: `profile_perf64_axi` and `cv32a65x` use `NrLoadPipeRegs = 0`,
**`summit_dammastock` uses 2**. If production silicon adds registers for timing closure, a
compiler tuned for 2 will stall on every dependent load-use pair it could have scheduled around.

What that costs, from the measurement: **+1 cycle of latency per register, and nothing else.** The
effect on real code is entirely a function of how often a load's result is needed immediately and
cannot be hidden. The bounds from this benchmark are **0% for load-latency-insensitive code and
about +52% for pure pointer chasing**; the +16.4% whole-benchmark figure is the weighted average of
a mix chosen to expose latency and is *not* a prediction for real code. What is bought in exchange
is frequency, which simulation cannot measure — whether a cycle of load latency pays for the clock
it enables is a synthesis question.

`docs/gcc-deliverable.md` §3a records how the compiler side is parameterised for this.

### Two HPDcache options CVA6 does not expose

- **Replacement policy.** HPDcache offers `HPDCACHE_VICTIM_RANDOM` and `HPDCACHE_VICTIM_PLRU`
  (`hpdcache_pkg.sv:29-32`, a one-bit enum). CVA6 **hardcodes RANDOM** at
  `cva6_hpdcache_subsystem.sv:185` and `:329`, reachable from no target parameter, so
  `hwconfig-forge` cannot change it. **Now measured** — §5c — and the earlier claim here that
  random replacement is simply "worse and noisier than an LRU model predicts" was too kind to
  PLRU: it is a trade, worth 22% on one access pattern and costing 29% on another. Exposing it as
  a parameter is still a one-line CVA6 change worth proposing, precisely because the right choice
  is workload-dependent.
- **`lowLatency`.** Also hardcoded to 1, and per the measurement above it is what the two-cycle
  store buys.

Write policy, by contrast, *is* a target parameter: `CacheWritePolicy` drives HPDcache's `wtEn`
and `wbEn` at `cva6_hpdcache_subsystem.sv:360-365`, and `CACHE_WT_WB` enables both.

## 5c. The two replacement policies, measured — 2026-12-10

`HPDCACHE_VICTIM_PLRU` is not reachable from a target parameter, so this needed an RTL change.
It was made **without touching the pin**: a `cp -al` hardlink copy of the checkout at
`cva6-plru`, the link broken on `core/cache_subsystem/cva6_hpdcache_subsystem.sv` alone, and
`RANDOM → PLRU` on its two lines. `git diff` on the pinned file is empty and `cva6.sv` still
shares an inode between the two trees, so the pin is verifiably intact. The copy's `build/` was
deleted first: it was hardlinked too, and anything written in place there would have corrupted
the pinned tree's artifacts.

**CoreMark cannot answer this question, and that had to be established before measuring.** Its
data is `TOTAL_DATA_SIZE` = 2000 bytes against a 32 KiB 8-way L1D — 6% of capacity — so there are
almost no conflict misses for a policy to decide differently. Measured anyway, same ELF on both
builds, at a 3-cycle load:

| | RANDOM | PLRU |
| --- | --- | --- |
| `-mtune=openhw-cv64a6s` | 4.158 | 4.158 (−9 cycles in 240,521) |
| `-mtune=openhw-cv64a6s-lp1` | 4.175 | 4.175 (0 cycles) |

**So `micro/replacement.c` exists**, which forces the collisions CoreMark does not have. The
geometry comes from the configuration rather than from assumption: 32768 / (8 × 16) = 256 sets, so
addresses 4096 bytes apart contend for one set. The walk is a dependent chain, because with
independent loads the MSHRs would overlap the misses and hide the effect under test.

| access pattern | lines/set | RANDOM | PLRU | Δ |
| --- | --- | --- | --- | --- |
| hot set + stream | 7 reused + 1 streaming | 16,372 | **12,744** | **−22.2%** |
| cycled, one over associativity | 9 | 15,178 | **19,644** | **+29.4%** |
| cycled, exactly associativity | 8 | 11,400 | 11,309 | −0.8% |
| cycled, far over — **the control** | 64 | 167,974 | 167,995 | **+0.01%** |

**The control is what makes the rest readable.** Both policies are helpless at 64 lines per set,
and they agree to 21 cycles in 168,000. Without that row, a difference where one was expected
could not be distinguished from "the build changed".

**PLRU is a trade, not an improvement.** It wins by 22% where reuse fits inside the associativity
and something must be evicted — a hot working set with streaming traffic through it, which is what
a great deal of real code looks like. It loses by 29% on a cyclic walk one line over
associativity, which is LRU's textbook worst case and is what a strided loop over a
slightly-too-large array does. Neither figure is the answer on its own.

**And one of these four cases was a mistake worth keeping.** The 8-line case was built expecting
PLRU to win, on the reasoning that LRU never evicts a line that is about to be used. That
reasoning is wrong: when the working set exactly fits, nothing is ever evicted, so no policy can
distinguish itself and the −0.8% is warm-up. The hot-set-plus-stream case was added afterwards and
is what the first case should have been. The file says so, so that nobody re-derives the same bad
expectation from it.

## 6. Not yet read out

- **cvfpu latencies** at rev `3eb6afe` for this configuration — needed for `fp_add`, `fp_mul`,
  `fp_div`. §4 stops short of guessing them.
- **The `use_alu2[0]` condition** at line 322 is
  `is_alu_bypass || slot1 ∈ {FPU, FPU_VEC} ? fus_busy[i].alu : !fus_busy[i].alu2`. The §3 table
  records its effect on the `ALU` row but the full interaction with `fpu_early_valid_i` has not
  been traced.
- **The frontend.** `FETCH_WIDTH = 64` with RVC means 2 to 4 instructions per fetch and an
  instruction queue (`core/frontend/instr_queue.sv`) between fetch and decode. Whether alignment
  of a hot loop to a fetch boundary is worth a `loop_align` value is unmeasured.
- **Whether `RASDepth = 2` is really the shipped value** or an artefact of this profile. The
  other 15 superscalar targets have not been surveyed for it.
