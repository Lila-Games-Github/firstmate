#!/usr/bin/env python3
"""Validate quoted owner instructions and render their source-derived index.

Usage: fm-memory-rule.py check FILE [FILE ...]
       fm-memory-rule.py index FILE [FILE ...]
       fm-memory-rule.py sheet FILE

An owner instruction is a Markdown block beginning `## Owner instruction: ID`.
Its three required lines are `Original words (DATE; transcript REF): "..."`,
`Session interpretation: ...`, and `Application: ...`, in that order.
DATE is YYYY-MM-DD and REF is a nonempty transcript locator. A quoted span
must contain source words, not merely quotation marks. Interpretation never
contributes to the index. `## Memory note: ID` blocks are never indexed.
Legacy prose outside these headings is preserved but is not a checked rule.
The sheet command requires every nonblank line after its approved revision
marker to belong to a valid owner instruction; it refuses notes and prose.
All commands are read-only. A malformed claimed instruction fails closed.
Diagnostics identify the physical source line for malformed rule content.
"""

import argparse
from datetime import date
from pathlib import Path
import re
import sys

HEADING = re.compile(r"^## (Owner instruction|Memory note): ([A-Za-z0-9._-]+)$")
ORIGINAL = re.compile(r'^Original words \(([0-9]{4}-[0-9]{2}-[0-9]{2}); transcript ([^)]+)\): (["“])(.+)(["”])$')
MARKER = re.compile(r"^<!-- fm-working-rules revision=[A-Za-z0-9._-]{1,80} approved=[0-9]{4}-[0-9]{2}-[0-9]{2} -->$")


class Invalid(ValueError):
    pass


def entries(path, sheet=False):
    lines = Path(path).read_text(encoding="utf-8").splitlines()
    if sheet:
        markers = [i for i, line in enumerate(lines) if MARKER.fullmatch(line)]
        if len(markers) != 1:
            raise Invalid(f"{path}: sheet needs one approved revision marker")
        header = lines[: markers[0]]
        allowed = (
            "# Shared captain preferences",
            "# Shared working rules",
            "This file is main-authoritative",
            "In secondmate homes it is read-only",
            "Route new captain-preference discoveries to the main firstmate",
            "Changes go to main firstmate",
        )
        if any(line.strip() and not line.startswith(allowed) for line in header):
            raise Invalid(f"{path}: unquoted content before sheet marker")
        first_line = markers[0] + 2
        lines = lines[markers[0] + 1 :]
    else:
        first_line = 1
    parsed = []
    current = None
    seen = set()
    for number, line in enumerate(lines, first_line):
        match = HEADING.fullmatch(line)
        if match:
            if current:
                parsed.append(current)
            kind, key = match.groups()
            if key in seen:
                raise Invalid(f"{path}:{number}: duplicate memory id {key}")
            seen.add(key)
            current = [kind, key, [], number]
            if sheet and kind != "Owner instruction":
                raise Invalid(f"{path}:{number}: notes cannot enter the sheet")
        elif line.startswith("## Owner instruction:") or line.startswith("## Memory note:"):
            raise Invalid(f"{path}:{number}: malformed memory heading")
        elif current:
            if line.startswith("## "):
                parsed.append(current)
                current = None
                if sheet:
                    raise Invalid(f"{path}:{number}: unquoted sheet content")
            elif line.strip():
                current[2].append((line, number))
        elif sheet and line.strip():
            raise Invalid(f"{path}:{number}: unquoted sheet content")
    if current:
        parsed.append(current)
    rules = []
    for kind, key, body, number in parsed:
        if kind == "Memory note":
            continue
        if len(body) != 3:
            failing_line = body[3][1] if len(body) > 3 else number
            raise Invalid(f"{path}:{failing_line}: owner instruction needs three labelled parts")
        original = ORIGINAL.fullmatch(body[0][0])
        if not original or (original.group(3), original.group(5)) not in (("\"", "\""), ("“", "”")):
            raise Invalid(f"{path}:{body[0][1]}: original words need a dated quote and transcript reference")
        try:
            date.fromisoformat(original.group(1))
        except ValueError as exc:
            raise Invalid(f"{path}:{body[0][1]}: invalid source date") from exc
        words = original.group(4).strip()
        if not words:
            raise Invalid(f"{path}:{body[0][1]}: empty source quote")
        if not body[1][0].startswith("Session interpretation: ") or not body[1][0][24:].strip():
            raise Invalid(f"{path}:{body[1][1]}: session interpretation required")
        if not body[2][0].startswith("Application: ") or not body[2][0][13:].strip():
            raise Invalid(f"{path}:{body[2][1]}: application required")
        rules.append((key, words, original.group(1), original.group(2)))
    return rules


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("check", "index", "sheet"))
    parser.add_argument("files", nargs="+")
    args = parser.parse_args()
    if args.command == "sheet" and len(args.files) != 1:
        parser.error("sheet requires exactly one file")
    try:
        all_rules = [entries(path, args.command == "sheet") for path in args.files]
    except (Invalid, OSError, UnicodeError) as exc:
        sys.exit(f"memory-rule: {exc}")
    if args.command == "index":
        for path, rules in zip(args.files, all_rules):
            for key, words, source_date, reference in rules:
                print(f"{key}: {words} ({source_date}; transcript {reference}; data/{Path(path).name})")
    else:
        print(f"checked_files={len(args.files)} observed_rules={sum(map(len, all_rules))}")


if __name__ == "__main__":
    main()
