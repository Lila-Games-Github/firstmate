#!/usr/bin/env python3
"""Select captured captain corrections for a command and rate-limit reminders.

The scanner's state/corrections.jsonl is the only input. `--validate` checks its
complete schema without changing reminder state. Normal calls are advisory:
invalid or unavailable capture data produces no reminder and no command veto.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import sys
import time


WINDOW = 30 * 60
VERBS = ("merge", "send", "repeat-failure")


def command_verb(command, tool):
    if tool.endswith(("send_message", "followup_task")):
        return "send"
    try:
        lexer = shlex.shlex(command, posix=True, punctuation_chars=";&|()")
        lexer.whitespace_split = True
        tokens = list(lexer)
    except ValueError:
        return ""
    segment = []
    for token in tokens + [";"]:
        if token and all(char in ";&|()" for char in token):
            words = list(segment)
            segment = []
            while words and (words[0] in ("env", "command", "exec")
                             or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0])):
                words.pop(0)
            if words and words[0] in ("bash", "sh"):
                words.pop(0)
            if not words:
                continue
            executable = Path(words[0]).name
            if executable == "fm-pr-merge.sh" or (executable in ("gh", "gh-axi")
                and words[1:3] == ["pr", "merge"]) or (executable == "glab"
                and words[1:3] == ["mr", "merge"]):
                return "merge"
            if executable in ("fm-send.sh", "fm-lane-send.sh"):
                return "send"
            if executable == "fm-review-lessons.py" and words[1:2] == ["recurrence"]:
                return "repeat-failure"
            if executable == "fm-learning-candidate.sh" and words[1:2] in (
                ["capture"], ["classify"], ["disposition"], ["dedupe"]
            ):
                return "repeat-failure"
        else:
            segment.append(token)
    return ""


def record_verb(action):
    value = action.lower().replace("_", "-")
    if re.search(r"\b(?:merge|merging|pull request|pr merge)\b", value):
        return "merge"
    if re.search(r"\b(?:send|sending|steer|steering|message|delivery)\b", value):
        return "send"
    if re.search(r"\b(?:repeat-failure|repeated failure|lesson|learning candidate|class fix)\b", value):
        return "repeat-failure"
    return ""


def records(path):
    if not path.exists():
        return []
    found = []
    with path.open(encoding="utf-8") as source:
        for number, line in enumerate(source, 1):
            try:
                item = json.loads(line)
            except json.JSONDecodeError as exc:
                raise ValueError(f"line {number}: invalid JSON: {exc.msg}") from exc
            if not isinstance(item, dict) or any(
                not isinstance(item.get(key), str) or not item[key]
                for key in ("source_id", "quote", "action")
            ):
                raise ValueError(f"line {number}: missing or invalid source_id, quote, or action")
            found.append(item)
    return found


def remind(state, verb, now):
    path = state / "corrections.jsonl"
    captured = records(path)
    matching = [item for item in captured if record_verb(item["action"]) == verb]
    if not matching:
        return ""
    with (state / ".correction-reminders.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        journal = state / ".correction-reminders.json"
        last = json.loads(journal.read_text()) if journal.exists() else {}
        if not isinstance(last, dict):
            raise ValueError("invalid reminder journal")
        eligible = [item for item in reversed(matching[-2:])
                    if now - float(last.get(item["source_id"], 0)) >= WINDOW]
        selected = eligible[:2]
        if not selected:
            return ""
        for item in selected:
            last[item["source_id"]] = now
        temporary = journal.with_name(f"{journal.name}.{os.getpid()}.tmp")
        temporary.write_text(json.dumps(last, ensure_ascii=False) + "\n")
        os.replace(temporary, journal)
    return "\n".join(f"Correction for {verb}: {item['quote']}" for item in selected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", required=True, type=Path)
    parser.add_argument("--command", default="")
    parser.add_argument("--tool", default="")
    parser.add_argument("--validate", action="store_true")
    args = parser.parse_args()
    try:
        if args.validate:
            print(f"records={len(records(args.state / 'corrections.jsonl'))}")
            return 0
        verb = command_verb(args.command, args.tool)
        if verb:
            message = remind(args.state, verb, time.time())
            if message:
                print(message)
    except (OSError, ValueError, TypeError) as exc:
        print(f"correction reminder unavailable: {exc}", file=sys.stderr)
        return 2 if args.validate else 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
