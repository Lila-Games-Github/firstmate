#!/usr/bin/env python3
"""Internal codec for fm-captain-hold.sh; the backlog body is the only hold store.

Reads a decoded task body on stdin. Commands: create, field NAME, review,
question, project FILE ID, remove FILE ID, pending BACKLOG. See
fm-captain-hold.sh --help for the public interface. Question blocks are
projections, never authority.

`pending BACKLOG` instead reads `<id>\t<state>\t<held>` open-row lines on stdin
(tasks-axi's own list, in list order) and counts live holds from ONE read of
the markdown backlog file, so a large backlog costs one parse rather than one
row read per open item. It prints the count and exits 0; exits 4 printing the
first open id whose policy is invalid; and exits 3 when the file's rows do not
match the list one-for-one, so the caller falls back to per-row reads.
"""
import argparse
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import re
import sys
import tempfile


PREFIX = "Hold policy: "


def require(ok, message):
    if not ok:
        raise ValueError(message)


def epoch(value):
    if re.fullmatch(r"[0-9]+", value):
        return int(value)
    return int(dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp())


def stamp(value):
    return dt.datetime.fromtimestamp(value, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def policy(body):
    rows = [line[len(PREFIX):] for line in body.splitlines() if line.startswith(PREFIX)]
    if not rows:
        return None
    require(len(rows) == 1, "duplicate hold policy")
    record = json.loads(rows[0])
    require(isinstance(record, dict), "hold policy must be an object")
    require(record.get("version") == 1 and record.get("owner") in ("self", "owner"), "invalid hold owner")
    require(type(record.get("next_check")) is int and record["next_check"] > 0, "invalid next-check")
    require(type(record.get("quiet_until")) is int and record["quiet_until"] >= 0, "invalid quiet window")
    require(record.get("status") in ("active", "lapsing", "lapsed"), "invalid hold status")
    require(record["owner"] != "owner" or record["status"] == "active", "owner holds cannot auto-clear")
    for field in ("scope", "question", "cost_per_hour", "gate", "gate_evidence", "origin"):
        require(isinstance(record.get(field), str), f"invalid {field}")
    require(record["scope"] and record["question"] and record["cost_per_hour"], "incomplete hold policy")
    require(record["owner"] != "self" or (record["gate"] and record["gate_evidence"]), "self hold needs gate evidence")
    return record


def write_body(body, record):
    lines = [line for line in body.splitlines() if not line.startswith(PREFIX)]
    # Keep the existing leading age stamp intact.
    offset = 1 if lines and lines[0].startswith("Captain hold set: ") else 0
    lines.insert(offset, PREFIX + json.dumps(record, sort_keys=True, separators=(",", ":")))
    print("\n".join(lines))


def question(record, identifier):
    return (f"### Decision: {identifier}\n\n{record['question']}\n\n"
            f"Waiting: {record['scope']}. Cost per hour: {record['cost_per_hour']}.\n"
            f"Next ask: {stamp(max(record['next_check'], record['quiet_until']))}."
            + (f" Source worker: {record['origin']}." if record['origin'] else ""))


def project(path, identifier, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    # Serialize projections from separate task locks without creating a second
    # hold store. Retain manual questions byte-for-byte outside managed blocks.
    require(not path.is_symlink(), "question projection must not be a symlink")
    lock = path.with_name(".captain-questions.lock")
    require(not lock.is_symlink(), "question projection lock must not be a symlink")
    with lock.open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        previous = path.read_text() if path.exists() else "# Questions\n"
        start, end = f"<!-- hold:{identifier} -->", f"<!-- /hold:{identifier} -->"
        pattern = re.compile(r"\n\n" + re.escape(start) + r"\n.*?" + re.escape(end) + r"\n?", re.S)
        previous = pattern.sub("", previous)
        if content:
            previous += f"\n\n{start}\n{content}\n{end}\n"
        fd, name = tempfile.mkstemp(prefix=".captain-questions.", dir=path.parent)
        try:
            with os.fdopen(fd, "w") as stream:
                stream.write(previous)
            os.replace(name, path)
        finally:
            if os.path.exists(name):
                os.unlink(name)


ROW = re.compile(r"- \[[ xX]\] ([A-Za-z0-9._-]+) - ")


def pending(backlog, rows):
    """Count live holds as the per-row loop in fm-captain-hold.sh does."""
    seen, bodies, current = {}, {}, None
    for line in Path(backlog).read_text().splitlines():
        match = ROW.match(line)
        if match:
            current = match.group(1)
            seen[current] = seen.get(current, 0) + 1
            bodies.setdefault(current, [])
        elif line.startswith("#"):
            current = None
        elif current is not None and line.startswith("  " + PREFIX):
            bodies[current].append(line[2:])
    count = 0
    for row in rows:
        identifier, _state, held = row.split("\t")
        if seen.get(identifier) != 1:
            return 3, ""
        try:
            record = policy("\n".join(bodies[identifier]))
        except Exception:  # Any refusal is the per-row loop's invalid policy.
            return 4, identifier
        status = record["status"] if record else ""
        if status == "lapsing" or (status == "active" and held == "yes"):
            count += 1
    return 0, str(count)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["create", "field", "review", "finish-lapse", "remind", "question", "project", "remove", "pending"])
    parser.add_argument("extra", nargs="*")
    for name in ("owner", "scope", "gate", "gate-evidence", "next-check", "quiet-until", "question",
                 "cost-per-hour", "origin", "now", "gate-state", "evidence", "authority-ref"):
        parser.add_argument("--" + name, default="")
    args = parser.parse_args()
    if args.command == "pending":
        require(len(args.extra) == 1, "pending needs the backlog file")
        status, out = pending(args.extra[0], [r for r in sys.stdin.read().splitlines() if r])
        print(out)
        sys.exit(status)
    body = sys.stdin.read()
    record = policy(body)
    if args.command == "create":
        require(args.owner in ("self", "owner"), "--owner self|owner is required")
        now = epoch(args.now)
        deadline = epoch(args.next_check) if args.next_check else now + 3600
        if args.owner == "self":
            require(args.gate.strip() and args.gate_evidence.strip(), "self hold requires --gate and --gate-evidence")
            require(args.next_check and deadline > now, "self hold requires a future --next-check")
            require(not args.quiet_until, "self gates cannot defer their next-check through a quiet window")
        new = dict(version=1, owner=args.owner, scope=args.scope, gate=args.gate,
                   gate_evidence=args.gate_evidence, next_check=deadline, quiet_until=epoch(args.quiet_until) if args.quiet_until else 0,
                   question=args.question, cost_per_hour=args.cost_per_hour or "not estimated",
                   origin=args.origin, status="active")
        new["authority_ref"] = args.authority_ref
        if record and record["status"] == "active":
            require(record["owner"] == args.owner, "an active hold cannot change owner kind")
            # Retrying creation must not postpone an unresolved question.
            new["next_check"] = record["next_check"]
            for name in ("cost_per_hour", "origin", "gate", "gate_evidence", "quiet_until"):
                if not getattr(args, name):
                    new[name] = record[name]
            if not args.authority_ref:
                new["authority_ref"] = record.get("authority_ref", "")
        write_body(body, new)
    elif args.command == "field":
        require(len(args.extra) == 1, "field needs a name")
        if record:
            print(record[args.extra[0]])
    elif args.command == "review":
        require(record and record["owner"] == "self" and record["status"] == "active",
                "only active self holds may lapse or renew through gate review")
        require(args.evidence.strip(), "gate review requires evidence")
        now = epoch(args.now)
        require(args.gate_state in ("failing", "cleared", "unknown"), "invalid gate state")
        if args.gate_state == "failing":
            require(args.next_check and epoch(args.next_check) > now, "failing gate needs future --next-check")
            record["next_check"] = epoch(args.next_check)
        else:
            record["status"] = "lapsing"
        record["gate_evidence"] = args.evidence
        write_body(body, record)
    elif args.command == "finish-lapse":
        require(record and record["owner"] == "self" and record["status"] == "lapsing", "no pending self lapse")
        record["status"] = "lapsed"
        write_body(body, record)
    elif args.command == "remind":
        require(record and record["owner"] == "owner", "only owner holds have a re-ask clock")
        record["next_check"] = epoch(args.now) + 3600
        write_body(body, record)
    elif args.command in ("question", "project"):
        require(record and record["owner"] == "owner", "question requires an owner hold")
        if args.command == "question":
            print(question(record, args.extra[0]))
        else:
            project(Path(args.extra[0]), args.extra[1], question(record, args.extra[1]))
    elif args.command == "remove":
        project(Path(args.extra[0]), args.extra[1], "")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError) as exc:
        print(f"hold policy: {exc}", file=sys.stderr)
        sys.exit(2)
