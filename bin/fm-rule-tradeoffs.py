#!/usr/bin/env python3
"""Register rules, hold shared-limit conflicts, and attribute returning signals.

Usage: fm-rule-tradeoffs.py --home DIR propose --input RULE.json
       fm-rule-tradeoffs.py --home DIR decide --id ID --choice approve|reject --source TEXT
       fm-rule-tradeoffs.py --home DIR check --observations EVENTS.jsonl
       fm-rule-tradeoffs.py --home DIR observe --id ID --signal KEY --source TEXT
       fm-rule-tradeoffs.py --home DIR list

RULE.json requires id, verb, instruction, prevents, signal, spends, protects.
The four permitted limits are workstation_load, farm_queue, landing_time, and
product_owner_attention. Signal is a stable event key, not a prose pattern.
An id is immutable; replacing a rule requires a new id and supersedes array.
The central registry in data/rules/registry.json makes cross-verb comparison
possible. Conflicts stay pending until a product-owner decision is recorded.
The caller must supply the exact product-owner answer source; this tool cannot
authenticate that source. An accepted decision is single-use and immutable.
Observations are JSONL objects with id, signal, at (UTC ISO-8601), and source.
Each event can emit one attribution per watched older rule during seven days.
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

LIMITS = {"workstation_load", "farm_queue", "landing_time", "product_owner_attention"}
IDENT = re.compile(r"^[a-z0-9][a-z0-9._-]{0,79}$")
FIELDS = {"id", "verb", "instruction", "prevents", "signal", "spends", "protects", "supersedes"}


def utc(value):
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            raise ValueError("timezone required")
        return parsed.astimezone(dt.timezone.utc)
    except (AttributeError, ValueError) as exc:
        raise ValueError(f"invalid UTC timestamp: {value}") from exc


def now():
    return dt.datetime.now(dt.timezone.utc).isoformat()


def rule(value):
    if not isinstance(value, dict) or set(value) - FIELDS:
        raise ValueError("rule has unknown fields or is not an object")
    for field in ("id", "verb", "instruction", "prevents", "signal"):
        if not isinstance(value.get(field), str) or not value[field].strip():
            raise ValueError(f"rule requires nonempty {field}")
    if not IDENT.fullmatch(value["id"]) or not IDENT.fullmatch(value["verb"]) or not IDENT.fullmatch(value["signal"]):
        raise ValueError("id, verb, and signal must be stable lowercase keys")
    for field in ("spends", "protects"):
        items = value.get(field)
        if not isinstance(items, list) or len(items) != len(set(map(str, items))) or any(x not in LIMITS for x in items):
            raise ValueError(f"{field} must be a unique list of fixed shared limits")
    old = value.get("supersedes", [])
    if not isinstance(old, list) or any(not isinstance(x, str) or not IDENT.fullmatch(x) for x in old) or len(old) != len(set(old)):
        raise ValueError("supersedes must contain unique rule ids")
    return {**value, "supersedes": old}


def read_registry(path):
    if not path.exists():
        return {"rules": {}, "proposals": {}, "decisions": [], "watches": [], "reported": [], "reports": []}
    data = json.loads(path.read_text())
    if not isinstance(data, dict) or set(data) != {"rules", "proposals", "decisions", "watches", "reported", "reports"}:
        raise ValueError("invalid registry shape")
    if not all(isinstance(data[key], kind) for key, kind in (("rules", dict), ("proposals", dict), ("decisions", list), ("watches", list), ("reported", list), ("reports", list))):
        raise ValueError("invalid registry collection")
    for item in list(data["rules"].values()) + list(data["proposals"].values()):
        rule(item["rule"])
    return data


def save(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".registry-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as output:
            json.dump(data, output, ensure_ascii=False, sort_keys=True, indent=2)
            output.write("\n")
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def activate(data, candidate, stamp):
    new = candidate["rule"]
    changed = set(candidate["conflicts"]) | set(new["supersedes"])
    for old_id in sorted(changed):
        old = data["rules"][old_id]
        data["watches"].append({"rule": old_id, "signal": old["rule"]["signal"],
                                "change": new["id"], "start": stamp,
                                "until": (utc(stamp) + dt.timedelta(days=7)).isoformat()})
    for old_id in new["supersedes"]:
        data["rules"][old_id]["active"] = False
    data["rules"][new["id"]] = {"rule": new, "active": True, "since": stamp}


def propose(data, args):
    proposed = rule(json.loads(Path(args.input).read_text()))
    ident = proposed["id"]
    if ident in data["rules"] or ident in data["proposals"] or any(x["id"] == ident for x in data["decisions"]):
        raise ValueError(f"rule id already used: {ident}")
    for old_id in proposed["supersedes"]:
        if old_id not in data["rules"] or not data["rules"][old_id]["active"]:
            raise ValueError(f"superseded rule is not active: {old_id}")
    conflicts = []
    for old_id, item in data["rules"].items():
        if item["active"] and set(proposed["spends"]) & set(item["rule"]["protects"]):
            conflicts.append(old_id)
    candidate = {"rule": proposed, "conflicts": sorted(conflicts), "proposed_at": now()}
    if conflicts:
        data["proposals"][ident] = candidate
        return {"status": "held", "rule": proposed, "older_rules": [data["rules"][i]["rule"] for i in sorted(conflicts)]}
    activate(data, candidate, now())
    return {"status": "active", "id": ident, "watched": len(proposed["supersedes"])}


def decide(data, args):
    candidate = data["proposals"].get(args.id)
    if candidate is None:
        raise ValueError("no pending proposal for id")
    if not args.source.strip():
        raise ValueError("exact product-owner answer source required")
    current_conflicts = sorted(old_id for old_id, item in data["rules"].items()
                               if item["active"] and set(candidate["rule"]["spends"]) & set(item["rule"]["protects"]))
    if current_conflicts != candidate["conflicts"]:
        raise ValueError("active conflict set changed; product-owner answer does not cover current rules")
    if any(old_id not in data["rules"] or not data["rules"][old_id]["active"]
           for old_id in candidate["rule"]["supersedes"]):
        raise ValueError("superseded rule changed before decision")
    stamp = now()
    data["decisions"].append({"id": args.id, "choice": args.choice, "source": args.source,
                              "at": stamp, "older_rules": candidate["conflicts"]})
    if args.choice == "approve":
        activate(data, candidate, stamp)
    del data["proposals"][args.id]
    return {"status": "active" if args.choice == "approve" else "rejected", "id": args.id}


def reports_for(data, events):
    reports = []
    reported = set(data["reported"])
    for event in events:
        event_at = utc(event["at"])
        for watch in data["watches"]:
            key = f'{watch["change"]}:{watch["rule"]}:{event["id"]}'
            if (event["signal"] == watch["signal"] and utc(watch["start"]) <= event_at < utc(watch["until"])
                    and key not in reported):
                report = {"change": watch["change"], "older_rule": watch["rule"],
                          "signal": event["signal"], "observation": event}
                reports.append(report)
                data["reports"].append(report)
                reported.add(key)
                data["reported"].append(key)
    return {"observations": len(events), "watches": len(data["watches"]), "reports": reports}


def check(data, args):
    events = []
    seen = set()
    for number, line in enumerate(Path(args.observations).read_text().splitlines(), 1):
        try:
            event = json.loads(line)
            if not isinstance(event, dict) or set(event) != {"id", "signal", "at", "source"}:
                raise ValueError("expected id, signal, at, source")
            for field in ("id", "signal", "source"):
                if not isinstance(event[field], str) or not event[field]:
                    raise ValueError(f"invalid {field}")
            utc(event["at"])
            if event["id"] in seen:
                raise ValueError("duplicate observation id")
            seen.add(event["id"])
            events.append(event)
        except (ValueError, TypeError) as exc:
            raise ValueError(f"invalid observation line {number}: {exc}") from exc
    return reports_for(data, events)


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path, required=True)
    commands = parser.add_subparsers(dest="command", required=True)
    p = commands.add_parser("propose")
    p.add_argument("--input", required=True)
    d = commands.add_parser("decide")
    d.add_argument("--id", required=True)
    d.add_argument("--choice", choices=("approve", "reject"), required=True)
    d.add_argument("--source", required=True)
    c = commands.add_parser("check")
    c.add_argument("--observations", required=True)
    o = commands.add_parser("observe")
    o.add_argument("--id", required=True)
    o.add_argument("--signal", required=True)
    o.add_argument("--source", required=True)
    commands.add_parser("list")
    args = parser.parse_args()
    registry = args.home / "data/rules/registry.json"
    registry.parent.mkdir(parents=True, exist_ok=True)
    with (registry.parent / ".registry.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            data = read_registry(registry)
            if args.command == "propose":
                result = propose(data, args)
            elif args.command == "decide":
                result = decide(data, args)
            elif args.command == "check":
                result = check(data, args)
            elif args.command == "observe":
                if not IDENT.fullmatch(args.id) or not IDENT.fullmatch(args.signal) or not args.source.strip():
                    raise ValueError("observation requires stable id, signal, and source")
                result = reports_for(data, [{"id": args.id, "signal": args.signal, "source": args.source, "at": now()}])
            else:
                result = data
            if args.command != "list":
                save(registry, data)
            print(json.dumps(result, ensure_ascii=False, sort_keys=True))
        except (OSError, ValueError, KeyError, TypeError) as exc:
            print(f"error: rule tradeoffs: {exc}", file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
