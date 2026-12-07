#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Read cycles per operation out of a CVA6 RVFI trace, per function.
#
# The trace carries a cycle stamp per committed instruction, and two instructions sharing a
# stamp were co-issued:
#
#       270 | core   0: 0x0000000000010000 (0x00100413) DASM(00100413)
#       270 | core   0: 0x0000000000010004 (0x01f41413) DASM(01f41413)
#
# So cycles per operation, and the co-issue rate, come straight from it -- at no cost in
# simulated cycles, which matters because this testbench's console blocks and its UART costs
# thousands of cycles per character (see micro/latency.c).
#
# Standard library only.

import argparse
import re
import subprocess
import sys
from collections import defaultdict

# "       270 | core   0: 0x0000000080000008 (0x00004281) DASM(...)"
LINE = re.compile(r"^\s*(\d+)\s*\|\s*core\s+\d+:\s*0x([0-9a-fA-F]+)\s*\(0x([0-9a-fA-F]+)\)")


def symbols(nm, elf):
    """Address-sorted (addr, name) for text symbols, for attributing a PC to a function."""
    out = subprocess.run([nm, "-n", elf], capture_output=True, text=True).stdout
    syms = []
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 3 and parts[1] in "tT":
            syms.append((int(parts[0], 16), parts[2]))
    return syms


def owner(syms, pc):
    lo, hi, best = 0, len(syms) - 1, None
    while lo <= hi:
        mid = (lo + hi) // 2
        if syms[mid][0] <= pc:
            best = syms[mid][1]
            lo = mid + 1
        else:
            hi = mid - 1
    return best


def main():
    ap = argparse.ArgumentParser(description="cycles per operation, per function, from an RVFI trace")
    ap.add_argument("trace")
    ap.add_argument("elf")
    ap.add_argument("--nm", default="riscv-none-elf-nm")
    ap.add_argument("--only", default="", help="comma-separated function prefixes to report")
    args = ap.parse_args()

    syms = symbols(args.nm, args.elf)
    if not syms:
        print(f"no text symbols from {args.nm} {args.elf}", file=sys.stderr)
        return 2
    wanted = [w for w in args.only.split(",") if w]

    # Per function: instruction count, first/last cycle, and how many instructions shared a
    # cycle with another (the co-issue count).
    n = defaultdict(int)
    lo = {}
    hi = {}
    per_cycle = defaultdict(lambda: defaultdict(int))

    with open(args.trace, "r", errors="replace") as fh:
        for line in fh:
            m = LINE.match(line)
            if not m:
                continue
            cyc, pc = int(m.group(1)), int(m.group(2), 16)
            fn = owner(syms, pc)
            if fn is None:
                continue
            if wanted and not any(fn.startswith(w) for w in wanted):
                continue
            n[fn] += 1
            lo[fn] = min(lo.get(fn, cyc), cyc)
            hi[fn] = max(hi.get(fn, cyc), cyc)
            per_cycle[fn][cyc] += 1

    if not n:
        print("no trace lines attributed to any symbol", file=sys.stderr)
        return 1

    print(f"{'function':<18} {'insns':>7} {'cycles':>8} {'cyc/insn':>9} {'IPC':>6} {'co-issued':>10}")
    for fn in sorted(n, key=lambda f: -n[f]):
        span = hi[fn] - lo[fn] + 1
        # Cycles in which this function committed two or more instructions.
        dual = sum(1 for c, k in per_cycle[fn].items() if k > 1)
        occupied = len(per_cycle[fn])
        print(f"{fn:<18} {n[fn]:>7} {span:>8} {span / n[fn]:>9.3f} "
              f"{n[fn] / span:>6.3f} {dual}/{occupied} cyc")
    return 0


if __name__ == "__main__":
    sys.exit(main())
