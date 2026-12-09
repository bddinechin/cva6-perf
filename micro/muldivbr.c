/* SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
   SPDX-License-Identifier: Apache-2.0

   Measure the three quantities still marked PROVISIONAL in openhw-cv64a6s.md and
   openhw_cv64a6s_tune_info: integer multiply latency, integer divide latency, and the cost of an
   unpredictable branch.  Companion to micro/latency.c, which covers the memory and ALU side; the
   header of that file explains why nothing is printed and why the numbers are read out of the
   RVFI trace by scripts/trace-latency.py.

   WHAT EACH NUMBER IS FOR, because two of the three are not what their names suggest.

   int_mul.  The .md claims latency 2 because core/multiplier.sv has a single register stage and
   mult_ready_o is unconditional -- "just a dumb pipelined multiplier" (core/mult.sv).  If that
   is right, a dependent chain costs 2 cycles per multiply and an independent stream costs 1.
   Both are measured, because "one register stage" and "pipelined" are claims about different
   things and only the throughput test separates them.  mulh is measured separately in case the
   high half takes another path.

   int_div.  The .md claims 34 and marks it PROVISIONAL.  It cannot be one number:
   core/serdiv.sv is iterative, with `cnt_d = (load_en) ? div_shift : cnt_q - 1' (line 165),
   and div_shift derives from the difference in leading zeros between the operands.  The latency
   is therefore DATA DEPENDENT, and the honest result is a range plus the shape of the
   dependence.  Three points: a quotient needing almost no iterations, one needing close to the
   full 64, and the divide-by-zero that serdiv special-cases (op_b_zero at line 103, short
   circuited in the FSM at lines 192 and 198; RISC-V defines the result rather than trapping,
   which is what makes it measurable).  What GCC's single int_div field should then hold is a
   separate argument, and docs/gcc-deliverable.md makes it.

   branch_cost.  NOT the cost of a branch.  riscv.h:987 defines

       BRANCH_COST(speed_p, predictable_p) ((!(speed_p) || (predictable_p)) ? 2 : riscv_branch_cost)

   so the tune's branch_cost is consulted ONLY for an UNPREDICTABLE branch when optimising for
   speed; a predictable one is hardcoded to 2 and is not ours to set.  riscv_rtx_costs and
   riscv_max_noce_ifcvt_seq_cost read it to decide how many instructions GCC will spend to avoid
   a branch.  So the hardware quantity it should reflect is the MISPREDICT PENALTY.  Tests 8 and 9
   are the same instruction sequence over two different arrays -- one constant, one random -- so
   subtracting one from the other leaves the pipeline flush and nothing else.  Test 10 is the
   branchless form of the same computation, which is the other side of the trade branch_cost
   governs.

   THE BRANCH TESTS ARE IN ASM, and deliberately.  Written as C loops at -O3 they would be
   if-converted into exactly the branchless form of test 10 -- measuring nothing.

   EVERY TEST IS noipa, NOT MERELY noinline, and tests 8 and 9 are why.  They are the same
   instruction sequence by construction, so -fipa-icf merged them: a first build of this file
   emitted t_branch_pred.constprop.0 and NO t_branch_rand at all, which would have given two
   identical measurements of one function and looked like a result.  noinline does not prevent
   that; noipa does, and it also stops constant propagation from specialising a test on its
   iteration count.

   The two pattern arrays are 4 KiB each against a 32 KiB 8-way L1 and are warmed first, so the
   loads that feed the comparison are hits in both variants and cancel. */

#include <stdint.h>

#define ITERS    20
#define BR_N     4096          /* one pass, no wraparound; 4 KiB, same working set as latency.c */

static uint8_t pat_const[BR_N]; /* all ones: perfectly predictable */
static uint8_t pat_rand[BR_N];  /* pseudo-random: defeats any history length */

/* ---------------------------------------------------------------------------
   Integer multiply
   --------------------------------------------------------------------------- */

/* 1. Dependent mul chain: each mul needs the previous product, so cycles per mul is the
      latency.  Expect 2 if the .md's single register stage is right. */
