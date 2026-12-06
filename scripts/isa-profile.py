#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Resolve the ISA profile of a CVA6 target from the pinned checkout, and print it in the form
# each consumer needs: -march/-mabi for GCC, a command line for Spike.
#
# This exists so the compiler under test and the ISS are driven from the same file. An ISS run
# with a permissive superset ISA silently accepts a compiler that emits out-of-profile
# instructions, which is the bug class the ISS is there to catch.
#
# Standard library only: ci/ runs --check and nothing licensed or installed runs in CI.

import argparse
import os
import re
import sys
from pathlib import Path

DEFAULT_TARGET = "profile_perf64_axi"

# RTL parameter -> the extension name(s) that must appear in `march` for it to be reachable by
# the compiler. Only parameters whose absence from `march` is meaningful are listed.
RTL_TO_EXT = {
    "RVF": ["f"],
    "RVD": ["d"],
    "RVA": ["a"],
    "RVC": ["c"],
    "RVB": ["zba", "zbb", "zbs"],
    "ZKN": ["zbkb", "zbkc", "zbkx", "zknd", "zkne", "zknh"],
    "RVV": ["v"],
    "RVH": ["h"],
    "RVZiCond": ["zicond"],
    "RVZiCbom": ["zicbom"],
    "RVZicntr": ["zicntr"],
    "RVZihpm": ["zihpm"],
    "RVZifencei": ["zifencei"],
    "RVZCB": ["zcb"],
    "RVZCMP": ["zcmp"],
    "RVZCMT": ["zcmt"],
}


def die(msg):
    print(f"isa-profile: {msg}", file=sys.stderr)
    raise SystemExit(2)


def find_cva6(explicit):
    """Locate the pinned CVA6 checkout."""
    for cand in (explicit, os.environ.get("CVA6_DIR")):
        if cand:
            p = Path(cand).expanduser()
            if (p / "Bender.yml").is_file():
                return p
            die(f"{p} does not look like a CVA6 checkout (no Bender.yml)")
    # Bender materialises dependencies under .bender/git/checkouts/<name>-<hash>.
    here = Path(__file__).resolve().parent.parent
    hits = sorted((here / ".bender" / "git" / "checkouts").glob("cva6-*"))
    if len(hits) == 1:
        return hits[0]
    if hits:
        die(f"several CVA6 checkouts under .bender; pass --cva6: {[str(h) for h in hits]}")
    die("no CVA6 checkout found. Run `bender checkout`, or pass --cva6 / set CVA6_DIR")


def target_dir(cva6, target):
    d = cva6 / "config" / "target" / target
    if not d.is_dir():
        avail = sorted(p.name for p in (cva6 / "config" / "target").iterdir() if p.is_dir())
        die(f"no target {target!r}. Available: {' '.join(avail)}")
    return d


def read_isa_yml(tdir):
    """The authoritative (march, mabi) pair. Upstream reads this same file in
    flows/utils/target_config.py:read_config_or_exit_isa."""
    path = tdir / "isa.yml"
    if not path.is_file():
        die(f"{path} is missing; upstream requires it per target")
    text = path.read_text()
    out = {}
    for key in ("march", "mabi"):
        m = re.search(rf"^{key}\s*:\s*(\S+)\s*$", text, re.M)
        if not m:
            die(f"{path} has no {key}")
        out[key] = m.group(1)
    return out["march"], out["mabi"]


def read_spike_isas(tdir):
    """Every `isa:` in the Spike parameter tree. Parsed by regex rather than with a YAML
    library so this stays standard-library only."""
    path = tdir / "spike.yaml"
    if not path.is_file():
        return None
    body = re.sub(r"#.*", "", path.read_text())
    return re.findall(r"^\s*isa\s*:\s*(\S+)\s*$", body, re.M)


def read_rtl_cfg(tdir):
    """The RTL parameters, from rtl_cfg_pkg.sv. Values are bit'(N) or unsigned'(N)."""
    path = tdir / "rtl_cfg_pkg.sv"
    if not path.is_file():
        die(f"{path} is missing")
    body = re.sub(r"//.*", "", path.read_text())
    out = {}
    for name, val in re.findall(r"(\w+)\s*:\s*(?:bit|unsigned|int)'\(\s*(\d+)\s*\)", body):
        out[name] = int(val)
    return out


def march_extensions(march):
    """Split a march string into the set of extension tokens it enables."""
    m = re.match(r"^rv(32|64)([a-z]*)", march)
    if not m:
        die(f"cannot parse march {march!r}")
    single = set(m.group(2))
    multi = {tok for tok in march.split("_")[1:] if tok}
    return single | multi


