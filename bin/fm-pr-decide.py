#!/usr/bin/env python3
"""Decide and synchronously merge one GitHub candidate; never discover authority.

Usage: fm-pr-decide.sh --pr URL --head SHA --policy FILE
       --authority-command EXECUTABLE --holds-command EXECUTABLE
       --tracking EXISTING-ITEM [--task ID] [--retry-after SECONDS]

The workstation check reports only URL/head and invokes this command separately.
The command requires FM_HOME, uses FM_STATE_OVERRIDE or FM_HOME/state, and emits
one JSON object on stdout. Diagnostics and the existing merge guard go to stderr.
Exit 0 means a recorded decision (including a safe refusal); exit 2 is invalid
input or an unreadable outcome store. No live tests or check wiring are installed.

Policy v1: {version:1, repository:"owner/repo", source_ref:"written-rule-ref",
 rules:[{source:"feat/*",target:"development",kind:"teammate",
 authors:["login"],method:"squash"}], parents:{"PR-URL":["PARENT-URL"]}}.
The parent map is mandatory, including {} when no order was stated. Rules must
match exactly once by live source glob, exact target and author login. Kinds are
teammate, worker, backport, promotion, urgent; methods merge, squash, rebase.
Policy selects method, never authority. Urgent source segments, staging targets,
promotion and urgent kinds always require an owner decision. No base freshness
rule is added. Fork source repositories are refused.

Adapters run with no arguments, with a v1 JSON request on stdin containing
subject, head, pr, repository, number, author, source, target, kind, task.
They must query their owner's current records on every call and echo version,
subject and head. Authority responds with authorized (boolean), detail (nonempty)
and records (nonempty string array for a grant); only WP3 or an owner-maintained
standing-rule resolver can supply it. Holds responds with holds (string array,
complete active hold IDs for this PR, including WP4 self and owner holds).
Missing, failed, malformed or mismatched adapters refuse. Adapters must not
interpret elapsed time as owner approval. Adapter execution is bounded at 30s.
Legacy state/frogpile-merge-hold.txt is additionally read: blank lines/comments,
positive PR numbers, or canonical PR URLs, one per line; malformed rows refuse.
A missing legacy list is empty; unreadable/symlink input refuses.

state/merge-decisions/<SHA256(subject NUL head)>.json holds one atomically replaced
v1 outcome per PR/head, serialized by a per-subject POSIX flock. Merged outcomes
are terminal. Waiting outcomes with no attempted action can be reevaluated.
An attempted action is durably recorded by fm-pr-merge.sh after its preflight
and BEFORE its forge call, as <key>.attempt.json with {head:SHA}. The internal
--record-attempt KEY --head SHA command creates and fsyncs that single-use file
with O_EXCL; it requires an existing regular state/merge-decisions directory.
A retry
reconciles a landed merge from the forge, but never issues a second merge after
an ambiguous interruption/refusal. This conservative wait needs operator review.

Output includes result (merged, waiting, not-eligible) and WP1 subject/facts,
disposition, detail, owner, next_check, tracking, waiting_since, recorded_at.
Facts include head and sorted complete hold IDs. The workstation passes these
fields to WP1's outcome writer for its actual queue row; this command never
writes wake-outcomes.jsonl or invents row_digest/sequence/actor. Not-eligible is
disposition done (the decision was completed); waiting requires existing tracking.
Only the WP1 writer can bind this bundle to a queue row and authorize ack.
"""

import argparse
import base64
import contextlib
import fcntl
import fnmatch
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent
SHA = re.compile(r"[0-9a-f]{40}")
URL = re.compile(r"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]*)")
KINDS = {"teammate", "worker", "backport", "promotion", "urgent"}


