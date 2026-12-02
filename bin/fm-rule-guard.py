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
    if not path.exists() and not path.is_symlink():
        return [], 0, 0
    found = []
    checked = invalid = 0
    with path.open(encoding="utf-8") as source:
        for number, line in enumerate(source, 1):
            checked += 1
            try:
                item = json.loads(line)
            except json.JSONDecodeError:
                invalid += 1
                continue
            if not isinstance(item, dict) or any(
                not isinstance(item.get(key), str) or not item[key].strip()
                for key in ("source_id", "quote", "action")
            ):
                invalid += 1
                continue
            found.append(item)
    return found, checked, invalid


def remind(state, verb, now):
    path = state / "corrections.jsonl"
    captured, _, _ = records(path)
    matching = [item for item in captured if record_verb(item["action"]) == verb]
    if not matching:
        return ""
    with (state / ".correction-reminders.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        stats_path = state / ".correction-reminder-stats.json"
        stats = json.loads(stats_path.read_text()) if stats_path.exists() else {}
        if not isinstance(stats, dict):
            raise ValueError("invalid reminder stats")
        journal = state / ".correction-reminders.json"
        last = json.loads(journal.read_text()) if journal.exists() else {}
        if not isinstance(last, dict):
            raise ValueError("invalid reminder journal")
        eligible = [item for item in reversed(matching[-2:])
                    if now - float(last.get(item["source_id"], 0)) >= WINDOW]
        selected = eligible[:2]
        for item in selected:
            last[item["source_id"]] = now
        if selected:
            temporary = journal.with_name(f"{journal.name}.{os.getpid()}.tmp")
            temporary.write_text(json.dumps(last, ensure_ascii=False) + "\n")
            os.replace(temporary, journal)
        stats["matched"] = int(stats.get("matched", 0)) + len(matching)
        stats["shown"] = int(stats.get("shown", 0)) + len(selected)
        temporary = stats_path.with_name(f"{stats_path.name}.{os.getpid()}.tmp")
        temporary.write_text(json.dumps(stats) + "\n")
        os.replace(temporary, stats_path)
    return "\n".join(f"Correction for {verb}: {item['quote']}" for item in selected)


def startup_stats(state, advance):
    _, checked, invalid = records(state / "corrections.jsonl")
    stats_path = state / ".correction-reminder-stats.json"
    if advance:
        with (state / ".correction-reminders.lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            stats = json.loads(stats_path.read_text()) if stats_path.exists() else {}
            if not isinstance(stats, dict):
                raise ValueError("invalid reminder stats")
            matched = int(stats.get("matched", 0))
            shown = int(stats.get("shown", 0))
            previous_matched = int(stats.get("last_start_matched", 0))
            previous_shown = int(stats.get("last_start_shown", 0))
            stats.update(last_start_matched=matched, last_start_shown=shown)
            temporary = stats_path.with_name(f"{stats_path.name}.{os.getpid()}.tmp")
            temporary.write_text(json.dumps(stats) + "\n")
            os.replace(temporary, stats_path)
    else:
        stats = json.loads(stats_path.read_text()) if stats_path.exists() else {}
        if not isinstance(stats, dict):
            raise ValueError("invalid reminder stats")
        matched = int(stats.get("matched", 0))
        shown = int(stats.get("shown", 0))
        previous_matched = int(stats.get("last_start_matched", 0))
        previous_shown = int(stats.get("last_start_shown", 0))
    print(f"correction reminders: checked={checked} invalid={invalid} "
          f"matched={matched - previous_matched} shown={shown - previous_shown} since last start")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--state", required=True, type=Path)
    parser.add_argument("--command", default="")
    parser.add_argument("--tool", default="")
    parser.add_argument("--validate", action="store_true")
    parser.add_argument("--startup-stats", action="store_true")
    parser.add_argument("--advance-start", action="store_true")
    args = parser.parse_args()
    try:
        if args.validate:
            _, checked, invalid = records(args.state / "corrections.jsonl")
            print(f"records={checked - invalid} checked={checked} invalid={invalid}")
            return 2 if invalid else 0
        if args.startup_stats:
            startup_stats(args.state, args.advance_start)
            return 0
        verb = command_verb(args.command, args.tool)
        if verb:
            message = remind(args.state, verb, time.time())
            if message:
                print(message)
    except (OSError, ValueError, TypeError) as exc:
        print(f"correction reminder unavailable: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