def cmd_show(tdir, march, mabi, spike_isas, args):
    print(f"target      {tdir.name}")
    print(f"march       {march}")
    print(f"mabi        {mabi}")
    if spike_isas is None:
        print("spike       no spike.yaml for this target")
    else:
        agree = "agrees with march" if set(spike_isas) == {march} else "DISAGREES with march"
        print(f"spike isa   {' / '.join(sorted(set(spike_isas)))}  ({agree})")
        print()
        print("  # correctness run, ISA constrained to the target's own profile")
        print(f"  ./cook.py sw-compile -t {tdir.name} -c <toolchain> --out <name> <sources>")
        print(f"  ./cook.py spike-run  -t {tdir.name} --testname <name>")
        print()
        print("  # or Spike directly, as flows/recipes/spike_run.py invokes it")
        print("  tools/spike/bin/spike --steps=2000000 --log-commits \\")
        print(f"      --param-file config/target/{tdir.name}/spike.yaml <elf>")
    print()
    print(f"  # GCC under test")
    print(f"  riscv64-none-elf-gcc -march={march} -mabi={mabi} -mtune=openhw-cv64a6s ...")


def cmd_compare(tdir, march, rtl):
    """Report RTL parameters whose extension is not reachable through `march`."""
    have = march_extensions(march)
    rows, missing = [], 0
    for param, exts in sorted(RTL_TO_EXT.items()):
        if rtl.get(param, 0) != 1:
            continue
        absent = [e for e in exts if e not in have]
        if not absent:
            rows.append((param, "yes", ""))
        elif len(absent) == len(exts):
            rows.append((param, "NO", " ".join(absent)))
            missing += 1
        else:
            rows.append((param, "partly", " ".join(absent)))
            missing += 1
    width = max([len("RTL parameter")] + [len(r[0]) for r in rows])
    print(f"{'RTL parameter':<{width}}  in march  absent extensions")
    for param, state, absent in rows:
        print(f"{param:<{width}}  {state:<8}  {absent}")
    print()
    if missing:
        print(f"{missing} RTL parameter(s) enable hardware that `march` does not expose to the")
        print("compiler. Extending march alone will trap under the ISS, whose isa: tracks")
        print("isa.yml -- both strings move together or neither does.")
    else:
        print("every enabled RTL parameter is reachable through march.")
    return 0


def cmd_check(tdir, march, spike_isas):
    """CI gate: upstream states the profile in two files; they must agree."""
    problems = []
    if spike_isas is None:
        problems.append("no spike.yaml: the ISS cannot be constrained to this target's profile")
    else:
        if not spike_isas:
            problems.append("spike.yaml declares no isa:")
        for isa in set(spike_isas):
            if isa != march:
                problems.append(f"spike.yaml isa: {isa!r} != isa.yml march: {march!r}")
    for p in problems:
        print(f"FAIL  {p}")
    if problems:
        return 1
    print(f"OK    {tdir.name}: isa.yml and spike.yaml agree on {march}")
    return 0


def main():
    ap = argparse.ArgumentParser(
        description="Resolve a CVA6 target's ISA profile from the pinned checkout."
    )
    ap.add_argument("--cva6", help="path to the CVA6 checkout (default: $CVA6_DIR, or .bender)")
    ap.add_argument("--target", default=DEFAULT_TARGET, help=f"default: {DEFAULT_TARGET}")
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--march", action="store_true", help="print the march string and exit")
    g.add_argument("--mabi", action="store_true", help="print the mabi string and exit")
    g.add_argument("--compare-rtl", action="store_true",
                   help="report RTL parameters that march does not expose")
    g.add_argument("--check", action="store_true",
                   help="gate: isa.yml and spike.yaml must agree. Exits 1 if not")
    args = ap.parse_args()

    tdir = target_dir(find_cva6(args.cva6), args.target)
    march, mabi = read_isa_yml(tdir)

    if args.march:
        print(march)
        return 0
    if args.mabi:
        print(mabi)
        return 0
    if args.compare_rtl:
        return cmd_compare(tdir, march, read_rtl_cfg(tdir))
    if args.check:
        return cmd_check(tdir, march, read_spike_isas(tdir))
    cmd_show(tdir, march, mabi, read_spike_isas(tdir), args)
    return 0


if __name__ == "__main__":
    sys.exit(main())
