/* SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
   SPDX-License-Identifier: Apache-2.0

   Separate HPDcache's two victim-selection policies, HPDCACHE_VICTIM_RANDOM and
   HPDCACHE_VICTIM_PLRU, which `docs/microarchitecture.md' section 5a records as hardcoded to
   RANDOM at cva6_hpdcache_subsystem.sv:185 and :329 and reachable from no target parameter.

   WHY THIS FILE EXISTS RATHER THAN A BENCHMARK.  CoreMark cannot answer the question.  Its data
   is TOTAL_DATA_SIZE = 2000 bytes against a 32 KiB 8-way L1D, which is 6% of the capacity, so
   there are almost no conflict misses for a replacement policy to decide differently.  Any
   difference it showed would be code-layout noise.  To see the policy at all the working set has
   to be made to collide, deliberately and by construction.

   THE GEOMETRY, from the pinned configuration (rtl_cfg_pkg.sv:113-115):

       DcacheByteSize   32768
       DcacheSetAssoc   8
       DcacheLineWidth  128 bits = 16 bytes
       => sets = 32768 / (8 * 16) = 256
       => two addresses map to the same set when they differ by 256 * 16 = 4096 bytes

   So WAY_STRIDE below is 4096, and N addresses WAY_STRIDE apart contend for one set's 8 ways.

   THE THREE CASES, and they do not all favour the same policy.

   1. EXACTLY associativity (8 lines per set), cycled.  Expected to favour PLRU; it does not, and
      the reasoning that said it would was wrong.  When the working set exactly fits there are no
      evictions after the first pass, so no policy can distinguish itself and both are at 100%.
      Kept because that is worth knowing, and because case 4 is what it should have been.

   2. ONE MORE than associativity (9 lines per set), cycled.  This is LRU's worst case and the
      textbook one: by the time a line comes round again it is the least recently used, so LRU
      and PLRU miss on EVERY access.  RANDOM, evicting blindly, keeps some useful lines by
      accident and should do better.  If PLRU does not lose here, the policy is not behaving like
      an LRU approximation and the measurement needs re-reading.

   3. WELL OVER capacity (64 lines per set), cycled.  Neither policy can help; both should miss
      almost always.  This is the control: if the two configurations differ HERE, something other
      than the replacement policy changed between the two RTL builds and cases 1 and 2 cannot be
      trusted either.

   4. HOT SET PLUS A STREAM: WAYS - 1 reused lines and one never-reused line, so something must be
      evicted on every pass and one choice is right.  This is where an LRU approximation should
      win, and the case that case 1 was meant to be.

   Case 3 is the reason this file is worth more than the others alone.  A measurement that only
   showed a difference where one was expected would not distinguish "the policy changed" from
   "the build changed".

   Printing nothing, and read from the RVFI trace, for the reasons in micro/latency.c's header.
   Every test is noipa: the three cases differ only in a bound, and -fipa-icf merged two such
   functions in micro/muldivbr.c, emitting one symbol where two were expected. */

#include <stdint.h>

#define WAY_STRIDE  4096          /* sets * line = 256 * 16: same-set address stride */
#define WAYS        8             /* DcacheSetAssoc */
#define OVER        64            /* case 3: far beyond any policy's reach */
#define PASSES      200           /* cycles over the working set; the trace is the output */

/* The largest case needs OVER lines WAY_STRIDE apart, so 64 * 4096 = 256 KiB.  Aligned to the
   stride so that element i of the walk lands in set 0 for every i. */
static uint64_t pool[OVER * WAY_STRIDE / sizeof (uint64_t)]
    __attribute__ ((aligned (WAY_STRIDE)));

/* Walk `lines' addresses that all map to the same set, `passes' times, following a dependent
   chain so each load waits for the previous one.  A dependent chain rather than independent
   loads because what is being measured is miss latency, not throughput: with independent loads
   the MSHRs would overlap the misses and hide exactly the effect under test. */
#define WALK(name, lines)                                                    \
__attribute__ ((noipa)) static uint64_t name (uint64_t passes)                \
{                                                                            \
    uint64_t acc = 0;                                                        \
    for (uint64_t p = 0; p < passes; p++)                                    \
        for (unsigned i = 0; i < (lines); i++)                               \
            acc += pool[i * (WAY_STRIDE / sizeof (uint64_t)) + (acc & 1)];   \
    return acc;                                                              \
}

/* 1. Fits exactly: PLRU should hit nearly always, RANDOM should not. */
WALK (t_set_fit,   WAYS)

/* 2. One over: LRU's worst case, so PLRU should miss always and RANDOM should beat it. */
WALK (t_set_over1, WAYS + 1)

/* 3. Far over: the control.  Both policies should be equally helpless, so the two RTL builds must
      agree here or cases 1 and 2 mean nothing. */
WALK (t_set_far,   OVER)

/* 4. The case that is actually FAVOURABLE to PLRU, added after cases 1 to 3 were run because
      case 1 turned out to prove nothing: when the working set exactly fits the associativity
      there are no evictions at all, so no policy can distinguish itself.  An LRU approximation
      earns its keep only when something must be evicted and one choice is better than another.

      So: WAYS - 1 hot lines cycled, plus one line from a long streaming walk that is touched
      once and never reused.  There are WAYS + 1 candidates for WAYS slots, so an eviction happens
      on every pass.  LRU evicts the streaming line, which is the right answer and keeps all the
      hot lines resident.  RANDOM evicts a hot line with probability (WAYS-1)/WAYS and pays for it
      on the next pass.  If PLRU does not win here it is not approximating LRU usefully at all. */
__attribute__ ((noipa)) static uint64_t t_set_hot_stream (uint64_t passes)
{
    uint64_t acc = 0;
    for (uint64_t p = 0; p < passes; p++)
      {
        for (unsigned i = 0; i < WAYS - 1; i++)         /* the hot set, reused every pass */
            acc += pool[i * (WAY_STRIDE / sizeof (uint64_t)) + (acc & 1)];
        /* one never-reused line from the same set, sweeping the rest of the pool */
        unsigned st = (unsigned) (WAYS - 1 + (p % (OVER - WAYS + 1)));
        acc += pool[st * (WAY_STRIDE / sizeof (uint64_t))];
      }
    return acc;
}

int main (void)
{
    volatile uint64_t sink = 0;

    /* Touch everything once so the pool is resident in L2/memory and the TLB is warm; the point
       of the measurement is L1D replacement, not page walks. */
    for (unsigned i = 0; i < OVER; i++)
        pool[i * (WAY_STRIDE / sizeof (uint64_t))] = i + 1;
    for (unsigned i = 0; i < OVER; i++)
        sink += pool[i * (WAY_STRIDE / sizeof (uint64_t))];

    sink += t_set_fit (PASSES);
    sink += t_set_over1 (PASSES);
    sink += t_set_far (PASSES);
    sink += t_set_hot_stream (PASSES);

    return (int) (sink & 0);   /* always 0: tohost = 0 is the harness's success marker */
}