class Refusal(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refusal(message)


def nonempty(value):
    return isinstance(value, str) and bool(value.strip()) and not any(c in value for c in "\r\n\x00")


def strings(value):
    return isinstance(value, list) and all(nonempty(item) for item in value)


def read_json(path):
    require(path.is_file() and not path.is_symlink(), f"unreadable regular file: {path}")
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise Refusal(f"unreadable JSON: {path}") from exc


def run(argv, request=None):
    try:
        proc = subprocess.run(argv, input=None if request is None else json.dumps(request),
                              text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Refusal(f"command unavailable: {argv[0]}") from exc
    require(proc.returncode == 0, f"command refused: {argv[0]}: {proc.stderr.strip()[:500]}")
    return proc.stdout


def forge(endpoint, fields=(), query=None, projection="."):
    args = ["gh-axi", "api"]
    if query is not None:
        args += ["POST"]
    args += [endpoint]
    if query is not None:
        args += ["--field", "query=" + query]
    for key, value in fields:
        args += ["--field", f"{key}={value}"]
    args += ["--jq", projection + "|tojson|@base64"]
    output = run(args)
    require(re.search(r"^  truncated: false$", output, re.M), "forge response truncated or unreadable")
    bodies = re.findall(r'^  body: "?([A-Za-z0-9+/=]+)"?$', output, re.M)
    require(len(bodies) == 1, "forge response lacks one encoded JSON body")
    try:
        result = json.loads(base64.b64decode(bodies[0], validate=True))
    except (ValueError, TypeError) as exc:
        raise Refusal("invalid forge JSON") from exc
    require(isinstance(result, dict) and not result.get("errors"), "forge returned errors")
    return result


def live_pr(repo, number):
    # Exclude bodies and links before gh-axi's bounded output encoder: a large
    # PR description must not truncate the identity needed for a safe decision.
    result = forge(f"/repos/{repo}/pulls/{number}", projection=(
        "{number,html_url,state,merged,user:{login:.user.login},"
        "head:{sha:.head.sha,ref:.head.ref,repo:{full_name:.head.repo.full_name}},"
        "base:{ref:.base.ref,repo:{full_name:.base.repo.full_name}}}"))
    require(result.get("number") == number and result.get("html_url") == f"https://github.com/{repo}/pull/{number}",
            "forge candidate identity mismatch")
    require(result.get("base", {}).get("repo", {}).get("full_name") == repo, "forge repository mismatch")
    require(SHA.fullmatch(result.get("head", {}).get("sha", "")), "unreadable current head")
    require(result.get("state") in {"open", "closed"} and type(result.get("merged")) is bool,
            "unreadable PR state")
    return result


def review_threads(repo, number):
    owner, name = repo.split("/")
    cursor = None
    unresolved = []
    seen = set()
    while True:
        # JSON strings are valid GraphQL string literals; the URL parser limits
        # repository names, and cursors are encoded rather than interpolated raw.
        after = "" if cursor is None else ", after:" + json.dumps(cursor)
        query = ('query { repository(owner:' + json.dumps(owner) + ',name:' + json.dumps(name)
                 + ') { pullRequest(number:' + str(number) + ') { reviewThreads(first:25' + after
                 + ') { nodes { id isResolved } pageInfo { hasNextPage endCursor } } } } }')
        result = forge("graphql", query=query)
        try:
            connection = result["data"]["repository"]["pullRequest"]["reviewThreads"]
            nodes, page = connection["nodes"], connection["pageInfo"]
            require(isinstance(nodes, list) and type(page["hasNextPage"]) is bool, "unreadable review threads")
            for node in nodes:
                require(nonempty(node.get("id")) and type(node.get("isResolved")) is bool,
                        "unreadable review thread")
                if not node["isResolved"]:
                    unresolved.append(node["id"])
            if not page["hasNextPage"]:
                return sorted(set(unresolved))
            cursor = page.get("endCursor")
            require(nonempty(cursor) and cursor not in seen, "invalid review-thread pagination")
            seen.add(cursor)
        except (KeyError, TypeError, AttributeError) as exc:
            raise Refusal("unreadable review threads") from exc


def validate_policy(policy, repo):
    require(isinstance(policy, dict) and type(policy.get("version")) is int
            and policy["version"] == 1, "unknown policy version")
    require(policy.get("repository") == repo and nonempty(policy.get("source_ref")), "policy identity/source missing")
    require(isinstance(policy.get("rules"), list) and policy["rules"], "no policy rules")
    require(isinstance(policy.get("parents"), dict), "stated parent order must be explicit")
    for pr, parents in policy["parents"].items():
        require(URL.fullmatch(pr) and pr.startswith(f"https://github.com/{repo}/pull/"), "invalid ordered PR")
        require(strings(parents) and len(parents) == len(set(parents)), "invalid parent order")
        require(all(URL.fullmatch(parent) and parent.startswith(f"https://github.com/{repo}/pull/")
                    and parent != pr for parent in parents), "invalid parent identity")
    for rule in policy["rules"]:
        require(isinstance(rule, dict) and nonempty(rule.get("source")) and nonempty(rule.get("target")),
                "invalid source/target policy")
        require(rule.get("kind") in KINDS and rule.get("method") in {"merge", "squash", "rebase"},
                "unknown policy kind/method")
        require(strings(rule.get("authors")) and rule["authors"], "policy author allowlist missing")


def classify(policy, live):
    source, target, author = live["head"].get("ref"), live["base"].get("ref"), live.get("user", {}).get("login")
    require(all(nonempty(item) for item in (source, target, author)), "unreadable author or branch kind")
    matches = [rule for rule in policy["rules"] if fnmatch.fnmatchcase(source, rule["source"])
               and target == rule["target"] and author in rule["authors"]]
    require(len(matches) == 1, "unknown or ambiguous author/source/target/kind")
    return matches[0], source, target, author


def adapter(command, request):
    require(command.is_file() and os.access(command, os.X_OK), f"missing owner adapter: {command}")
    try:
        result = json.loads(run([str(command.resolve())], request))
    except ValueError as exc:
        raise Refusal("invalid adapter JSON") from exc
    require(isinstance(result, dict) and type(result.get("version")) is int and result["version"] == 1
            and result.get("subject") == request["subject"] and result.get("head") == request["head"],
            "adapter identity mismatch")
    return result


def legacy_holds(state, pr, number):
    path = state / "frogpile-merge-hold.txt"
    if not path.exists() and not path.is_symlink():
        return []
    require(path.is_file() and not path.is_symlink(), "legacy hold list unreadable")
    holds = []
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        require(re.fullmatch(r"[1-9][0-9]*", line) or URL.fullmatch(line), "legacy hold list malformed")
        if line in {str(number), pr}:
            holds.append("legacy:" + line)
    return holds


def save(path, value):
    require(not path.is_symlink(), "symlink outcome refused")
    fd, name = tempfile.mkstemp(prefix=".outcome-", dir=path.parent)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(value, stream, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def record_attempt(state, key, head):
    require(re.fullmatch(r"[a-f0-9]{64}", key) and SHA.fullmatch(head), "invalid attempt binding")
    store = state / "merge-decisions"
    require(store.is_dir() and not store.is_symlink(), "attempt store missing")
    path = store / (key + ".attempt.json")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as stream:
        json.dump({"head": head}, stream)
        stream.flush()
        os.fsync(stream.fileno())
    directory = os.open(store, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


@contextlib.contextmanager
def subject_lock(store, subject):
    path = store / (hashlib.sha256(subject.encode()).hexdigest() + ".lock")
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), "invalid subject lock")
        fcntl.flock(fd, fcntl.LOCK_EX)
        yield
    finally:
        os.close(fd)


def decide(args, state, store, repo, number, subject):
    key = hashlib.sha256((subject + "\0" + args.head).encode()).hexdigest()
    path = store / (key + ".json")
    attempt = store / (key + ".attempt.json")
    attempted = attempt.exists() or attempt.is_symlink()
    if attempted:
        require(read_json(attempt) == {"head": args.head}, "attempt identity mismatch")
    previous = read_json(path) if path.exists() or path.is_symlink() else None
    if previous is not None:
        require(isinstance(previous, dict) and previous.get("version") == 1 and previous.get("subject") == subject
                and previous.get("facts", {}).get("head") == args.head
                and previous.get("result") in {"merged", "waiting", "not-eligible"}
                and type(previous.get("attempted")) is bool, "outcome identity/state mismatch")
        if previous["result"] == "merged":
            return previous
    now = int(time.time())
    outcome = dict(version=1, subject=subject, pr=args.pr, facts={"head": args.head, "holds": []},
                   result="waiting", disposition="waiting", detail="decision pending", recorded_at=now,
                   waiting_since=now, owner="firstmate", next_check=now + args.retry_after,
                   tracking=args.tracking, attempted=attempted)
    if previous and previous.get("disposition") == "waiting":
        outcome["waiting_since"] = previous["waiting_since"]

    def finish(result, detail, owner="firstmate"):
        outcome.update(result=result, detail=detail, owner=owner)
        if result != "waiting":
            outcome.update(disposition="done", owner=None, next_check=None, tracking=None, waiting_since=None)
        if previous and previous.get("facts") != outcome["facts"] and result == "waiting":
            outcome["waiting_since"] = now
        save(path, outcome)
        return outcome

    try:
        live = live_pr(repo, number)
        if live["head"]["sha"] != args.head:
            return finish("waiting", "candidate head changed; publish a new candidate")
        if live["merged"]:
            return finish("merged", "forge confirms this exact PR/head is merged")
        if outcome["attempted"]:
            return finish("waiting", "previous merge attempt requires reconciliation; no second merge issued")
        if live["state"] != "open":
            return finish("not-eligible", "PR is closed without a merge")
        require(live["head"].get("repo", {}).get("full_name") == repo, "fork source repository is not eligible")
        policy = read_json(args.policy)
        try:
            validate_policy(policy, repo)
        except Refusal:
            outcome["requires_owner"] = True
            raise
        try:
            rule, source, target, author = classify(policy, live)
        except Refusal as exc:
            outcome["requires_owner"] = True
            return finish("not-eligible", str(exc), "owner")
        outcome.update(kind=rule["kind"], method=rule["method"], author=author, source=source, target=target)
        outcome["facts"].update(kind=rule["kind"], author=author, source=source, target=target)
        require(rule["kind"] != "worker" or args.task is not None,
                "worker PR requires its existing task ID for task-specific guards")
        if target.casefold() == "staging" or rule["kind"] in {"promotion", "urgent"} or re.search(
                r"(^|[/_.-])urgent($|[/_.-])", source, re.I):
            outcome["requires_owner"] = True
            return finish("waiting", "Urgent/staging/promotion requires owner review; automatic merge forbidden", "owner")
        request = dict(version=1, subject=subject, head=args.head, pr=args.pr, repository=repo,
                       number=number, author=author, source=source, target=target, kind=rule["kind"], task=args.task)
        outcome["facts"]["holds"] = sorted(legacy_holds(state, args.pr, number))
        hold_result = adapter(args.holds_command, request)
        require(strings(hold_result.get("holds")), "hold adapter returned unreadable hold set")
        outcome["facts"]["holds"] = sorted(set(outcome["facts"]["holds"] + hold_result["holds"]))
        if outcome["facts"]["holds"]:
            return finish("waiting", "active holds: " + ", ".join(outcome["facts"]["holds"]), "hold-owner")
        outcome["facts"]["parents"] = {}
        for parent in policy["parents"].get(args.pr, []):
            parent_number = int(URL.fullmatch(parent).group(2))
            merged = live_pr(repo, parent_number)["merged"]
            outcome["facts"]["parents"][parent] = merged
            if not merged:
                return finish("waiting", "stated parent has not landed: " + parent)
        threads = review_threads(repo, number)
        outcome["facts"]["review_threads"] = threads
        if threads:
            return finish("waiting", "open review threads: " + ", ".join(threads), "review-author")
        authority = adapter(args.authority_command, request)
        require(type(authority.get("authorized")) is bool and nonempty(authority.get("detail")),
                "unreadable authority decision")
        outcome["facts"]["authority"] = authority["authorized"]
        if not authority["authorized"]:
            outcome["requires_owner"] = True
            return finish("waiting", "merge authority not granted: " + authority["detail"], "owner")
        require(strings(authority.get("records")) and authority["records"], "authority grant has no owning record")
        outcome["authority_records"] = authority["records"]
        # Re-read identity after potentially paginated reviews and owner adapters.
        current = live_pr(repo, number)
        require(current["head"]["sha"] == args.head and current["head"].get("ref") == source
                and current["base"].get("ref") == target and current.get("user", {}).get("login") == author,
                "candidate identity changed during decision")
        require(current["state"] == "open" and not current["merged"], "candidate no longer open")
        outcome.update(detail="merge preflight pending")
        save(path, outcome)
        command = [str(ROOT / "fm-pr-merge.sh")]
        if args.task:
            command += [args.task]
        command += [args.pr, "--expected-head", args.head, "--attempt-key", key, "--", "--" + rule["method"]]
        # The existing guard owns green checks, draft/conflicts, away authority,
        # task holds and forge head binding. No bypass/auto/delete flags allowed.
        proc = subprocess.run(command, stdout=sys.stderr, stderr=sys.stderr)
        outcome["attempted"] = attempt.exists()
        landed = live_pr(repo, number)
        if landed["merged"] and landed["head"]["sha"] == args.head:
            return finish("merged", "confirmed merged through fm-pr-merge.sh")
        return finish("waiting", f"merge guard returned {proc.returncode}; landed merge unconfirmed")
    except (Refusal, OSError, ValueError, TypeError, KeyError, AttributeError) as exc:
        return finish("waiting", str(exc))


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "--record-attempt" and sys.argv[3] == "--head":
        state = Path(os.environ.get("FM_STATE_OVERRIDE", ""))
        require(state.is_absolute() and state.is_dir() and not state.is_symlink(), "invalid attempt state")
        record_attempt(state, sys.argv[2], sys.argv[4])
        return
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--pr", required=True)
    parser.add_argument("--head", required=True)
    parser.add_argument("--policy", type=Path, required=True)
    parser.add_argument("--authority-command", type=Path, required=True)
    parser.add_argument("--holds-command", type=Path, required=True)
    parser.add_argument("--tracking", required=True)
    parser.add_argument("--task")
    parser.add_argument("--retry-after", type=int, default=300)
    args = parser.parse_args()
    match = URL.fullmatch(args.pr)
    require(match and SHA.fullmatch(args.head), "canonical GitHub PR URL and full lowercase head SHA required")
    require(nonempty(args.tracking) and args.retry_after > 0, "existing tracking and positive retry interval required")
    require(args.task is None or re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]*", args.task), "invalid task ID")
    home = os.environ.get("FM_HOME")
    require(home and Path(home).is_absolute(), "explicit absolute FM_HOME required")
    state = Path(os.environ.get("FM_STATE_OVERRIDE", str(Path(home) / "state")))
    require(state.is_absolute() and state.is_dir() and not state.is_symlink(), "regular absolute state directory required")
    store = state / "merge-decisions"
    require(not store.is_symlink(), "symlink outcome store refused")
    store.mkdir(mode=0o700, exist_ok=True)
    repo, number = match.group(1), int(match.group(2))
    subject = f"github:{repo}:pull:{number}"
    with subject_lock(store, subject):
        result = decide(args, state, store, repo, number, subject)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (Refusal, OSError, ValueError, TypeError) as error:
        print(f"fm-pr-decide: {error}", file=sys.stderr)
        sys.exit(2)
