#!/usr/bin/env python3
"""Turn scripts/embench.sh's logs into the break-even table.

Each log line of the form

    OK   <target> <tune> <benchmark> <N> cycles

is one measurement.  This pairs them up by benchmark and reports, for each, the ratio
between the longer-latency and the shorter-latency configuration -- which is the frequency
a configuration must gain for the extra cycle to pay for itself.

Two columns, because they answer different questions and the difference is not small:

  one tune throughout   the same compiler at both latencies.  Isolates the HARDWARE
                        effect, and is the figure to put in front of someone deciding
                        whether to add a register.
  best tune at each     the best of the available tunes at each latency.  Answers what a
                        shipped product would deliver if the compiler were retuned per
                        configuration, and therefore folds a compiler effect into a cache
                        question.  Legitimate, but not a cache number.

Usage:
  scripts/embench-table.py --logs DIR --short <tune>:<logfile> ... --long <tune>:<logfile> ...

  e.g. scripts/embench-table.py --logs /tmp/emb \\
         --short base:emb_b1.log --short base:emb_r1.log \\
         --short lp1:emb_b2.log  --short lp1:emb_r3.log \\
         --long  base:emb_b3.log --long  base:emb_r2.log \\
         --long  lp1:emb_b4.log  --long  lp1:emb_r4.log

Benchmarks missing from any arm are listed and excluded, never silently dropped: a suite
that sheds its awkward members is how a flattering spread happens.
"""

import argparse, math, os, re, sys

OK = re.compile(r"^\s*OK\s+\S+\s+\S+\s+(\S+)\s+(\d+) cycles")
FAILED = re.compile(r"^\s*(?:RUN|BUILD) FAILED:\s*(\S+)")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--logs", required=True, help="directory holding the log files")
    ap.add_argument("--short", action="append", default=[], metavar="TUNE:FILE",
                    help="a log measured at the SHORTER load latency")
    ap.add_argument("--long", action="append", default=[], metavar="TUNE:FILE",
                    help="a log measured at the LONGER load latency")
    a = ap.parse_args()

    data, failed = {}, {}
    for which, specs in (("short", a.short), ("long", a.long)):
        for spec in specs:
            if ":" not in spec:
                sys.exit(f"--{which} wants TUNE:FILE, got {spec!r}")
            tune, fname = spec.split(":", 1)
            path = os.path.join(a.logs, fname)
            if not os.path.exists(path):
                sys.exit(f"no such log: {path}")
            for line in open(path, errors="replace"):
                m = OK.match(line)
                if m:
                    data.setdefault(m.group(1), {})[(tune, which)] = int(m.group(2))
                m = FAILED.match(line)
                if m:
                    failed.setdefault(m.group(1), set()).add(f"{tune}/{which}")

    tunes = sorted({t for v in data.values() for t, _ in v})
    need = {(t, w) for t in tunes for w in ("short", "long")}
    full = sorted(b for b, v in data.items() if need <= set(v))
    partial = sorted(set(data) - set(full))

    if not full:
        sys.exit("no benchmark has every arm; nothing to compare")

    print(f"{len(full)} benchmarks with every arm; tunes: {', '.join(tunes)}\n")
    hdr = "%-16s" % "benchmark"
    for t in tunes:
        hdr += "%11s%11s" % (t + " short", t + " long")
    hdr += "%9s%9s" % ("one-tune", "best")
    print(hdr)

    one, best = [], []
    for b in full:
        v = data[b]
        row = "%-16s" % b
        for t in tunes:
            row += "%11d%11d" % (v[(t, "short")], v[(t, "long")])
        r1 = v[(tunes[0], "long")] / v[(tunes[0], "short")]
        rb = (min(v[(t, "long")] for t in tunes) / min(v[(t, "short")] for t in tunes))
        one.append(r1); best.append(rb)
        print(row + "%8.2f%%%8.2f%%" % ((r1 - 1) * 100, (rb - 1) * 100))

    def gm(v):
        return math.exp(sum(math.log(x) for x in v) / len(v))

    print()
    for name, r in ((f"one tune throughout ({tunes[0]})", one), ("best tune at each", best)):
        s = sorted(r)
        print("%-32s geomean %6.2f%%  median %6.2f%%  range %6.2f%% to %6.2f%%"
              % (name, (gm(r) - 1) * 100, (s[len(s) // 2] - 1) * 100,
                 (s[0] - 1) * 100, (s[-1] - 1) * 100))

    insens = [b for b, r in zip(full, one) if (r - 1) * 100 < 2.0]
    print("\neffectively insensitive (under 2%%): %s" % (", ".join(insens) or "none"))

    if partial:
        print("\nINCOMPLETE, excluded from the table:")
        for b in partial:
            have = sorted(f"{t}/{w}" for t, w in data[b])
            print(f"  {b}: has {', '.join(have)}")
    if failed:
        print("\nFAILED in at least one arm:")
        for b, where in sorted(failed.items()):
            print(f"  {b}: {', '.join(sorted(where))}")


if __name__ == "__main__":
    main()
