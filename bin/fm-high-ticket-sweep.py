#!/usr/bin/env python3
"""Schedule a connector-driven High/Urgent sweep and classify supplied pages.

Usage: fm-high-ticket-sweep.py arm --project ID --owner ID [--interval 86400]
       fm-high-ticket-sweep.py check | request
       fm-high-ticket-sweep.py analyze --pages JSON --evidence JSON
       fm-high-ticket-sweep.py disarm

FM_HOME selects the home. The model supplies complete Rocketboard pages and fresh
PR/secondmate evidence; this program never reads or writes cards. A scheduled
occurrence emits one instruction, never another model turn by itself.
The default daily occurrence costs one model turn and several connector page
reads. Page input has project, source_count, and pages with project,
requested_cursor, next_cursor, and cards containing id, assignee, priority,
completed. Evidence has prs_complete, handoffs_complete, prs (state, title,
body), and handoffs (ticket_id, state). False completeness leaves unmatched
cards uncertain. Source counts are checked before any finding is printed.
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

ROOT = Path(__file__).resolve().parent
HOME = Path(os.environ.get("FM_HOME", ROOT.parent))
CONFIG = HOME / "config" / "high-ticket-sweep.json"
STATE = HOME / "state"
STAMP = STATE / ".high-ticket-sweep-last"
CHECK = STATE / "high-ticket-sweep.check.sh"
TICKET = re.compile(r"(?<![A-Za-z0-9_-])[A-Z]+-[0-9]+(?![A-Za-z0-9_-])")


def fail(message):
    raise ValueError(message)


def read_json(path):
    with open(path, encoding="utf-8") as stream:
        return json.load(stream)


def config():
    cfg = read_json(CONFIG)
    if not isinstance(cfg, dict) or not all(isinstance(cfg.get(k), str) and cfg[k] for k in ("project", "owner", "repository")):
        fail("invalid sweep config")
    if type(cfg.get("interval")) is not int or not 60 <= cfg["interval"] <= 604800:
        fail("invalid sweep interval")
    return cfg


def instruction(cfg):
    return ("high-ticket-sweep: List every Rocketboard card "
            f"in project {cfg['project']}, paging to the end; analyze only open High/Urgent cards assigned to {cfg['owner']}. "
            "preserve source_count from the project, project, requested_cursor, next_cursor, id, assignee, priority, "
            "and completed on every page/card. Obtain current open PR titles and bodies with gh-axi and "
            "recorded secondmate handoffs; set completeness flags honestly, then run bin/fm-high-ticket-sweep.py "
            "analyze --pages <complete-pages.json> --evidence <current-evidence.json>. "
            "Report uncovered and uncertain cards separately; do not change cards.")


def check():
    cfg = config()
    STATE.mkdir(exist_ok=True)
    lock = STATE / ".high-ticket-sweep-lock"
    with open(lock, "a+", encoding="utf-8") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        now = int(time.time())
        try:
            last = int(STAMP.read_text().strip())
        except FileNotFoundError:
            last = 0
        except ValueError:
            fail("invalid last-run stamp")
        if now - last < cfg["interval"]:
            return
        tmp = STAMP.with_name(STAMP.name + f".{os.getpid()}.tmp")
        tmp.write_text(str(now) + "\n")
        os.replace(tmp, STAMP)
        print(instruction(cfg))


def arm(args):
    if not args.project or not args.owner or not args.repository or not 60 <= args.interval <= 604800:
        fail("project, owner, repository, and interval are required; interval range is 60..604800")
    (HOME / "config").mkdir(exist_ok=True)
    STATE.mkdir(exist_ok=True)
    CONFIG.write_text(json.dumps({"project": args.project, "owner": args.owner, "repository": args.repository, "interval": args.interval}) + "\n")
    CONFIG.chmod(0o600)
    CHECK.write_text(f'#!/usr/bin/env bash\nexec python3 {shlex.quote(str(Path(__file__).resolve()))} check\n')
    CHECK.chmod(0o700)
    os.chmod(CHECK, 0o700)
    import subprocess
    subprocess.run([str(ROOT / "fm-check-register.sh"), "high-ticket-sweep"], check=True, env={**os.environ, "FM_HOME": str(HOME)})


def pages(path, project):
    document = read_json(path)
    if not isinstance(document, dict) or document.get("project") != project or not isinstance(document.get("pages"), list) or not document["pages"]:
        fail("wrong project or no pages")
    if type(document.get("source_count")) is not int or document["source_count"] < 0:
        fail("missing source card count")
    expected = None
    seen_cursors = set()
    cards = {}
    for page in document["pages"]:
        if not isinstance(page, dict) or page.get("project") != project:
            fail("page project mismatch")
        cursor = page.get("requested_cursor")
        next_cursor = page.get("next_cursor")
        if cursor != expected or (cursor is not None and (not isinstance(cursor, str) or not cursor or cursor in seen_cursors)):
            fail("discontinuous or repeated pagination")
        if next_cursor is not None and (not isinstance(next_cursor, str) or not next_cursor or next_cursor == cursor):
            fail("invalid next cursor")
        seen_cursors.add(cursor)
        rows = page.get("cards")
        if not isinstance(rows, list):
            fail("missing card list")
        for card in rows:
            if not isinstance(card, dict) or not all(k in card for k in ("id", "assignee", "priority", "completed")):
                fail("incomplete card")
            if not isinstance(card["id"], str) or not TICKET.fullmatch(card["id"]) or card["assignee"] is not None and not isinstance(card["assignee"], str) or card["priority"] is not None and not isinstance(card["priority"], str) or type(card["completed"]) is not bool:
                fail("invalid card field")
            prior = cards.get(card["id"])
            if prior and prior != card:
                fail("conflicting duplicate card")
            cards[card["id"]] = card
        expected = next_cursor
    if expected is not None:
        fail("unfinished pagination")
    if len(cards) != document["source_count"]:
        fail("card count differs from source count")
    return cards, len(document["pages"])


def ids(text):
    return set(TICKET.findall(text.upper()))


def task_ids(home, project):
    found = set()
    count = 0
    for meta in (home / "state").glob("*.meta"):
        if not meta.is_file():
            continue
        values = dict(line.rstrip("\n").split("=", 1) for line in meta.read_text(errors="replace").splitlines() if "=" in line)
        if values.get("kind") == "secondmate" or values.get("project") != project:
            continue
        count += 1
        status = home / "state" / (meta.stem + ".status")
        if status.is_file():
            states = [line.split(":", 1)[0] for line in status.read_text(errors="replace").splitlines() if line.split(":", 1)[0] in ("working", "needs-decision", "blocked", "paused", "done", "failed")]
            if states and states[-1] in ("done", "failed"):
                continue
        found |= ids(meta.stem)
        for field in ("ticket", "ticket_id", "title"):
            found |= ids(values.get(field, ""))
    backlog = home / "data" / "backlog.md"
    if backlog.is_file():
        section = None
        for line in backlog.read_text(errors="replace").splitlines():
            if line.startswith("## "):
                section = line[3:].strip()
            if section == "In flight" and line.startswith("- [ ] "):
                found |= ids(line)
    return found, count


def analyze(args):
    cfg = config()
    cards, page_count = pages(args.pages, cfg["project"])
    evidence = read_json(args.evidence)
    if not isinstance(evidence, dict) or not isinstance(evidence.get("prs"), list) or not isinstance(evidence.get("handoffs"), list):
        fail("incomplete PR or handoff evidence")
    if type(evidence.get("prs_complete")) is not bool or type(evidence.get("handoffs_complete")) is not bool:
        fail("missing evidence completeness flags")
    owned, task_count = task_ids(HOME, cfg["repository"])
    prs, stale = set(), set()
    for pr in evidence["prs"]:
        if not isinstance(pr, dict) or pr.get("state") not in ("open", "stale") or not isinstance(pr.get("title"), str) or not isinstance(pr.get("body"), str):
            fail("invalid PR evidence")
        target = prs if pr["state"] == "open" else stale
        target.update(ids(pr["title"] + "\n" + pr["body"]))
    handoffs = set()
    for item in evidence["handoffs"]:
        if not isinstance(item, dict) or not isinstance(item.get("ticket_id"), str) or not TICKET.fullmatch(item["ticket_id"]) or item.get("state") not in ("queued", "in_flight"):
            fail("invalid handoff evidence")
        handoffs.add(item["ticket_id"])
    result = {"pages": page_count, "cards": len(cards), "source_cards": len(cards), "task_records": task_count,
              "prs": len(evidence["prs"]), "handoffs": len(evidence["handoffs"]),
              "covered": [], "uncovered": [], "uncertain": []}
    for ticket, card in sorted(cards.items()):
        if card["assignee"] != cfg["owner"] or card["priority"] not in ("High", "Urgent") or card["completed"]:
            continue
        if ticket in owned or ticket in handoffs or ticket in prs:
            result["covered"].append(ticket)
        elif ticket in stale or not evidence["prs_complete"] or not evidence["handoffs_complete"]:
            result["uncertain"].append(ticket)
        else:
            result["uncovered"].append(ticket)
    print(json.dumps(result, sort_keys=True))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    setup = sub.add_parser("arm")
    setup.add_argument("--project", required=True)
    setup.add_argument("--owner", required=True)
    setup.add_argument("--repository", required=True, help="exact path recorded in task metadata")
    setup.add_argument("--interval", type=int, default=86400)
    sub.add_parser("check")
    sub.add_parser("request")
    sub.add_parser("disarm")
    analysis = sub.add_parser("analyze")
    analysis.add_argument("--pages", type=Path, required=True)
    analysis.add_argument("--evidence", type=Path, required=True)
    args = parser.parse_args()
    try:
        if args.command == "arm":
            arm(args)
        elif args.command == "check":
            check()
        elif args.command == "request":
            print(instruction(config()))
        elif args.command == "analyze":
            analyze(args)
        else:
            import subprocess
            subprocess.run([str(ROOT / "fm-check-unregister.sh"), "high-ticket-sweep"], check=True, env={**os.environ, "FM_HOME": str(HOME)})
            CHECK.unlink(missing_ok=True)
            STAMP.unlink(missing_ok=True)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"high-ticket-sweep: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
