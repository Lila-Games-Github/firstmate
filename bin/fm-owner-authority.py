#!/usr/bin/env python3
"""Store explicit owner authority with original-message provenance.

Usage: fm-owner-authority.py [--data DIR] record --input proposal.json
       fm-owner-authority.py [--data DIR] lookup --query query.json [--at TIME]
       fm-owner-authority.py [--data DIR] hold-evidence --query query.json --id ID [--at TIME]
       fm-owner-authority.py [--data DIR] end-exception --id ID --at TIME --evidence REF
       fm-owner-authority.py [--data DIR] validate
       fm-owner-authority.py [--data DIR] render [--at TIME]

The sole authority store is data/owner-authority.json (indented JSON, mode 0600).
--data defaults to FM_DATA_OVERRIDE, then FM_HOME/data, then this checkout/data.
An adjacent .lock file serializes writers; atomic replacement publishes the store.
Readers never create files. Corrupt or unverifiable stores fail closed.

A proposal requires id, quote, source, scope, action, owner, effect, condition,
and end, with optional starts_at. source has transcript (absolute JSONL path),
line (1-based), kind=chat.
The referenced row must be an original human user message, or a type=attachment
row with attachment.type=queued_command, attachment.origin.kind=human,
attachment.humanTurn=true, and attachment.commandMode=prompt.
Neither may be a summary or meta message. User content or attachment.prompt
must equal quote exactly. The row's timestamp supplies message_time; the
persisted source also binds the raw row's SHA256. No memory, summary,
classifier result, worker report, or agent-written time grants authority.

scope has project, people, prs, branches, each a nonempty list of literal IDs or
["*"]. action is one literal action (fix-branch and merge-pr are distinct).
owner names the accountable person/agent. effect is allow, withhold, or require;
condition is the stated gate or empty. These are the session's explicit semantic
reading of quote, not independent owner words: compare them to the source when
recording. Conditions are evidence descriptions, never executable gate checks.
end is {"kind":"standing"}, {"kind":"time","at":ISO8601}, or
{"kind":"event","event":literal-event-ID}. Finite exceptions need a declared
end; optional starts_at narrows applicability to a future time without changing
the original message_time used for recency. It defaults to message_time.
Exceptions do not destroy standing records. end-exception records observed event
fulfillment (timestamp and evidence reference), only for an event-ended record;
it cannot terminate standing authority. No deletion/edit command exists.

A query has exactly scope (all four dimensions, each a single concrete literal)
and action. Lookups resolve that concrete intersection by original message time;
newer records replace older ones only there and only for the same action. A finite
record stops applying at its exclusive end; permanent supersession never revives
an older ended record. Equal-time conflicting records fail as ambiguous rather
than choosing insertion order. Replays of an identical id are idempotent.
No match reports standing-rule-applies; this tool never invents that rule.
hold-evidence requires the named effective withhold/require record; an allow
record naming a different owner may also evidence transferred ownership.
The command only reports evidence and does not create, release, or schedule holds.
"""
import argparse
import datetime as dt
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile


DIMENSIONS = {"project", "people", "prs", "branches"}
FIELDS = {"id", "quote", "source", "scope", "action", "owner", "effect", "condition", "end"}


def require(ok, message):
    if not ok:
        raise ValueError(message)


def keys(value, expected, label):
    require(isinstance(value, dict) and set(value) == expected, f"invalid {label} fields")


def string(value, label):
    require(isinstance(value, str) and bool(value.strip()), f"missing {label}")
    return value


def time(value):
    string(value, "timestamp")
    stamp = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(stamp.tzinfo is not None, "timestamp needs a timezone")
    return stamp


def now():
    return dt.datetime.now(dt.timezone.utc).isoformat()


