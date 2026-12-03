#!/usr/bin/env python3
"""Split an interpreted owner request into ordinary backlog actions.

Usage:
  fm-request-intake.py add <request.json>
  fm-request-intake.py check
  fm-request-intake.py ready
  fm-request-intake.py block <action-id> --reason <text>
  fm-request-intake.py hold <action-id> --reason <text>

The agent interprets prose; this command never guesses actions or dependencies.
Input is an object with request_id, source, owner_words and actions. Each action
has id, title, repo, words (a verbatim excerpt), start_condition (text), and a
list of dependencies: {id, provenance: stated|assumed, kind:
condition|success|sequence|pr-stack, evidence}. Stated evidence must be a
verbatim excerpt of owner_words. A declared pr-stack uses stated provenance;
sequence uses assumed provenance. Only stated condition/success/pr-stack
entries become blocked-by edges. List actions in order of attempt.

One `Request intake: <JSON>` line in each ordinary task body owns provenance;
there is no second queue. `add` validates all inputs before any writes and can
resume a partial publication by replaying the identical input. Each row is
created with all its real prerequisites already attached, in dependency order.
A retry refuses changed provenance or edges rather than overwriting a task.
On a partial backend failure, already added rows remain and the command fails.

`check` reads this home's ordinary backlog and reports assumed blockers and
missing stated edges; it never changes work or removes real stack edges.
`ready` uses tasks-axi's dispatch verdict and returns intake actions in attempt
order within each request. `block` records an external hold; `hold` delegates a
question to fm-captain-hold.sh. Both name every unaffected sibling from the
same request in their result and the durable hold reason.

FM_HOME and FM_DATA_OVERRIDE retain fm-tasks-axi.sh's home addressing.
FM_REQUEST_BASH optionally selects the shell for the existing shell entrypoints
(default /bin/bash); stock Bash consumers set it to their Bash 3.2 binary.
Commands print JSON, fail nonzero on backend/read/validation errors, and never
change approval, merge, hold-expiry, or completion authority.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys


BIN = Path(__file__).resolve().parent
MARKER = "Request intake: "
SLUG = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*\Z")


class Invalid(Exception):
    pass


def text(value, name):
    if not isinstance(value, str) or not value.strip() or "\x00" in value:
        raise Invalid(f"{name} must be nonempty text")
    return value


def slug(value):
    if not isinstance(value, str) or not SLUG.fullmatch(value):
        raise Invalid(f"invalid id: {value!r}")
    return value


def one_line(value, name):
    text(value, name)
    if "\n" in value or "\r" in value:
        raise Invalid(f"{name} must be one line")
    return value


def run(script, *args):
    result = subprocess.run(
        [os.environ.get("FM_REQUEST_BASH", "/bin/bash"), str(BIN / script), *args],
        text=True, capture_output=True, timeout=30,
    )
    if result.returncode:
        raise Invalid(f"{script} {' '.join(args[:2])} failed: "
                      f"{result.stderr.strip() or result.stdout.strip()}")
    return result.stdout


def tasks(*args):
    return run("fm-tasks-axi.sh", *args)


def table_ids(output, label):
    match = re.search(rf"^{label}\[(\d+)\]\{{id,[^\n]+\}}:\n", output, re.M)
    if not match:
        # Empty lists have a scalar count instead of a table.
        if re.search(rf"^{label}: (?:\[\]|0(?: [^\n]*)?)$", output, re.M):
            return []
        raise Invalid(f"unreadable tasks-axi {label} output")
    rows = []
    for line in output[match.end():].splitlines():
        if not line.startswith("  "):
            break
        rows.append(slug(line.strip().split(",", 1)[0]))
    if len(rows) != int(match[1]) or len(rows) != len(set(rows)):
        raise Invalid(f"incomplete tasks-axi {label} output")
    return rows


def show(identifier):
    output = tasks("show", identifier, "--full")
    fields = {}
    for key, value in re.findall(r"^  ([a-z_]+): (.*)$", output, re.M):
        if key in fields:
            raise Invalid(f"duplicate shown field {identifier}: {key}")
        fields[key] = json.loads(value) if value.startswith('"') else value
    if fields.get("id") != identifier or any(
        key not in fields for key in ("state", "body", "deps", "blocked_by", "held")
    ):
        raise Invalid(f"unreadable task {identifier}")
    return fields


def real_dependencies(record):
    return {dep["id"] for dep in record["dependencies"] if dep["provenance"] == "stated"}


def edges(row):
    # deps retains declared edges even after upstream completion; blocked_by
    # lists only currently blocking upstream work.
    return {part[len("blocked-by:"):] for part in row["deps"].split(",")
            if part.startswith("blocked-by:")}


def validate_dependency(dep, owner_words):
    if not isinstance(dep, dict) or set(dep) != {"id", "provenance", "kind", "evidence"}:
        raise Invalid("dependency requires id, provenance, kind and evidence")
    slug(dep["id"])
    text(dep["evidence"], "dependency evidence")
    if dep["provenance"] not in {"stated", "assumed"}:
        raise Invalid("dependency provenance must be stated or assumed")
    if dep["kind"] not in {"condition", "success", "sequence", "pr-stack"}:
        raise Invalid("unknown dependency kind")
    if dep["kind"] == "sequence" and dep["provenance"] != "assumed":
        raise Invalid("sequence orders attempts; it cannot be a stated success prerequisite")
    if dep["kind"] == "pr-stack" and dep["provenance"] != "stated":
        raise Invalid("a declared PR stack must retain its stated prerequisite")
    if dep["provenance"] == "stated" and dep["evidence"] not in owner_words:
        raise Invalid("stated dependency evidence must quote owner_words verbatim")


def validate_record(record):
    required = {"version", "request_id", "source", "owner_words", "action_ids", "attempt",
                "id", "title", "repo", "words", "start_condition", "dependencies"}
    if not isinstance(record, dict) or set(record) != required or record["version"] != 1:
        raise Invalid("invalid intake provenance record")
    slug(record["request_id"])
    slug(record["id"])
    text(record["source"], "source")
    text(record["owner_words"], "owner_words")
    one_line(record["title"], "title")
    one_line(record["repo"], "repo")
    text(record["words"], "action words")
    text(record["start_condition"], "start_condition")
    ids = record["action_ids"]
    if not isinstance(ids, list) or not ids or len(ids) != len(set(ids)):
        raise Invalid("action_ids must be distinct")
    for identifier in ids:
        slug(identifier)
    index = record["attempt"]
    if type(index) is not int or index < 0 or index >= len(ids) or ids[index] != record["id"]:
        raise Invalid("invalid attempt order")
    if record["words"] not in record["owner_words"]:
        raise Invalid("action words must quote owner_words verbatim")
    deps = record["dependencies"]
    if not isinstance(deps, list):
        raise Invalid("dependencies must be a list")
    for dep in deps:
        validate_dependency(dep, record["owner_words"])
        if dep["id"] == record["id"]:
            raise Invalid("an action cannot depend on itself")
    if len({dep["id"] for dep in deps}) != len(deps):
        raise Invalid("duplicate dependency")
    return record


def record_from(row):
    records = [line[len(MARKER):] for line in row["body"].splitlines() if line.startswith(MARKER)]
    if not records:
        return None
    if len(records) != 1:
        raise Invalid(f"{row['id']}: duplicate intake provenance")
    record = validate_record(json.loads(records[0]))
    if record["id"] != row["id"]:
        raise Invalid(f"{row['id']}: intake identity mismatch")
    return record


def parse_input(payload):
    if not isinstance(payload, dict) or set(payload) != {"request_id", "source", "owner_words", "actions"}:
        raise Invalid("request requires request_id, source, owner_words and actions")
    actions = payload["actions"]
    if not isinstance(actions, list) or not actions or any(not isinstance(a, dict) for a in actions):
        raise Invalid("actions must be a nonempty list")
    ids = [slug(a.get("id")) for a in actions]
    records = []
    for index, action in enumerate(actions):
        if set(action) != {"id", "title", "repo", "words", "start_condition", "dependencies"}:
            raise Invalid("action requires id, title, repo, words, start_condition and dependencies")
        records.append(validate_record({
            **action, "version": 1, "request_id": payload["request_id"], "source": payload["source"],
            "owner_words": payload["owner_words"], "action_ids": ids, "attempt": index,
        }))
    # Topological publication prevents temporarily dispatchable child rows.
    ordered = []
    remaining = list(records)
    while remaining:
        eligible = next((r for r in remaining if not (real_dependencies(r) &
                         {other["id"] for other in remaining})), None)
        if eligible is None:
            raise Invalid("stated prerequisites contain a cycle")
        ordered.append(eligible)
        remaining.remove(eligible)
    return records, ordered


def add(path):
    records, ordered = parse_input(json.loads(Path(path).read_text()))
    existing_ids = set(table_ids(tasks("list"), "tasks"))
    by_id = {r["id"]: r for r in records}
    existing = {}
    for identifier in existing_ids & by_id.keys():
        row = show(identifier)
        if record_from(row) != by_id[identifier] or edges(row) != real_dependencies(by_id[identifier]):
            raise Invalid(f"{identifier}: retry would overwrite different provenance or prerequisites")
        existing[identifier] = row
    for identifier in set().union(*(real_dependencies(r) for r in records)) - by_id.keys():
        show(identifier)  # Refuse absent/unreadable prerequisites before the first write.
    created = []
    for record in ordered:
        if record["id"] in existing:
            continue
        body = MARKER + json.dumps(record, ensure_ascii=False, sort_keys=True)
        args = ["add", record["id"], record["title"], "--repo", record["repo"], "--body", body]
        for identifier in sorted(real_dependencies(record)):
            args.extend(["--blocked-by", identifier])
        tasks(*args)
        created.append(record["id"])
    return {"request_id": records[0]["request_id"], "source_actions": len(records),
            "observed_actions": len([show(r["id"]) for r in records]), "created": created}


def check():
    errors = []
    observed = 0
    for identifier in table_ids(tasks("list"), "tasks"):
        row = show(identifier)
        try:
            record = record_from(row)
            if record is None:
                continue
            observed += 1
            declared = real_dependencies(record)
            assumed = {d["id"] for d in record["dependencies"] if d["provenance"] == "assumed"}
            actual = edges(row)
            if actual & assumed:
                errors.append(f"{identifier}: assumed dependency blocks: {','.join(sorted(actual & assumed))}")
            if declared - actual:
                errors.append(f"{identifier}: missing stated prerequisite: {','.join(sorted(declared - actual))}")
        except (Invalid, ValueError) as exc:
            errors.append(f"{identifier}: {exc}")
    return {"observed_actions": observed, "errors": errors}


def ready():
    records = []
    for identifier in table_ids(tasks("ready"), "ready"):
        record = record_from(show(identifier))
        if record is not None:
            records.append(record)
    groups = list(dict.fromkeys(r["request_id"] for r in records))
    records.sort(key=lambda r: (groups.index(r["request_id"]), r["attempt"]))
    return {"ready": [r["id"] for r in records]}


def scoped_hold(identifier, reason, captain):
    record = record_from(show(identifier))
    if record is None:
        raise Invalid(f"{identifier}: no request intake provenance")
    one_line(reason, "reason")
    siblings = {}
    for key in record["action_ids"]:
        sibling = record_from(show(key))
        if sibling is None or sibling["request_id"] != record["request_id"]:
            raise Invalid(f"{key}: sibling provenance is missing or changed")
        siblings[key] = sibling
    affected = {identifier}
    while True:
        extended = affected | {key for key, sibling in siblings.items()
                               if real_dependencies(sibling) & affected}
        if extended == affected:
            break
        affected = extended
    unaffected = [key for key in record["action_ids"] if key not in affected]
    waiting = [key for key in record["action_ids"] if key in affected and key != identifier]
    scoped_reason = reason + "; unaffected request items: " + (", ".join(unaffected) or "none")
    if waiting:
        scoped_reason += "; stated prerequisites also gate: " + ", ".join(waiting)
    if captain:
        run("fm-captain-hold.sh", "hold", identifier, "--owner", "owner", "--reason", scoped_reason)
    else:
        tasks("hold", identifier, "--reason", scoped_reason, "--kind", "external")
    return {"affected": identifier, "unaffected": unaffected, "waiting": waiting, "reason": reason}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("add").add_argument("request")
    commands.add_parser("check")
    commands.add_parser("ready")
    for command in ("block", "hold"):
        cmd = commands.add_parser(command)
        cmd.add_argument("id", type=slug)
        cmd.add_argument("--reason", required=True)
    args = parser.parse_args()
    if args.command == "add":
        result = add(args.request)
    elif args.command == "check":
        result = check()
    elif args.command == "ready":
        result = ready()
    else:
        result = scoped_hold(args.id, args.reason, args.command == "hold")
    print(json.dumps(result, ensure_ascii=False, sort_keys=True))
    return 1 if result.get("errors") else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (Invalid, OSError, ValueError, TypeError, subprocess.TimeoutExpired) as exc:
        print(f"fm-request-intake: {exc}", file=sys.stderr)
        sys.exit(2)
