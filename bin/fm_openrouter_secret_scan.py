#!/usr/bin/env python3
"""Refuse credential-like text before it is sent to OpenRouter.

Usage: fm_openrouter_secret_scan.py FILE [FILE ...]
Prints only the source location and finding class, never the matched value.
"""

import re
import sys
from pathlib import Path


PATTERNS = (
    ("private key block", re.compile(r"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY(?: BLOCK)?-----", re.I)),
    ("bearer credential", re.compile(r"\bBearer\s+[A-Za-z0-9._~+/-]{8,}(?:=+)?\b", re.I)),
    ("GitHub token", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{8,}\b")),
    ("API token", re.compile(r"\bsk-[A-Za-z0-9_-]{8,}\b")),
    ("Slack token", re.compile(r"\bxox[baprs]-[A-Za-z0-9-]{8,}\b")),
    ("AWS access key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("credential assignment", re.compile(
        r"\b[A-Za-z_][A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|API_KEY|DSN)[A-Za-z0-9_]*\s*[:=]\s*['\"]?\S+",
        re.I,
    )),
)
DOTENV_ASSIGNMENT = re.compile(r"^\s*(?:export\s+)?[A-Za-z_][A-Za-z0-9_]*\s*=\s*\S+")
DOTENV_MARKER = re.compile(r"(?:^|[/\\\s`])\.env(?:\.[A-Za-z0-9_-]+)?(?:$|\s|[`:'\"])")


def first_finding(text, dotenv_file=False):
    """Return (one-based line, class) for the first credential-like line."""
    dotenv_block = False
    dotenv_section = False
    for number, line in enumerate(text.splitlines(), 1):
        stripped = line.strip()
        if stripped.startswith("```"):
            if dotenv_block:
                dotenv_block = False
            else:
                dotenv_block = stripped[3:].strip().lower() in ("dotenv", ".env", "env")
            continue
        if not stripped:
            dotenv_section = False
        elif DOTENV_MARKER.search(stripped) and not DOTENV_ASSIGNMENT.search(stripped):
            dotenv_section = True
        for label, pattern in PATTERNS:
            if pattern.search(line):
                return number, label
        if (dotenv_block or dotenv_section or dotenv_file) and DOTENV_ASSIGNMENT.search(line):
            return number, ".env content"
        if DOTENV_MARKER.search(stripped) and DOTENV_ASSIGNMENT.search(stripped):
            return number, ".env content"
    return None


def main(paths):
    if not paths:
        print("usage: fm_openrouter_secret_scan.py FILE [FILE ...]", file=sys.stderr)
        return 2
    for name in paths:
        try:
            text = Path(name).read_text(encoding="utf-8")
        except (OSError, UnicodeError) as exc:
            print(f"OpenRouter scan cannot read {name}: {exc.__class__.__name__}", file=sys.stderr)
            return 2
        finding = first_finding(text, Path(name).name.startswith(".env"))
        if finding:
            number, label = finding
            print(f"OpenRouter credential scan refused {name}:{number}: {label}", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