__attribute__((noipa)) static uint64_t t_dep_mul(uint64_t x, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t"
        "mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t"
        "mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t"
        "mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t mul %0,%0,%0\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(x), "+r"(n) :: "memory");
    return x;
}

/* 2. Independent muls: multiplier throughput.  One multiplier, so 1.0 if pipelined and 2.0 if
      not.  This is the test that distinguishes the two readings of core/multiplier.sv. */
__attribute__((noipa)) static uint64_t t_indep_mul(uint64_t x, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "mul t0,%0,%0\n\t mul t1,%0,%0\n\t mul t2,%0,%0\n\t mul t3,%0,%0\n\t"
        "mul t4,%0,%0\n\t mul t5,%0,%0\n\t mul t6,%0,%0\n\t mul a5,%0,%0\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(x), "+r"(n)
        :: "t0","t1","t2","t3","t4","t5","t6","a5","memory");
    return x;
}

/* 3. Dependent mulh chain, in case the high half differs.  It settles to zero after the first
      operation, which does not matter: the multiplier is not data dependent. */
__attribute__((noipa)) static uint64_t t_dep_mulh(uint64_t x, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t"
        "mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t"
        "mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t"
        "mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t mulh %0,%0,%0\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(x), "+r"(n) :: "memory");
    return x;
}

/* ---------------------------------------------------------------------------
   Integer divide -- data dependent, so a range rather than a number
   --------------------------------------------------------------------------- */

/* The three divide tests differ ONLY in their operands, so the surrounding instructions cancel
   and the differences are serdiv's iteration count. */
#define DIV_BODY(name, A, B)                                               \
__attribute__((noipa)) static uint64_t name(uint64_t n)                 \
{                                                                          \
    uint64_t a = (A), b = (B), s = 0;                                      \
    __asm__ volatile (                                                     \
        "1:\n\t"                                                           \
        "div t0,%1,%2\n\t add %0,%0,t0\n\t"                                \
        "div t0,%1,%2\n\t add %0,%0,t0\n\t"                                \
        "div t0,%1,%2\n\t add %0,%0,t0\n\t"                                \
        "div t0,%1,%2\n\t add %0,%0,t0\n\t"                                \
        "addi %3,%3,-1\n\t bnez %3,1b\n\t"                                 \
        : "+r"(s), "+r"(a), "+r"(b), "+r"(n)                               \
        :: "t0","memory");                                                 \
    return s;                                                              \
}

/* 4. Few iterations: dividend below divisor, so the quotient is zero and div_shift is minimal.
      The best case the hardware can do. */
DIV_BODY(t_div_fast, 1, 0x4000000000000000ULL)

/* 5. Many iterations: full-width dividend over 1, so div_shift approaches WIDTH.  The worst
      case, and the one a loop-carried division hits. */
DIV_BODY(t_div_slow, 0x7fffffffffffffffULL, 1)

/* 6. Divide by zero, which serdiv short-circuits. */
DIV_BODY(t_div_zero, 0x7fffffffffffffffULL, 0)

/* 6a and 6b.  Two realistic operand pairs, because the two extremes above do not tell us what
   GCC's single int_div field should hold.  serdiv's div_shift is driven by the difference in
   leading zeros between the operands, which means the latency scales with the QUOTIENT's bit
   length rather than the operand width.  Ordinary program divisions have small quotients, so if
   that reading is right these land far below the worst case: 1000/7 has an 8-bit quotient and
   10^9/3 a 29-bit one. */
DIV_BODY(t_div_typ8,  1000, 7)
DIV_BODY(t_div_typ29, 1000000000, 3)

/* 7. Independent divides at worst-case operands: divider throughput.  serdiv is a single serial
      unit, so this should match t_div_slow.  If it is faster, the divider overlaps more than
      core/mult.sv's `div_ready_i = mul_valid ? 0 : 1' suggests. */
__attribute__((noipa)) static uint64_t t_indep_div(uint64_t n)
{
    uint64_t a = 0x7fffffffffffffffULL, b = 1;
    __asm__ volatile (
        "1:\n\t"
        "div t0,%0,%1\n\t div t1,%0,%1\n\t div t2,%0,%1\n\t div t3,%0,%1\n\t"
        "addi %2,%2,-1\n\t bnez %2,1b\n\t"
        : "+r"(a), "+r"(b), "+r"(n)
        :: "t0","t1","t2","t3","memory");
    return a;
}

