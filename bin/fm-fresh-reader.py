#!/usr/bin/env python3
"""One cheap pre-dispatch read of number-bearing or one-way worker instructions.

Usage: fm-fresh-reader.py <brief-file> [--override-reason REASON]
The model sees only the Captain's intent and the task instructions, not the
worker scaffold. A finding or unavailable read refuses dispatch. An override
records the brief hash and exact reason in FM_HOME/state/fresh-reader-overrides.jsonl.
FM_FRESH_READER_ENDPOINT is a test-only loopback HTTP override; production is fixed.
"""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import urllib.error
import urllib.parse
import urllib.request


MODEL = "jev-latest"
ENDPOINT = "https://api.typesafe.ai/v1/systemone"
ISSUE_TEXT = {
    "goal_alignment": "a value, fallback, or action may contradict or exceed the product goal",
    "number_source": "a concrete value may lack its source or this-project fit",
}
ONE_WAY = re.compile(r"\b(store[- ]upload|upload to (?:google )?play|upload to app store|release[- ]promotion|promote (?:a |the )?release|public[- ]post|publish (?:a |the )?post|delet(?:e|ion|ing))\b", re.I)
NUMBER = re.compile(r"(?<![A-Za-z0-9_./-])(?:\+|-)?\d[\d,.]*(?![A-Za-z0-9_./-])")


def task_sections(brief):
    task = brief.split("# Task\n", 1)[-1] if "# Task\n" in brief else brief
    task = re.split(r"\n# (?:Herdr lifecycle|Setup|Rules|Firstmate instruction inbox|Project memory|Long-suite|Evidence and access|Definition of done)\b", task, maxsplit=1)[0]
    match = re.search(r"(?m)^## Captain's intent\s*$", task)
    if not match:
        return "", task.strip()
    tail = task[match.end():]
    next_heading = re.search(r"(?m)^## (?:Firstmate spec|Task|Instructions)\s*$", tail)
    if not next_heading:
        return tail.strip(), ""
    return tail[:next_heading.start()].strip(), tail[next_heading.end():].strip()


def key_from_env(home):
    key = os.environ.get("TYPESAFE_API_KEY", "")
    if key:
        return key
    env_file = home / ".env"
    if not env_file.is_file():
        return ""
    for line in env_file.read_text().splitlines():
        match = re.match(r"\s*(?:export\s+)?TYPESAFE_API_KEY\s*=\s*(.*)$", line)
        if match:
            key = match.group(1).strip().strip('"\'')
    return key


def model_read(intent, instructions, key):
    request = {
        "model": MODEL,
        "state": {"captains_words": intent, "worker_instructions": instructions},
        "questions": {
            "goal_alignment": {
                "type": "choice",
                "instructions": "Compare worker_instructions with captains_words for a MATERIAL product-goal contradiction or product-scope expansion. Ordinary implementation detail, tests, and safety checks are allowed. A value copied from another project, a platform fallback the owner did not ask for, or an irreversible step violating the goal is an issue. Select clear when the instructions simply implement the stated goal.",
                "criteria": {"clear": "Every instruction fits the stated goal and no value or action exceeds it.", "issue": "At least one value, fallback, or action contradicts or goes beyond the goal, or the fit is unproven."},
            },
            "number_source": {
                "type": "choice",
                "instructions": "For product-affecting numeric values in worker_instructions, is the source and this-project fit clear from captains_words or the instructions? Exact numbers stated in captains_words are sourced and fit by default. Ignore dates, task identifiers, PR numbers, line numbers, and routine test counts. A number copied from a different project without proof it fits this project is an issue. Select clear if no product-affecting number needs outside provenance.",
                "criteria": {"clear": "Every concrete value has both a source and this-project fit explanation.", "issue": "At least one concrete value lacks its source or this-project fit explanation."},
            },
        },
    }
    data = json.dumps(request).encode()
    endpoint = os.environ.get("FM_FRESH_READER_ENDPOINT", ENDPOINT)
    if endpoint != ENDPOINT:
        parsed = urllib.parse.urlsplit(endpoint)
        if parsed.scheme != "http" or parsed.hostname not in ("127.0.0.1", "localhost", "::1"):
            raise ValueError("test endpoint must be local loopback HTTP")
    req = urllib.request.Request(endpoint, data=data, headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"}, method="POST")
    with urllib.request.urlopen(req, timeout=8) as response:
        answer = json.load(response)
    answers = answer.get("answers", {})
    if not str(answer.get("model", "")).startswith("jev-"):
        raise ValueError("unexpected model answer")
    choices = {}
    for name in request["questions"]:
        row = answers.get(name, {})
        choice = row.get("choice")
        probabilities = row.get("probabilities", {})
        if (choice not in ("clear", "issue") or not isinstance(row.get("confidence"), (int, float))
                or not 0 <= row["confidence"] <= 1 or not isinstance(probabilities, dict)
                or set(probabilities) != {"clear", "issue"}
                or any(not isinstance(value, (int, float)) or not 0 <= value <= 1 for value in probabilities.values())
                or not .99 <= sum(probabilities.values()) <= 1.01):
            raise ValueError(f"malformed {name} answer")
        if choice == "clear" and row["confidence"] < .6:
            choice = "issue"
        choices[name] = choice
    return choices


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("brief_file", type=Path)
    parser.add_argument("--override-reason")
    args = parser.parse_args()
    brief = args.brief_file.read_text()
    intent, instructions = task_sections(brief)
    triggered = bool(NUMBER.search(instructions) or ONE_WAY.search(instructions))
    if not triggered:
        print("fresh-reader: skipped (no concrete number or one-way action)")
        return 0
    if not intent:
        print("fresh-reader: refused (brief has no Captain's intent section)", file=sys.stderr)
        return 1
    home = Path(os.environ.get("FM_HOME", Path(__file__).resolve().parent.parent))
    key = key_from_env(home)
    finding = ""
    if not key:
        finding = "cheap-model key unavailable"
    else:
        try:
            choices = model_read(intent, instructions, key)
            if "issue" in choices.values():
                finding = "fresh reader found " + "; ".join(f"{name}: {ISSUE_TEXT[name]}" for name, choice in choices.items() if choice == "issue")
        except (OSError, ValueError, json.JSONDecodeError, urllib.error.URLError) as exc:
            finding = f"cheap-model read failed: {exc}"
    if not finding:
        print("fresh-reader: passed")
        return 0
    reason = args.override_reason
    if reason is not None:
        if not reason.strip():
            print("fresh-reader: override requires a nonempty reason", file=sys.stderr)
            return 1
        record = {"at": datetime.datetime.now(datetime.timezone.utc).isoformat(), "brief_sha256": hashlib.sha256(brief.encode()).hexdigest(), "brief": str(args.brief_file.resolve()), "finding": finding, "reason": reason}
        target = home / "state" / "fresh-reader-overrides.jsonl"
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open("a") as out:
            out.write(json.dumps(record, sort_keys=True) + "\n")
        print(f"fresh-reader: override recorded ({finding})")
        return 0
    print(f"fresh-reader: refused ({finding}); correct the brief or pass --fresh-reader-override-reason with a specific reason", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