def original(source, quote, stored):
    expected = {"transcript", "line", "kind"} | ({"sha256"} if stored else set())
    keys(source, expected, "source")
    require(source["kind"] == "chat", "source must be an original human chat")
    path = Path(string(source["transcript"], "transcript reference"))
    require(path.is_absolute(), "transcript reference must be absolute")
    require(type(source["line"]) is int and source["line"] > 0, "invalid transcript line")
    raw = None
    with path.open("rb") as transcript:
        for number, row in enumerate(transcript, 1):
            if number == source["line"]:
                raw = row
                break
    require(raw is not None, "transcript line absent")
    row = json.loads(raw)
    require(isinstance(row, dict) and not row.get("isMeta") and not row.get("isCompactSummary"),
            "source is not an original human message")
    if row.get("type") == "user":
        require(isinstance(row.get("origin"), dict) and row["origin"].get("kind") == "human",
                "source is not an original human message")
        message = row.get("message")
        require(isinstance(message, dict), "source message must be an object")
        content = message.get("content")
        if isinstance(content, list):
            require(all(isinstance(part, dict) and part.get("type") == "text" for part in content),
                    "source contains non-human/tool content")
            content = "\n".join(part.get("text", "") for part in content)
    elif row.get("type") == "attachment":
        attachment = row.get("attachment")
        require(isinstance(attachment, dict) and attachment.get("type") == "queued_command"
                and attachment.get("commandMode") == "prompt",
                "source is not a queued human command")
        require(isinstance(attachment.get("origin"), dict)
                and attachment["origin"].get("kind") == "human"
                and attachment.get("humanTurn") is True,
                "queued source needs a verified human turn")
        content = attachment.get("prompt")
    else:
        raise ValueError("source is not an original human message")
    require(isinstance(content, str) and content == string(quote, "owner words"),
            "owner words do not match original transcript")
    stamp = row.get("timestamp")
    time(stamp)
    digest = hashlib.sha256(raw).hexdigest()
    if stored:
        require(source["sha256"] == digest, "original transcript changed")
    return stamp, {**source, "sha256": digest}


def check_scope(scope, query=False):
    keys(scope, DIMENSIONS, "scope")
    for name, value in scope.items():
        if query:
            require(string(value, name) != "*", "query must name concrete subjects")
        else:
            require(isinstance(value, list) and bool(value), f"empty scope: {name}")
            for item in value:
                string(item, name)
            require(len(set(value)) == len(value), f"duplicate scope: {name}")
            require("*" not in value or value == ["*"], "wildcard cannot mix with literals")


def check_record(record, stored=False):
    fields = FIELDS | ({"message_time", "starts_at"} if stored else set())
    if not stored and isinstance(record, dict) and "starts_at" in record:
        fields = fields | {"starts_at"}
    keys(record, fields, "authority record")
    require(re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,100}", string(record["id"], "id")), "invalid id")
    for name in ("action", "owner"):
        require(string(record[name], name) != "*", f"{name} must be literal")
    require(record["effect"] in ("allow", "withhold", "require"), "invalid effect")
    require(isinstance(record["condition"], str), "condition must be text")
    if record["effect"] == "require":
        string(record["condition"], "required condition")
    check_scope(record["scope"])
    stamp, source = original(record["source"], record["quote"], stored)
    if stored:
        require(record["message_time"] == stamp, "message time differs from owner source")
    starts_at = record.get("starts_at", stamp)
    require(time(starts_at) >= time(stamp), "authority cannot start before the original message")
    end = record["end"]
    require(isinstance(end, dict), "invalid end")
    kind = end.get("kind")
    if kind == "standing":
        keys(end, {"kind"}, "standing end")
    elif kind == "time":
        keys(end, {"kind", "at"}, "time end")
        require(time(end["at"]) > time(starts_at), "end must follow applicability start")
    elif kind == "event":
        keys(end, {"kind", "event"}, "event end")
        string(end["event"], "ending event")
    else:
        raise ValueError("end must explicitly name standing, time, or event")
    return {**record, "message_time": stamp, "starts_at": starts_at, "source": source}


def empty_store():
    return {"version": 1, "records": [], "ended_exceptions": []}


def load(path):
    if not path.exists() and not path.is_symlink():
        return empty_store()
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, "store must be a regular unlinked file")
    require(stat.S_IMODE(info.st_mode) & 0o077 == 0, "authority store must be private (0600)")
    store = json.loads(path.read_text())
    keys(store, {"version", "records", "ended_exceptions"}, "store")
    require(type(store["version"]) is int and store["version"] == 1 and isinstance(store["records"], list)
            and isinstance(store["ended_exceptions"], list), "invalid authority store")
    ids = {}
    for record in store["records"]:
        check_record(record, stored=True)
        require(record["id"] not in ids, "duplicate authority id")
        ids[record["id"]] = record
    ended = set()
    for end in store["ended_exceptions"]:
        keys(end, {"id", "at", "evidence"}, "exception fulfillment")
        record = ids.get(end["id"])
        require(record is not None and record["end"]["kind"] == "event", "only event exceptions can finish")
        require(end["id"] not in ended, "duplicate exception fulfillment")
        require(time(end["at"]) >= time(record["starts_at"]), "fulfillment predates exception applicability")
        string(end["evidence"], "fulfillment evidence")
        ended.add(end["id"])
    return store


