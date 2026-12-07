/* SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
   SPDX-License-Identifier: Apache-2.0

   Measure CVA6S's load-to-use latency, LSU throughput and ALU co-issue on the RTL, to replace
   openhw-cv64a6s.md's PROVISIONAL numbers with measurements.

   This program prints NOTHING, deliberately. Output in this testbench is unaffordable and
   unreliable:

     - The HTIF console blocks. This program's first printf spun forever at putchar's
       `ld a2,0(t1); beqz a2` handshake -- a write to tohost waiting on a fromhost reply --
       until the harness's 2,000,000-cycle +time_out (rvfi_tracer.sv:54) killed the run.
       Separately, verif/tests/custom/hello_world's printf produces NO output in the harness
       log while still reporting SUCCESS, and its trace shows 448 instructions committed inside
       putchar, so the call really ran. Why one blocks and the other does not is unresolved;
       what is established is that the console cannot be relied on here, and that a test which
       prints nothing can still pass.
     - The UART is real (uart_bus at 115200 in ariane_testharness.sv:624) but costs on the order
       of 4000 cycles per character at this clock, so a few result lines would dominate what is
       being measured.

   Instead each measurement lives in its own noinline function, and the numbers are read out of
   the RVFI trace, which carries a cycle stamp per committed instruction and costs nothing:

       270 | core 0: 0x...10000 (0x00100413)
       270 | core 0: 0x...10004 (0x01f41413)      <- same cycle: co-issued

   scripts/trace-latency.py attributes trace lines to these functions by PC and reports cycles
   per operation.

   The working set is 4 KiB against a 32 KiB 8-way L1 and is warmed first, so loads measured
   here are HITS. */

#include <stdint.h>

#define UNROLL   16
#define ITERS    20            /* small: the trace is the output, and it grows per instruction */
#define CHAIN    64
#define STRIDE   8             /* 64-bit words: 64 bytes, one cache line apart */

static uint64_t buf[CHAIN * STRIDE];

/* 1. Dependent loads: each ld needs the previous ld's result, so cycles per ld is the
      load-to-use latency through an address operand. */
__attribute__((noinline)) static uint64_t t_dep_load(uint64_t p, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t"
        "ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t"
        "ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t"
        "ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t ld %0,0(%0)\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(p), "+r"(n) :: "memory");
    return p;
}

/* 2. Independent loads: LSU throughput. One LSU should hold this at one per cycle. */
__attribute__((noinline)) static uint64_t t_indep_load(uint64_t b, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "ld t0,0(%0)\n\t ld t1,64(%0)\n\t ld t2,128(%0)\n\t ld t3,192(%0)\n\t"
        "ld t4,256(%0)\n\t ld t5,320(%0)\n\t ld t6,384(%0)\n\t ld a5,448(%0)\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(b), "+r"(n)
        :: "t0","t1","t2","t3","t4","t5","t6","a5","memory");
    return b;
}

/* 3. Dependent ALU chain. This is the ALU0->ALU1 bypass test: the bypass lets a dependent ALU
      pair issue together, so 0.5 cyc/op means it fires and 1.0 means it does not. */
__attribute__((noinline)) static uint64_t t_dep_alu(uint64_t x, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t"
        "addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t"
        "addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t"
        "addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t addi %0,%0,1\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(x), "+r"(n) :: );
    return x;
}

/* 4. Two independent ALU chains: the issue width itself. Two slots means 0.5 cyc/op. */
__attribute__((noinline)) static uint64_t t_indep_alu(uint64_t x, uint64_t y, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "addi %0,%0,1\n\t addi %2,%2,1\n\t addi %0,%0,1\n\t addi %2,%2,1\n\t"
        "addi %0,%0,1\n\t addi %2,%2,1\n\t addi %0,%0,1\n\t addi %2,%2,1\n\t"
        "addi %0,%0,1\n\t addi %2,%2,1\n\t addi %0,%0,1\n\t addi %2,%2,1\n\t"
        "addi %0,%0,1\n\t addi %2,%2,1\n\t addi %0,%0,1\n\t addi %2,%2,1\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(x), "+r"(n), "+r"(y) :: );
    return x + y;
}

/* 5. Load then immediately consume it in an ALU op: load-to-use through a data operand rather
      than through the next load's address. */
__attribute__((noinline)) static uint64_t t_load_use(uint64_t b, uint64_t n)
{
    uint64_t s = 0;
    __asm__ volatile (
        "1:\n\t"
        "ld t0,0(%0)\n\t   add %2,%2,t0\n\t"
        "ld t1,64(%0)\n\t  add %2,%2,t1\n\t"
        "ld t2,128(%0)\n\t add %2,%2,t2\n\t"
        "ld t3,192(%0)\n\t add %2,%2,t3\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(b), "+r"(n), "+r"(s)
        :: "t0","t1","t2","t3","memory");
    return s;
}

/* 6. A store stream, for the single-LSU claim from the other side. */
__attribute__((noinline)) static uint64_t t_store(uint64_t b, uint64_t n)
{
    __asm__ volatile (
        "1:\n\t"
        "sd %1,0(%0)\n\t sd %1,64(%0)\n\t sd %1,128(%0)\n\t sd %1,192(%0)\n\t"
        "sd %1,256(%0)\n\t sd %1,320(%0)\n\t sd %1,384(%0)\n\t sd %1,448(%0)\n\t"
        "addi %1,%1,-1\n\t bnez %1,1b\n\t"
        : "+r"(b), "+r"(n) :: "memory");
    return b;
}

int main(void)
{
    volatile uint64_t sink = 0;

    for (int i = 0; i < CHAIN; i++)
        buf[i * STRIDE] = (uint64_t)(uintptr_t)&buf[((i + 1) % CHAIN) * STRIDE];

    /* Warm L1 so the loads below are hits, not misses. */
    {
        volatile uint64_t *p = &buf[0];
        for (int i = 0; i < CHAIN * 4; i++)
            p = (volatile uint64_t *)(uintptr_t)*p;
        sink += (uint64_t)(uintptr_t)p;
    }

    sink += t_dep_load((uint64_t)(uintptr_t)&buf[0], ITERS);
    sink += t_indep_load((uint64_t)(uintptr_t)&buf[0], ITERS);
    sink += t_dep_alu(1, ITERS);
    sink += t_indep_alu(1, 2, ITERS);
    sink += t_load_use((uint64_t)(uintptr_t)&buf[0], ITERS);
    sink += t_store((uint64_t)(uintptr_t)&buf[0], ITERS);

    return (int)(sink & 0);   /* always 0: tohost = 0 is the harness's success marker */
}