/* ---------------------------------------------------------------------------
   Branches -- the pair that isolates the mispredict penalty
   --------------------------------------------------------------------------- */

/* Tests 8 and 9 share this body.  It is a macro rather than one function called twice so that
   each gets its own PC range for the trace to attribute, and so that no amount of interprocedural
   optimisation can merge them: they are separate symbols with separate bodies. */
#define BRANCH_BODY(name)                                                  \
__attribute__((noipa)) static uint64_t name(const uint8_t *p, uint64_t n)\
{                                                                          \
    uint64_t s = 0;                                                        \
    __asm__ volatile (                                                     \
        "1:\n\t"                                                           \
        "lbu  t0,0(%1)\n\t"                                                \
        "addi %1,%1,1\n\t"                                                 \
        "beqz t0,2f\n\t"       /* the branch under measurement */          \
        "addi %0,%0,3\n\t"                                                 \
        "j    3f\n\t"                                                      \
        "2:\n\t"                                                           \
        "addi %0,%0,5\n\t"                                                 \
        "3:\n\t"                                                           \
        "addi %2,%2,-1\n\t"                                                \
        "bnez %2,1b\n\t"                                                   \
        : "+r"(s), "+r"(p), "+r"(n)                                        \
        :: "t0","memory");                                                 \
    return s;                                                              \
}

/* 8. The branch is perfectly predictable: every byte is 1, so it is never taken. */
BRANCH_BODY(t_branch_pred)

/* 9. The same sequence over random bytes: about half mispredict whatever the predictor does.
      (cycles_here - cycles_in_8) / mispredicts is the penalty.  The target's predictor is
      PH_BHT with 256 entries and 4 history bits (rtl_cfg_pkg.sv:68-70). */
BRANCH_BODY(t_branch_rand)

/* 10. The branchless form of the same computation, over the random data.  This is what GCC emits
       when branch_cost says the branch is dearer than the arithmetic, so it prices the other
       side of the trade.  No conditional branch but the loop's own. */
__attribute__((noipa)) static uint64_t t_branch_free(const uint8_t *p, uint64_t n)
{
    uint64_t s = 0;
    __asm__ volatile (
        "1:\n\t"
        "lbu  t0,0(%1)\n\t"
        "addi %1,%1,1\n\t"
        "snez t0,t0\n\t"
        "slli t0,t0,1\n\t"
        "li   t1,5\n\t"
        "sub  t1,t1,t0\n\t"    /* 5 when zero, 3 when non-zero: the same two results */
        "add  %0,%0,t1\n\t"
        "addi %2,%2,-1\n\t"
        "bnez %2,1b\n\t"
        : "+r"(s), "+r"(p), "+r"(n)
        :: "t0","t1","memory");
    return s;
}

int main(void)
{
    volatile uint64_t sink = 0;

    /* A xorshift, so the pattern is reproducible and needs no library. */
    uint64_t r = 0x123456789abcdefULL;
    for (int i = 0; i < BR_N; i++) {
        r ^= r << 13; r ^= r >> 7; r ^= r << 17;
        pat_const[i] = 1;
        pat_rand[i] = (uint8_t)(r & 1);
    }

    /* Warm both patterns into L1 so the loads cancel between tests 8, 9 and 10. */
    for (int i = 0; i < BR_N; i++)
        sink += pat_const[i] + pat_rand[i];

    sink += t_dep_mul(3, ITERS);
    sink += t_indep_mul(3, ITERS);
    sink += t_dep_mulh(3, ITERS);

    sink += t_div_fast(ITERS);
    sink += t_div_slow(ITERS);
    sink += t_div_zero(ITERS);
    sink += t_div_typ8(ITERS);
    sink += t_div_typ29(ITERS);
    sink += t_indep_div(ITERS);

    sink += t_branch_pred(pat_const, BR_N);
    sink += t_branch_rand(pat_rand, BR_N);
    sink += t_branch_free(pat_rand, BR_N);

    return (int)(sink & 0);   /* always 0: tohost = 0 is the harness's success marker */
}