def save(path, store):
    fd, temp = tempfile.mkstemp(prefix=".owner-authority-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as out:
            json.dump(store, out, indent=2, ensure_ascii=False)
            out.write("\n")
            out.flush()
            os.fsync(out.fileno())
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def active(record, store, at):
    if time(record["starts_at"]) > at:
        return False
    end = record["end"]
    if end["kind"] == "time" and at >= time(end["at"]):
        return False
    return not any(item["id"] == record["id"] and at >= time(item["at"])
                   for item in store["ended_exceptions"])


def lookup(store, query, at):
    keys(query, {"scope", "action"}, "query")
    check_scope(query["scope"], query=True)
    string(query["action"], "query action")
    matches = [record for record in store["records"] if record["action"] == query["action"]
               and active(record, store, at)
               and all(record["scope"][name] == ["*"] or value in record["scope"][name]
                       for name, value in query["scope"].items())]
    matches.sort(key=lambda record: time(record["message_time"]), reverse=True)
    if len(matches) > 1:
        require(time(matches[0]["message_time"]) != time(matches[1]["message_time"]),
                "ambiguous equal-time authority; consult original owner words")
    return {"disposition": "record-applies" if matches else "standing-rule-applies",
            "record": matches[0] if matches else None}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    home = Path(os.environ.get("FM_HOME", Path(__file__).resolve().parent.parent))
    parser.add_argument("--data", default=os.environ.get("FM_DATA_OVERRIDE", str(home / "data")))
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("record").add_argument("--input", required=True)
    for name in ("lookup", "hold-evidence", "render"):
        command = commands.add_parser(name)
        command.add_argument("--at", default=now())
        if name != "render":
            command.add_argument("--query", required=True)
        if name == "hold-evidence":
            command.add_argument("--id", required=True)
            command.add_argument("--actor", default="firstmate")
    finish = commands.add_parser("end-exception")
    for name in ("id", "at", "evidence"):
        finish.add_argument("--" + name, required=True)
    commands.add_parser("validate")
    args = parser.parse_args()
    path = Path(args.data) / "owner-authority.json"
    try:
        if args.command in ("record", "end-exception"):
            path.parent.mkdir(parents=True, exist_ok=True)
            lock_fd = os.open(str(path) + ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
            with os.fdopen(lock_fd, "a") as lock:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
                store = load(path)
                if args.command == "record":
                    proposal = check_record(json.loads(Path(args.input).read_text()))
                    existing = next((item for item in store["records"] if item["id"] == proposal["id"]), None)
                    require(existing is None or existing == proposal, "id already binds different authority")
                    if existing is None:
                        store["records"].append(proposal)
                else:
                    record = next((item for item in store["records"] if item["id"] == args.id), None)
                    require(record is not None and record["end"]["kind"] == "event", "only event exceptions can finish")
                    require(time(args.at) >= time(record["starts_at"]), "fulfillment predates exception applicability")
                    event = {"id": args.id, "at": args.at, "evidence": string(args.evidence, "fulfillment evidence")}
                    existing = next((item for item in store["ended_exceptions"] if item["id"] == args.id), None)
                    require(existing is None or existing == event, "exception already ended with different evidence")
                    if existing is None:
                        store["ended_exceptions"].append(event)
                save(path, store)
            result = {"records": len(store["records"]), "ended_exceptions": len(store["ended_exceptions"])}
        else:
            store = load(path)
            if args.command == "validate":
                result = {"records": len(store["records"]), "original_sources": len({
                    (item["source"]["transcript"], item["source"]["line"]) for item in store["records"]}),
                          "ended_exceptions": len(store["ended_exceptions"])}
            elif args.command == "render":
                at = time(args.at)
                print("OWNER AUTHORITY: re-read from disk; original owner words outrank compaction summaries.")
                print("Absent authority uses standing rules; invalid evidence must be repaired before relying on it.")
                result = {"store": str(path), "present": path.exists(), **store,
                          "active_records": sum(active(item, store, at) for item in store["records"])}
            else:
                result = lookup(store, json.loads(Path(args.query).read_text()), time(args.at))
                if args.command == "hold-evidence":
                    record = result["record"]
                    require(record is not None and record["id"] == args.id,
                            "named authority does not cover this action now; use the standing rule")
                    require(record["effect"] in ("withhold", "require") or record["owner"] != args.actor,
                            "allow record does not evidence an owner-imposed hold")
                    result["evidence"] = f"{path}#{record['id']}"
        print(json.dumps(result, indent=2, ensure_ascii=False))
    except (OSError, ValueError, TypeError, KeyError) as exc:
        print(f"error: owner authority invalid: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
