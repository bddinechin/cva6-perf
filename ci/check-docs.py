#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# Gate: the documents cross-reference each other heavily and cite files by path. This asserts the
# references resolve, so a renamed section or a moved script fails here rather than misleading a
# reader months later.
#
#   - every `docs/x.md` or other repo path named in prose exists
#   - every `§N` reference resolves to a section that exists in the document it points at
#   - every GLOSSARY.md term is actually used somewhere
#
# Standard library only.

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOCS = sorted((ROOT / "docs").glob("*.md"))
failures = []

# A repo-relative path named in backticks: docs/x.md, scripts/x.py, ci/x.py, flake.nix, ...
PATH_RE = re.compile(r"`((?:docs|ci|scripts)/[\w./-]+|flake\.(?:nix|lock)|Bender\.yml|README\.md|GLOSSARY\.md)`")
# "`docs/foo.md` §3" or "§3 of `docs/foo.md`", and bare "§3" meaning this document.
XREF_RE = re.compile(r"`(docs/[\w.-]+\.md)`\s*(?:§|section\s*)(\d+)")
SELF_REF_RE = re.compile(r"(?<!\w)§(\d+)")
SECTION_RE = re.compile(r"^##\s*(\d+)\.", re.M)


def fail(msg):
    failures.append(msg)


def sections_of(path):
    if not path.is_file():
        return None
    return {int(n) for n in SECTION_RE.findall(path.read_text())}


def main():
    if not DOCS:
        print("FAIL  no documents under docs/")
        return 1

    all_text = {}
    for d in DOCS:
        all_text[d.name] = d.read_text()

    sections = {d.name: sections_of(d) for d in DOCS}

    for name, text in all_text.items():
        # Referenced paths must exist.
        for rel in sorted(set(PATH_RE.findall(text))):
            if not (ROOT / rel).exists():
                fail(f"docs/{name} names `{rel}`, which does not exist")

        # Cross-document section references must resolve.
        for rel, num in XREF_RE.findall(text):
            target = Path(rel).name
            if target not in sections:
                continue  # the path check above already reported it
            if sections[target] is None:
                continue
            if int(num) not in sections[target]:
                have = " ".join(str(n) for n in sorted(sections[target]))
                fail(f"docs/{name} cites `{rel}` §{num}, which has no such section (has: {have})")

        # Bare §N refers to this document. Skip the ones already matched as cross-references.
        consumed = {m.group(0) for m in re.finditer(r"`docs/[\w.-]+\.md`\s*§\d+", text)}
        stripped = text
        for c in consumed:
            stripped = stripped.replace(c, "")
        own = sections[name] or set()
        for num in {int(n) for n in SELF_REF_RE.findall(stripped)}:
            if num not in own:
                have = " ".join(str(n) for n in sorted(own))
                fail(f"docs/{name} cites its own §{num}, which does not exist (has: {have})")

    # Every glossary term should earn its place.
    gloss = ROOT / "GLOSSARY.md"
    if gloss.is_file():
        corpus = " ".join(all_text.values()) + (ROOT / "README.md").read_text()
        for term in re.findall(r"^\*\*(.+?)\*\*", gloss.read_text(), re.M):
            # Strip the markup a term may carry: **`tune_info`** is used in prose as
            # `openhw_cv64a6s_tune_info`, so searching for the backticks finds nothing.
            needle = term.replace("`", "").strip()
            if needle.lower() not in corpus.lower():
                fail(f"GLOSSARY.md defines {term!r}, which no document uses")

    for f in failures:
        print(f"FAIL  {f}")
    if failures:
        print(f"\n{len(failures)} unresolved reference(s).")
        return 1
    print(f"OK    {len(DOCS)} documents: paths exist, § references resolve, glossary is used")
    return 0


if __name__ == "__main__":
    sys.exit(main())
