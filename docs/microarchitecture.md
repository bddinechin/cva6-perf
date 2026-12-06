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
