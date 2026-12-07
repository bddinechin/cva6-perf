#!/usr/bin/env python3
"""Read CoreMark's region of interest out of a CVA6 RVFI trace.

The numbers in docs/methodology.md section 3a come from here.  CoreMark brackets its
timed region with two mcycle reads (core_portme.c start_time/stop_time), and the
disassembled trace carries a cycle stamp on every commit, so the ROI is the span
between the first two "csrrs ... mcycle" lines and nothing else has to be trusted.

Two commits sharing a cycle stamp were co-issued -- that is the only way to see
dual issue from outside the core, and it is why this reads the trace rather than
the hardware performance counters.

  scripts/roi-profile.py <build>/simulation/sim_rtl_verilator_testharness/<name>/spike_dasm.log \
      --elf <build>/compile/<name>/<name>.elf --nm <prefix>/bin/riscv-none-elf-nm

Without --elf it reports only the totals; with it, stalls and occupancy are
attributed per symbol.  A stall gap is charged to the symbol of the commit that
ends it, which is where the scheduler would have to put the missing work.
"""

import argparse, bisect, collections, re, subprocess, sys

COMMIT = re.compile(r"^\s*(\d+) \| core\s+\d+: 0x0*([0-9a-f]+) ")
MCYCLE = re.compile(r"csrrs?\s+\w+,\s*mcycle")


def symbols(elf, nm):
    out = subprocess.run([nm, "-n", "--defined-only", elf],
                         capture_output=True, text=True, check=True).stdout
    addrs, names = [], []
    for line in out.splitlines():
        f = line.split()
        if len(f) == 3 and f[1] in "tT":
            addrs.append(int(f[0], 16))
            names.append(f[2])
    return addrs, names


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("trace")
    ap.add_argument("--elf")
    ap.add_argument("--nm", default="riscv-none-elf-nm")
    ap.add_argument("--iterations", type=int, default=1,
                    help="value of -DITERATIONS the binary was built with")
    ap.add_argument("--top", type=int, default=12)
    a = ap.parse_args()

    addrs = names = None
    if a.elf:
        addrs, names = symbols(a.elf, a.nm)

    # Collect commits, then cut the ROI at the first two mcycle reads.
    commits, marks = [], []
    with open(a.trace, errors="replace") as fh:
        for line in fh:
            m = COMMIT.match(line)
            if not m:
                continue
            commits.append((int(m.group(1)), int(m.group(2), 16)))
            if MCYCLE.search(line) and len(marks) < 2:
                marks.append(len(commits) - 1)
    if len(marks) < 2:
        sys.exit(f"{a.trace}: found {len(marks)} mcycle reads, need 2 "
                 "(was the binary built with PERFORMANCE_RUN?)")

    roi = commits[marks[0]:marks[1] + 1]
    cycles = roi[-1][0] - roi[0][0]

    stall = collections.Counter()
    busy = collections.Counter()
    percycle = collections.Counter()
    prev = None
    for stamp, pc in roi:
        percycle[stamp] += 1
        sym = None
        if addrs:
            i = bisect.bisect_right(addrs, pc) - 1
            sym = names[i] if i >= 0 else "?"
            if prev is not None and stamp > prev + 1:
                stall[sym] += stamp - prev - 1
            if prev is None or stamp != prev:
                busy[sym] += 1
        prev = stamp

    hist = collections.Counter(percycle.values())
    occupied = len(percycle)
    dual = hist.get(2, 0)
    print(f"ROI cycles      {cycles}")
    print(f"CoreMark/MHz    {a.iterations * 1e6 / cycles:.4f}")
    print(f"instructions    {len(roi)}")
    print(f"IPC             {len(roi) / cycles:.4f}")
    print(f"occupied cycles {occupied}")
    print(f"idle cycles     {cycles - occupied}")
    print(f"dual-issue      {dual} ({dual / occupied * 100:.1f}% of occupied)")
    if hist.keys() - {1, 2}:
        print(f"!! more than two commits in a cycle: {dict(hist)}")

    if addrs:
        print(f"\n{'symbol':32s} {'stalls':>8s} {'occupied':>9s} {'share':>7s}")
        for sym, n in stall.most_common(a.top):
            print(f"{sym:32s} {n:8d} {busy[sym]:9d} "
                  f"{busy[sym] / occupied * 100:6.1f}%")


if __name__ == "__main__":
    main()
