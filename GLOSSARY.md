# Glossary

The project's vocabulary. Each term gives what it means here and, where the usual alternative
misleads, what to avoid saying instead.

**CVA6S** — the CVA6 core built with `SuperscalarEn = 1`: two issue ports, two commit ports, two
ALUs, `SpeculativeSb`. *Avoid* "the CVA6S core" and "the CVA6S branch": it is a per-target RTL
parameter on `main`, set by sixteen of thirty-three targets, not a fork and not a separate design.

**CVA6S+** — the design of arXiv 2505.03762, which adds branch prediction, register renaming and
forwarding improvements on top of CVA6S. *Avoid* using it interchangeably with CVA6S; this project
compiles for whatever the pinned commit's target configuration says, and `docs/microarchitecture.md`
reads that out of the RTL rather than from the paper.

**Target** — a directory under CVA6's `config/target/` carrying an `rtl_cfg_pkg.sv`, an `isa.yml`,
a `spike.yaml` and a linker script. The unit of configuration here. *Avoid* "variant" and "config",
which are used for other things upstream.

**`profile_perf64_axi`** — this project's target. *Avoid* calling it "the 64-bit CVA6S", since
several other targets are also 64-bit and superscalar with different scoreboard depths and
branch predictors.

**Issue slot** — one of the two issue ports, slot 0 or slot 1. They are **not** interchangeable:
only slot 0 resolves branches, and only slot 1 reaches the second ALU. *Avoid* "issue width" when
the asymmetry is what matters.

**Pairing** — two instructions issuing in the same cycle. Governed by the table in
`docs/microarchitecture.md` §3, which is a function of what is in slot 0. *Avoid* "dual issue" as a
verb for something the compiler does; the hardware pairs, the compiler arranges.

**ALU bypass** — the combinational path from ALU0's result into ALU1's operand mux, within one
clock period, enabled by `ALUBypass`. One direction only, producer-first, adjacent, and excluding
`cpop`/`cpopw`. The property that makes a dependent ALU pair free. *Avoid* calling it forwarding
without qualification: ordinary forwarding moves a registered result between stages and is not
order-sensitive, while this serially composes two ALUs inside a cycle and is. *Avoid* calling it
macro-op fusion too — nothing is fused, and the pair still consumes two issue slots, two
scoreboard entries, two writebacks and two commit ports (`docs/microarchitecture.md` §2). It is
fusion-*shaped* only from the compiler's side, which is a claim about modelling and not about the
hardware.

**Pipeline model** — a GCC `.md` file of `define_insn_reservation` and `define_bypass` driving the
DFA scheduler. Here, `openhw-cv64a6s.md`. *Avoid* "machine description" alone, which names the whole of
`riscv.md`.

**`tune_info`** — the `struct riscv_tune_param` instance holding the scalar tuning numbers
(`issue_rate`, latencies, `branch_cost`). Separate from the pipeline model and selected by the
same `RISCV_TUNE` line.

**LMS** — Late Modulo Scheduling: modulo scheduling performed after register allocation. *Avoid*
treating GCC's `-fmodulo-sched` as a configuration of it — that pass is pre-allocation and gated
on `doloop`, so it is a different thing in a different place (`docs/lms.md` §1).

**Superblock** — a single-entry, multiple-exit linear sequence of basic blocks, formed by tail
duplication. The loop body shape LMS accepts. *Avoid* "trace" and "hyperblock": a hyperblock is
the predicated form, which RISC-V cannot build.

**II** — initiation interval: the cycle distance between successive iterations of a pipelined
loop. Bounded below here by the single LSU more often than by the issue width.

**MVE** — modulo variable expansion: unrolling the kernel so a value live longer than II does not
collide with itself. Unavoidable without rotating registers.

**RVFI** — the RISC-V Formal Interface, which CVA6 emits as a commit trace
(`CVA6ConfigRvfiTrace`). With cycle numbers it is the instrument for per-instruction cycle
attribution, and the input to the in-tree Python cycle model.

**Pin** — an external thing named at an explicit commit. Nix pins tools, Bender pins RTL, and a
fork is where someone else's source is modified. *Avoid* "dependency version": a pin is a decision
with a date on it, not a range.

**Gate** — a check that runs in CI on a clean runner with Python and nothing else. *Avoid* calling
a workstation-only check a gate; if it needs a licence or a toolchain it is a procedure.
