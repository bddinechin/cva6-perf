#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Gate: every pin is written in more than one place, because more than one tool reads it. This
# asserts the copies are equal.
#
#   Bender.yml       the CVA6 commit, read by bender
#   flake.nix        the nixpkgs and Verilator inputs, read by nix
#   flake.lock       what nix actually resolved them to
#   docs/pins.md     the same commits in prose, which is what a person reads
#
# A pin that drifts between these is how a measurement stops meaning what its caption says.
# Standard library only, so .#gates stays Python and nothing else.

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SHA = re.compile(r"\b([0-9a-f]{40})\b")
failures = []


def fail(msg):
    failures.append(msg)


def read(rel):
    p = ROOT / rel
    if not p.is_file():
        fail(f"{rel} is missing")
        return None
    return p.read_text()


def check_cva6_pin(bender, pins):
    """Bender.yml's cva6 rev must be the one docs/pins.md names."""
    m = re.search(r"cva6:\s*\n\s*git:[^\n]*\n\s*rev:\s*\"([0-9a-f]{40})\"", bender)
    if not m:
        fail("Bender.yml: no cva6 dependency with an explicit 40-character rev. "
             "docs/pins.md forbids a branch name here")
        return
    rev = m.group(1)
    if rev not in pins:
        fail(f"Bender.yml pins cva6 at {rev[:12]}, which docs/pins.md does not mention")


def check_flake_inputs(flake, lock, pins):
    """Every flake input must be pinned to something docs/pins.md names, and flake.lock must
    agree with flake.nix rather than having drifted."""
    try:
        nodes = json.loads(lock)["nodes"]
    except (ValueError, KeyError) as e:
        fail(f"flake.lock is not readable: {e}")
        return

    for name, node in nodes.items():
        if name == "root":
            continue
        locked = node.get("locked", {})
        # The channel or rev the input was *written* as lives in `original.ref`; `locked.ref`
        # is null for a github input, so reading it instead silently checks nothing.
        rev, ref = locked.get("rev"), node.get("original", {}).get("ref")
        if not rev:
            fail(f"flake.lock: input {name!r} has no rev")
            continue
        # flake.lock must not be stale relative to flake.nix: compare the ref each input is
        # *written* as against the ref it was *locked* from. Editing flake.nix without
        # re-locking is the common way a pin silently stops being the pin.
        written = re.search(rf"{re.escape(name)}\.url\s*=\s*\"github:[^/\"]+/[^/\"]+/([^\"]+)\"",
                            flake)
        if written and ref and written.group(1) != ref:
            fail(f"flake.nix writes {name} as {written.group(1)!r} but flake.lock was locked "
                 f"from {ref!r}: run `nix flake lock`")

        # An input pinned in flake.nix by commit must be locked to that commit.
        declared = re.search(rf"{re.escape(name)}\.url\s*=\s*\"[^\"]*/([0-9a-f]{{40}}|[0-9a-f]{{12}})\"",
                             flake)
        if declared:
            want = declared.group(1)
            if not rev.startswith(want):
                fail(f"flake.lock has {name} at {rev[:12]} but flake.nix declares {want}")
            if rev not in pins and rev[:12] not in pins:
                fail(f"{name} is pinned at {rev[:12]}, which docs/pins.md does not mention")
        elif ref:
            # A channel input: a moving target on purpose. docs/pins.md must say which channel.
            if ref not in pins:
                fail(f"flake.nix tracks channel {ref!r} for {name}, "
                     f"which docs/pins.md does not mention")


def check_gcc_submodule(pins):
    """The GCC pin is a git object now, not a line of prose: the `gcc/' submodule records an
    exact commit. Assert the document names the same one, so the two cannot drift -- which is
    the thing the prose-only version could not do."""
    gm = ROOT / ".gitmodules"
    if not gm.is_file():
        fail(".gitmodules is missing; the gcc submodule is how the GCC pin is recorded")
        return
    text = gm.read_text()
    if "path = gcc" not in text:
        fail(".gitmodules declares no `gcc' submodule")
    if "branch = cva6-gcc" not in text:
        fail(".gitmodules does not set the gcc submodule's branch to cva6-gcc")

    # `git ls-tree` gives the commit the superproject records, without needing the submodule
    # checked out -- so this gate still works on a clone that skipped it.
    import subprocess
    out = subprocess.run(["git", "ls-tree", "HEAD", "gcc"], cwd=ROOT,
                         capture_output=True, text=True).stdout.split()
    if len(out) < 3 or out[1] != "commit":
        fail("git ls-tree does not show `gcc' as a recorded submodule commit")
        return
    rev = out[2]
    if rev not in pins and rev[:12] not in pins:
        fail(f"the gcc submodule records {rev[:12]}, which docs/pins.md does not mention")


def check_gcc_base(pins):
    """The fork's upstream base has to be a commit, not 'trunk'."""
    section = re.search(r"GCC upstream base[^\n]*", pins)
    if not section:
        fail("docs/pins.md has no 'GCC upstream base' row")
        return
    if not SHA.search(section.group(0)):
        fail("docs/pins.md: the GCC upstream base row names no 40-character commit. "
             "A fork without a recorded base cannot answer what it changed")


def check_target_agreement(pins):
    """The RTL target is named in Bender.yml's comment, docs/pins.md and the scripts. One name."""
    target = "profile_perf64_axi"
    if target not in pins:
        fail(f"docs/pins.md does not name the RTL target {target!r}")
    script = read("scripts/isa-profile.py")
    if script and f'DEFAULT_TARGET = "{target}"' not in script:
        fail(f"scripts/isa-profile.py's DEFAULT_TARGET is not {target!r}")


def main():
    bender, flake, lock, pins = (read("Bender.yml"), read("flake.nix"),
                                 read("flake.lock"), read("docs/pins.md"))
    if pins is None:
        print("FAIL  docs/pins.md is missing; it is the record the other files are checked against")
        return 1
    if bender:
        check_cva6_pin(bender, pins)
    if flake and lock:
        check_flake_inputs(flake, lock, pins)
    check_gcc_submodule(pins)
    check_gcc_base(pins)
    check_target_agreement(pins)

    for f in failures:
        print(f"FAIL  {f}")
    if failures:
        print(f"\n{len(failures)} pin inconsistency/ies.")
        return 1
    print("OK    pins agree across Bender.yml, flake.nix, flake.lock and docs/pins.md")
    return 0


if __name__ == "__main__":
    sys.exit(main())
