#!/usr/bin/env python3
"""Own the opt-in per-fix stage journal (Addendum 3 step 4b).

Usage: fm-fix-stage.py start ID --repo OWNER/REPO [--stale-after SECONDS]
       fm-fix-stage.py start ID --repo OWNER/REPO --requirements-file PATH [--early-pr]
       fm-fix-stage.py evidence ID --requirement KEY --artifact PATH --revision SHA [--receipt PATH]
       fm-fix-stage.py approve-evidence ID --decision-file PATH
       fm-fix-stage.py focused-checks ID --receipt PATH
       fm-fix-stage.py ready ID --head SHA --judgement-file PATH
       fm-fix-stage.py guard-ready ID [HEAD]
       fm-fix-stage.py ready-state ID
       fm-fix-stage.py capture ID PATH -- PRODUCER [ARGS...]
       fm-fix-stage.py approve ID --decision-file PATH
       fm-fix-stage.py pr ID --base BASE --title TITLE --body-file PATH
       fm-fix-stage.py rebuild ID
       fm-fix-stage.py guard-pr ID URL [HEAD]
       fm-fix-stage.py record-pr ID URL HEAD
       fm-fix-stage.py guard-merge ID URL
       fm-fix-stage.py merged ID URL
       fm-fix-stage.py rows | stale | validate
       fm-fix-stage.py notified ID TOKEN

FM_HOME and FM_STATE_OVERRIDE select the home and state directory as usual.
Enrollment requires existing task metadata with a real Git worktree and binds
its canonical path, branch, repository, and optional spawn_gen. Unenrolled
boundary calls are no-ops. No generic hold release is inferred as approval.
Capture executes the actual producer and binds a nonempty regular artifact
inside that worktree to its clean Git HEAD. Approval records explicit decision
bytes and that exact capture digest/head. The pr command owns GitHub creation
through gh-axi, reconciles an existing same-branch PR before creating, and
requires the forge head/base/repository to match. Existing PR registration and
merge entrypoints use the same guards. Confirmed merge publication supplies
the merged receipt; this internal command does not itself claim forge proof.

One JSON file state/ID.stage (schema fm-fix-stage.v1) contains identity, stage,
entered_at, limits, evidence, ordered events, and notified. Stages are building,
captures_ready, approved, pr_open, merged. Exact retries preserve timestamps;
different evidence refuses. Rebuild explicitly starts a new cycle and clears
approval/PR evidence, preserving history. Artifact or HEAD drift refuses before
PR/merge. Capture producers and forge calls run under the per-fix file lock;
an interrupted PR creation is recovered by the next pr invocation's live list.
Atomic replace plus fsync publishes complete records; a persistent advisory
lock (.ID.stage.lock) needs no stale-owner cleanup after process death.

An optional requirements file at enrollment is JSON with ticket, source, and
requirements entries (id, kind, role). Kinds: artifact, physical-device, test;
roles: before or after for captures, after for tests. These entries are immutable
for the fix, including across rebuilds. A pre-merge legacy journal may attach
requirements once without gaining early PR authority. An early-pr enrollment may register a
review PR at the current clean head before capture approval. PR registration
requires a focused-check receipt naming that head and does not assert acceptance
readiness. `evidence` hashes each nonempty artifact
and binds it to its declared role/revision. A physical-device receipt is a JSON
object with device_id, run_id, artifact_sha256, revision, role, signature;
the signature is base64 Ed25519 over canonical JSON of the other five fields,
verified against FM_HOME/config/fix-device-receipt.pub. A test receipt names
head, artifact_sha256, test, and result=pass. `ready` rechecks artifacts,
receipts, reported head, explicit capture approval, and visual/behavioral pass judgements with
nonempty rationales; it records a digest-bound acceptance decision. Missing or
stale evidence refuses by requirement id. `ready-state` is metadata-only for
parent publication; rows/stale/validate never hash artifacts or read a worktree.

Rows read ONLY journals, including enrolled fixes missing from composed board
rows. Stale prints ID<TAB>TOKEN<TAB>message for overdue nonterminal stages
(default limits: building 7200, captures_ready/approved 1800, pr_open 86400s).
fm-fix-stage.sh owns queue-before-notified delivery; acknowledgement never
resets age. Corrupt journals refuse consumers rather than disappearing.
"""

import argparse
import base64
import contextlib
import fcntl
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
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parent.parent
STATE = Path(os.environ.get("FM_STATE_OVERRIDE", str(Path(os.environ.get("FM_HOME", str(ROOT))) / "state")))
STAGES = ["building", "captures_ready", "approved", "pr_open", "merged"]
LIMITS = dict(zip(STAGES[:-1], (7200, 1800, 1800, 86400)))
SCHEMA = "fm-fix-stage.v1"


class Refused(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refused(message)


def safe_file(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1, f"unsafe file: {path}")
    return path


def slug(value):
    require(bool(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", value)), "invalid fix id")
    return value


def path_for(task):
    return STATE / (slug(task) + ".stage")


def run(argv, cwd=None):
    result = subprocess.run(argv, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    require(result.returncode == 0, f"command failed: {argv[0]}: {result.stderr.strip()}")
    return result.stdout.strip()


def git(wt, *args):
    return run(["git", "-C", str(wt), *args])


def metadata(task):
    path = safe_file(STATE / (slug(task) + ".meta"))
    fields = {}
    for line in path.read_text().splitlines():
        key, sep, value = line.partition("=")
        if sep:
            fields[key] = value
    require(bool(fields.get("worktree")), "task has no worktree")
    return {"worktree": str(Path(fields["worktree"]).resolve()), "spawn_gen": fields.get("spawn_gen", "")}


def identity(record):
    require(metadata(record["id"]) == {k: record[k] for k in ("worktree", "spawn_gen")}, "fix incarnation changed")
    require(git(record["worktree"], "branch", "--show-current") == record["branch"], "fix branch changed")


def head(record):
    identity(record)
    wt = record["worktree"]
    require(not git(wt, "status", "--porcelain", "--untracked-files=no"), "commit tracked changes before recording evidence")
    return git(wt, "rev-parse", "HEAD")


@contextlib.contextmanager
def locked(task, blocking=True):
    slug(task)
    require(STATE.is_dir() and not STATE.is_symlink(), "unsafe state directory")
    lock = STATE / ("." + task + ".stage.lock")
    fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode) and os.fstat(fd).st_nlink == 1, "unsafe stage lock")
        fcntl.flock(fd, fcntl.LOCK_EX | (0 if blocking else fcntl.LOCK_NB))
        yield
    finally:
        os.close(fd)


def validate(record, task):
    require(isinstance(record, dict) and record.get("schema") == SCHEMA and record.get("id") == task, "invalid stage identity/schema")
    require(record.get("stage") in STAGES, "invalid stage")
    for key in ("worktree", "repo", "branch"):
        require(isinstance(record.get(key), str) and bool(record[key]), f"invalid {key}")
    require(bool(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", record["repo"])), "invalid repository")
    require(isinstance(record.get("spawn_gen"), str), "invalid incarnation")
    require(type(record.get("entered_at")) is int and record["entered_at"] > 0, "invalid stage clock")
    require(isinstance(record.get("limits"), dict) and all(type(record["limits"].get(s)) is int and record["limits"][s] > 0 for s in STAGES[:-1]), "invalid stage limits")
    events = record.get("events")
    require(isinstance(events, list) and bool(events), "missing transition evidence")
    previous = None
    evidence = {}
    for event in events:
        require(isinstance(event, dict) and event.get("stage") in STAGES and type(event.get("at")) is int and event["at"] > 0 and isinstance(event.get("evidence"), dict), "invalid event")
        stage = event["stage"]
        require((stage == "building" and previous != "merged") or (previous is not None and STAGES.index(stage) == STAGES.index(previous) + 1) or (stage == "pr_open" and previous in ("building", "captures_ready") and record.get("early_pr") is True), "out-of-order event")
        if stage == "building":
            evidence = {}
        else:
            evidence[stage] = event["evidence"]
        previous = stage
    require(previous == record["stage"] and events[-1]["at"] == record["entered_at"] and record.get("evidence") == evidence, "stage/event divergence")
    for stage, proof in evidence.items():
        require(proof.get("fix") == task, "evidence belongs to another fix")
        if stage in ("captures_ready", "approved", "pr_open"):
            require(bool(re.fullmatch(r"[a-f0-9]{40}", proof.get("head", ""))), "invalid evidence head")
        if stage == "captures_ready":
            require(isinstance(proof.get("path"), str) and Path(proof["path"]).is_absolute() and bool(re.fullmatch(r"[a-f0-9]{64}", proof.get("digest", ""))), "invalid capture evidence")
        elif stage == "approved":
            require(bool(proof.get("decision")) and proof.get("capture_digest") == evidence["captures_ready"]["digest"] and proof["head"] == evidence["captures_ready"]["head"], "approval/capture mismatch")
        elif stage in ("pr_open", "merged"):
            require(valid_url(record, proof.get("url", "")), "PR belongs to another repository")
            if stage == "pr_open":
                if "approved" in evidence:
                    require(proof["head"] == evidence["approved"]["head"], "PR/approval head mismatch")
                else:
                    require(record.get("early_pr") is True, "PR lacks approval")
            else:
                require(proof["url"] == evidence["pr_open"]["url"], "merge/PR mismatch")
    requirements = record.get("requirements")
    if requirements is not None:
        require(isinstance(requirements, dict) and isinstance(requirements.get("ticket"), str) and bool(requirements["ticket"]) and isinstance(requirements.get("source"), str) and bool(requirements["source"]), "invalid acceptance source")
        entries = requirements.get("requirements")
        require(isinstance(entries, list) and bool(entries), "missing acceptance requirements")
        keys = set()
        for entry in entries:
            require(isinstance(entry, dict) and set(entry) == {"id", "kind", "role"}, "invalid acceptance requirement")
            key = entry["id"]
            require(isinstance(key, str) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}", key) and key not in keys, "invalid or duplicate requirement id")
            keys.add(key)
            require(entry["kind"] in ("artifact", "physical-device", "test") and entry["role"] in ("before", "after") and (entry["kind"] != "test" or entry["role"] == "after"), f"invalid requirement {key}")
        require(isinstance(record.get("acceptance_evidence"), dict) and set(record["acceptance_evidence"]) <= keys, "invalid acceptance evidence")
        for key, item in record["acceptance_evidence"].items():
            require(isinstance(item, dict) and isinstance(item.get("path"), str) and Path(item["path"]).is_absolute() and bool(re.fullmatch(r"[a-f0-9]{64}", item.get("digest", ""))) and bool(re.fullmatch(r"[a-f0-9]{40}", item.get("revision", ""))), f"invalid evidence {key}")
        require(record.get("early_pr") in (True, False) and (record.get("acceptance") is None or isinstance(record.get("acceptance"), dict)), "invalid acceptance decision")
        approval = record.get("capture_approval")
        if approval is not None:
            require(isinstance(approval, dict) and bool(re.fullmatch(r"[a-f0-9]{40}", approval.get("head", ""))) and isinstance(approval.get("decision"), str) and bool(approval["decision"]) and isinstance(approval.get("evidence_digests"), dict), "invalid capture approval")
        focused = record.get("focused_checks")
        if focused is not None:
            require(isinstance(focused, dict) and bool(re.fullmatch(r"[a-f0-9]{40}", focused.get("head", ""))) and focused.get("result") == "pass" and isinstance(focused.get("test"), str) and bool(focused["test"]), "invalid focused checks receipt")
        decision = record.get("acceptance")
        if decision is not None:
            require(bool(re.fullmatch(r"[a-f0-9]{40}", decision.get("head", ""))) and isinstance(decision.get("evidence_digests"), dict) and set(decision["evidence_digests"]) == keys, "invalid acceptance decision")
            judgement = decision.get("judgement")
            require(isinstance(judgement, dict), "invalid acceptance judgement")
            for kind in ("visual", "behavioral"):
                verdict = judgement.get(kind)
                require(isinstance(verdict, dict) and verdict.get("verdict") == "pass" and isinstance(verdict.get("reason"), str) and bool(verdict["reason"].strip()), f"invalid {kind} judgement")
    return record


def load(task, optional=False):
    path = path_for(task)
    if optional and not os.path.lexists(path):
        return None
    return validate(json.loads(safe_file(path).read_text()), task)


def save(record):
    validate(record, record["id"])
    target = path_for(record["id"])
    if os.path.lexists(target):
        safe_file(target)
    fd, tmp = tempfile.mkstemp(prefix=".stage-", dir=STATE)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(record, stream, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, target)
        directory = os.open(STATE, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def transition(record, stage, proof):
    proof = dict(proof, fix=record["id"])
    if stage in record["evidence"]:
        require(record["evidence"][stage] == proof, "retry evidence differs; rebuild before replacing it")
        return
    require(STAGES.index(stage) == STAGES.index(record["stage"]) + 1 or (stage == "pr_open" and record["stage"] in ("building", "captures_ready") and record.get("early_pr") is True), f"cannot enter {stage} from {record['stage']}")
    record["stage"] = stage
    record["entered_at"] = int(time.time())
    record["evidence"][stage] = proof
    record["events"].append({"stage": stage, "at": record["entered_at"], "evidence": proof})
    record["notified"] = ""
    save(record)


def valid_url(record, url):
    return bool(re.fullmatch(r"https://github\.com/" + re.escape(record["repo"]) + r"/pull/[1-9][0-9]*", url))


def forge_json(record, endpoint, projection):
    # gh-axi emits TOON, not gh's --json output. Select one base64-encoded
    # JSON body through its supported API interface; reject truncation rather
    # than interpreting a partial or differently shaped response.
    output = run(["gh-axi", "api", endpoint, "--jq", projection + "|tojson|@base64"], record["worktree"])
    require(re.search(r"^  truncated: false$", output, re.M), "forge API response truncated or unreadable")
    bodies = re.findall(r'^  body: "?([A-Za-z0-9+/=]+)"?$', output, re.M)
    require(len(bodies) == 1, "forge API response has no encoded JSON body")
    return json.loads(base64.b64decode(bodies[0], validate=True))


PR_FIELDS = "{url:.html_url,head:.head.sha,base:.base.ref,branch:.head.ref,state,repo:.base.repo.full_name,head_repo:.head.repo.full_name}"


def matching_prs(record, base):
    query = urlencode(dict(state="open", head=record["repo"].split("/")[0] + ":" + record["branch"], base=base, per_page=100))
    result = forge_json(record, f"/repos/{record['repo']}/pulls?{query}", "[.[]|" + PR_FIELDS + "]")
    require(isinstance(result, list), "forge PR list is unreadable")
    require(len(result) <= 1, "multiple PRs match enrolled branch")
    return result


def digest(path):
    result = hashlib.sha256()
    with safe_file(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def requirement(record, key):
    for entry in record["requirements"]["requirements"]:
        if entry["id"] == key:
            return entry
    raise Refused(f"unknown requirement {key}")


def receipt_payload(receipt):
    fields = ("device_id", "run_id", "artifact_sha256", "revision", "role")
    require(all(isinstance(receipt.get(k), str) and receipt[k] for k in fields), "device receipt missing provenance")
    return json.dumps({k: receipt[k] for k in fields}, sort_keys=True, separators=(",", ":")).encode()


def verify_device_receipt(receipt, item, role):
    require(isinstance(receipt, dict) and set(receipt) == {"device_id", "run_id", "artifact_sha256", "revision", "role", "signature"}, "device receipt missing provenance")
    require(receipt["artifact_sha256"] == item["digest"] and receipt["revision"] == item["revision"] and receipt["role"] == role, "device receipt artifact/revision/role mismatch")
    key = Path(os.environ.get("FM_HOME", str(ROOT))) / "config" / "fix-device-receipt.pub"
    require(key.is_file() and not key.is_symlink(), "trusted device receipt key unavailable")
    with tempfile.TemporaryDirectory() as directory:
        payload = Path(directory) / "payload"
        signature = Path(directory) / "signature"
        payload.write_bytes(receipt_payload(receipt))
        signature.write_bytes(base64.b64decode(receipt["signature"], validate=True))
        result = subprocess.run(["openssl", "pkeyutl", "-verify", "-pubin", "-inkey", str(key), "-rawin", "-in", str(payload), "-sigfile", str(signature)], capture_output=True)
        require(result.returncode == 0, "device receipt signature not trusted")


def verify_item(record, entry, item, current):
    key = entry["id"]
    path = Path(item["path"])
    require(path.is_relative_to(Path(record["worktree"])) and path.exists(), f"requirement {key}: artifact missing")
    require(digest(path) == item["digest"], f"requirement {key}: artifact digest changed")
    require(subprocess.run(["git", "-C", record["worktree"], "cat-file", "-e", item["revision"] + "^{commit}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0, f"requirement {key}: revision is not a commit")
    if entry["role"] == "after" or entry["kind"] == "test":
        require(item["revision"] == current, f"requirement {key}: artifact revision differs from reported head")
    receipt = item.get("receipt")
    if entry["kind"] == "physical-device":
        require(receipt is not None, f"requirement {key}: authoritative device receipt missing")
        verify_device_receipt(receipt, item, entry["role"])
    if entry["kind"] == "test":
        require(isinstance(receipt, dict) and receipt.get("head") == current and receipt.get("artifact_sha256") == item["digest"] and receipt.get("result") == "pass" and bool(receipt.get("test")), f"requirement {key}: test receipt does not name reported head")


def accepted_metadata(record):
    if "requirements" not in record:
        return "legacy"
    decision = record.get("acceptance")
    if not isinstance(decision, dict):
        return "pending"
    if decision.get("evidence_digests") != {k: v["digest"] for k, v in record["acceptance_evidence"].items()}:
        return "pending"
    approval = record.get("capture_approval")
    if not isinstance(approval, dict) or approval.get("head") != decision.get("head") or approval.get("evidence_digests") != decision["evidence_digests"]:
        return "pending"
    pr = record["evidence"].get("pr_open")
    if pr and pr["head"] != decision.get("head"):
        return "pending"
    return "ready"


def approved(record, url=None, expected_head=None):
    require(record["stage"] in ("approved", "pr_open", "merged") or record.get("early_pr") is True, f"fix {record['id']} requires approval before PR")
    current = head(record)
    if "approved" in record["evidence"]:
        proof = record["evidence"]["approved"]
        require(proof["head"] == current, "approved head changed; rebuild and recapture")
        capture = record["evidence"]["captures_ready"]
        require(digest(Path(capture["path"])) == capture["digest"], "approved capture changed; rebuild and recapture")
    else:
        require(record.get("early_pr") is True, f"fix {record['id']} requires approval before PR")
        require(isinstance(record.get("focused_checks"), dict) and record["focused_checks"]["head"] == current, "focused checks missing or stale before early PR")
    if expected_head:
        require(expected_head == current, "forge head differs from approved head" if "approved" in record["evidence"] else "forge head differs from enrolled head")
    if url:
        require(valid_url(record, url), "PR belongs to another repository")
        if "pr_open" in record["evidence"]:
            require(record["evidence"]["pr_open"]["url"] == url, "PR differs from enrolled fix")
    return current


def token(record):
    return f"{len(record['events'])}-{record['stage']}-{record['entered_at']}"


def all_records():
    return [load(path.stem) for path in sorted(STATE.glob("*.stage"))]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["start", "capture", "approve", "pr", "rebuild", "guard-pr", "record-pr", "guard-merge", "merged", "rows", "stale", "notified", "validate", "evidence", "approve-evidence", "focused-checks", "ready", "ready-state", "guard-ready"])
    parser.add_argument("id", nargs="?")
    parser.add_argument("args", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command
    if command == "ready-state":
        record = load(slug(args.id or ""), optional=True)
        print("unenrolled" if record is None else accepted_metadata(record))
        return
    if command in ("rows", "stale", "validate"):
        records = all_records()
        if command == "validate":
            print(json.dumps({"records": len(records), "events": sum(len(r["events"]) for r in records)}))
        elif command == "rows":
            print(json.dumps([dict(id=r["id"], repo=r["repo"], stage=r["stage"], entered_at=r["entered_at"], capture_path=r["evidence"].get("captures_ready", {}).get("path"), pr_url=r["evidence"].get("pr_open", {}).get("url")) for r in records]))
        else:
            for record in records:
                if record["stage"] != "merged" and int(time.time()) - record["entered_at"] >= record["limits"][record["stage"]] and record.get("notified") != token(record):
                    print(f"{record['id']}\t{token(record)}\tfix stage stale: {record['id']} {record['stage']} (since {record['entered_at']})")
        return
    task = slug(args.id or "")
    with locked(task, blocking=(command != "notified")):
        record = load(task, optional=True)
        if command in ("guard-pr", "record-pr", "guard-merge", "merged") and record is None:
            return
        opts = args.args
        if command == "start":
            sub = argparse.ArgumentParser()
            sub.add_argument("--repo", required=True)
            sub.add_argument("--stale-after", type=int)
            sub.add_argument("--requirements-file")
            sub.add_argument("--early-pr", action="store_true")
            opt = sub.parse_args(opts)
            require(re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", opt.repo), "invalid repository")
            require(opt.stale_after is None or opt.stale_after > 0, "invalid stale limit")
            require(not opt.early_pr or opt.requirements_file, "early PR requires acceptance requirements")
            requirements = json.loads(safe_file(Path(opt.requirements_file)).read_text()) if opt.requirements_file else None
            meta = metadata(task)
            branch = git(meta["worktree"], "branch", "--show-current")
            require(bool(branch), "enrollment requires a named branch")
            if record:
                identity(record)
                require(record["repo"] == opt.repo and (opt.stale_after is None or all(x == opt.stale_after for x in record["limits"].values())), "enrollment retry differs")
                if requirements is not None and "requirements" not in record:
                    require(record["stage"] != "merged" and not opt.early_pr, "cannot attach early PR requirements to existing journal")
                    record.update(requirements=requirements, early_pr=False, focused_checks=None, acceptance_evidence={}, capture_approval=None, acceptance=None)
                    save(record)
                else:
                    require(record.get("requirements") == requirements and record.get("early_pr", False) == opt.early_pr, "acceptance requirements retry differs")
            else:
                now = int(time.time())
                record = dict(schema=SCHEMA, id=task, **meta, repo=opt.repo, branch=branch, stage="building", entered_at=now, limits={s: opt.stale_after or v for s, v in LIMITS.items()}, evidence={}, events=[dict(stage="building", at=now, evidence={})], notified="")
                if requirements is not None:
                    record.update(requirements=requirements, early_pr=opt.early_pr, focused_checks=None, acceptance_evidence={}, capture_approval=None, acceptance=None)
                save(record)
        else:
            require(record is not None, "fix is not enrolled")
            if command == "focused-checks":
                require(record.get("early_pr") is True, "fix has no early PR allowance")
                require(len(opts) == 2 and opts[0] == "--receipt", "focused checks require --receipt")
                receipt = json.loads(safe_file(Path(opts[1])).read_text())
                require(isinstance(receipt, dict) and receipt.get("head") == head(record) and receipt.get("result") == "pass" and isinstance(receipt.get("test"), str) and bool(receipt["test"]), "focused checks receipt missing or stale")
                if record["focused_checks"] != receipt:
                    record["focused_checks"] = receipt
                    save(record)
            elif command == "evidence":
                require("requirements" in record, "fix has no acceptance requirements")
                sub = argparse.ArgumentParser()
                sub.add_argument("--requirement", required=True)
                sub.add_argument("--artifact", required=True)
                sub.add_argument("--revision", required=True)
                sub.add_argument("--receipt")
                opt = sub.parse_args(opts)
                entry = requirement(record, opt.requirement)
                require(re.fullmatch(r"[a-f0-9]{40}", opt.revision), f"requirement {opt.requirement}: invalid revision")
                path = Path(opt.artifact)
                if not path.is_absolute():
                    path = Path(record["worktree"]) / path
                require(not path.is_symlink(), f"requirement {opt.requirement}: unsafe artifact")
                path = path.resolve()
                require(path.is_relative_to(Path(record["worktree"])) and safe_file(path).stat().st_size > 0, f"requirement {opt.requirement}: artifact missing or empty")
                item = dict(path=str(path), digest=digest(path), revision=opt.revision)
                if opt.receipt:
                    item["receipt"] = json.loads(safe_file(Path(opt.receipt)).read_text())
                verify_item(record, entry, item, head(record))
                previous = record["acceptance_evidence"].get(opt.requirement)
                if previous != item:
                    record["acceptance_evidence"][opt.requirement] = item
                    record["capture_approval"] = None
                    record["acceptance"] = None
                    save(record)
            elif command == "approve-evidence":
                require("requirements" in record, "fix has no acceptance requirements")
                require(len(opts) == 2 and opts[0] == "--decision-file", "approval requires --decision-file")
                current = head(record)
                for entry in record["requirements"]["requirements"]:
                    key = entry["id"]
                    require(key in record["acceptance_evidence"], f"requirement {key}: evidence missing before approval")
                    verify_item(record, entry, record["acceptance_evidence"][key], current)
                decision = safe_file(Path(opts[1])).read_text().strip()
                require(bool(decision), "empty capture approval decision")
                approval = dict(head=current, decision=decision, evidence_digests={k: v["digest"] for k, v in record["acceptance_evidence"].items()})
                if record["capture_approval"] != approval:
                    record["capture_approval"] = approval
                    record["acceptance"] = None
                    save(record)
            elif command == "ready":
                require("requirements" in record, "fix has no acceptance requirements")
                sub = argparse.ArgumentParser()
                sub.add_argument("--head", required=True)
                sub.add_argument("--judgement-file", required=True)
                opt = sub.parse_args(opts)
                current = head(record)
                require(current == opt.head, "reported head differs from worktree head")
                for entry in record["requirements"]["requirements"]:
                    key = entry["id"]
                    require(key in record["acceptance_evidence"], f"requirement {key}: evidence missing")
                    verify_item(record, entry, record["acceptance_evidence"][key], current)
                approval = record.get("capture_approval")
                require(isinstance(approval, dict) and approval["head"] == current and approval["evidence_digests"] == {k: v["digest"] for k, v in record["acceptance_evidence"].items()}, "capture approval missing or stale")
                judgement = json.loads(safe_file(Path(opt.judgement_file)).read_text())
                for kind in ("visual", "behavioral"):
                    require(isinstance(judgement.get(kind), dict) and judgement[kind].get("verdict") == "pass" and isinstance(judgement[kind].get("reason"), str) and bool(judgement[kind]["reason"].strip()), f"{kind} judgement unresolved")
                decision = dict(head=current, judgement=judgement, evidence_digests={k: v["digest"] for k, v in record["acceptance_evidence"].items()})
                if record["acceptance"] != decision:
                    record["acceptance"] = decision
                    save(record)
            elif command == "guard-ready":
                require("requirements" in record, "fix has no acceptance requirements")
                require(len(opts) <= 1, "guard-ready accepts [HEAD]")
                require(accepted_metadata(record) == "ready", "acceptance evidence pending")
                current = head(record)
                require(record["acceptance"]["head"] == current and (not opts or opts[0] == current), "acceptance judgement head changed")
                require(isinstance(record.get("capture_approval"), dict) and record["capture_approval"]["head"] == current, "capture approval head changed")
                for entry in record["requirements"]["requirements"]:
                    verify_item(record, entry, record["acceptance_evidence"][entry["id"]], current)
            if command == "rebuild":
                identity(record)
                require(record["stage"] != "merged", "merged fix cannot rebuild")
                if record["stage"] != "building":
                    record.update(stage="building", entered_at=int(time.time()), evidence={}, notified="")
                    if "requirements" in record:
                        record["acceptance"] = None
                        record["capture_approval"] = None
                        record["focused_checks"] = None
                    record["events"].append(dict(stage="building", at=record["entered_at"], evidence={}))
                    save(record)
            elif command == "capture":
                require(len(opts) >= 3 and opts[1] == "--", "capture requires PATH -- PRODUCER ARGS")
                current = head(record)
                artifact = Path(opts[0])
                if not artifact.is_absolute():
                    artifact = Path(record["worktree"]) / artifact
                require(not artifact.is_symlink(), "unsafe capture path")
                artifact = artifact.resolve()
                require(Path(record["worktree"]) in artifact.parents, "capture must be inside enrolled worktree")
                if "captures_ready" not in record["evidence"]:
                    require(record["stage"] == "building", "capture out of order")
                    # An old artifact must not let a successful no-op producer
                    # claim it created fresh evidence. Move/remove it explicitly.
                    require(not artifact.exists(), "capture destination exists; remove it or use a fresh path")
                    subprocess.run(opts[2:], cwd=record["worktree"], check=True)
                require(head(record) == current, "capture producer changed Git head")
                require(safe_file(artifact).stat().st_size > 0, "empty capture")
                transition(record, "captures_ready", dict(path=str(artifact), digest=digest(artifact), head=current))
            elif command == "approve":
                require(len(opts) == 2 and opts[0] == "--decision-file", "approval requires --decision-file")
                require(record["stage"] in ("captures_ready", "approved", "pr_open", "merged"), "approval requires captures")
                current = head(record)
                capture = record["evidence"]["captures_ready"]
                require(current == capture["head"] and digest(Path(capture["path"])) == capture["digest"], "capture changed before approval")
                decision = safe_file(Path(opts[1])).read_text().strip()
                require(bool(decision), "empty approval decision")
                transition(record, "approved", dict(decision=decision, capture_digest=capture["digest"], head=current))
            elif command == "pr":
                sub = argparse.ArgumentParser()
                sub.add_argument("--base", required=True)
                sub.add_argument("--title", required=True)
                sub.add_argument("--body-file", required=True)
                opt = sub.parse_args(opts)
                current = approved(record)
                wt = record["worktree"]
                matches = matching_prs(record, opt.base)
                if matches:
                    url = matches[0]["url"]
                else:
                    require("pr_open" not in record["evidence"], "recorded PR is no longer open")
                    output = run(["gh-axi", "pr", "create", "--repo", record["repo"], "--head", record["branch"], "--base", opt.base, "--title", opt.title, "--body-file", opt.body_file], wt)
                    urls = re.findall(r"^  url: (.+)$", output, re.M)
                    require(len(urls) == 1, "forge create response has no unique PR URL; retry to reconcile")
                    url = json.loads(urls[0]) if urls[0].startswith('"') else urls[0]
                    require(isinstance(url, str), "forge create response has no PR URL string")
                require(valid_url(record, url), "forge returned unexpected PR URL")
                live = forge_json(record, f"/repos/{record['repo']}/pulls/{url.rsplit('/', 1)[-1]}", PR_FIELDS)
                require(live["url"] == url and live["head"] == current and live["base"] == opt.base and live["branch"] == record["branch"] and live["state"] == "open" and live["repo"] == record["repo"] and live["head_repo"] == record["repo"], "PR does not match approved fix/base/head")
                transition(record, "pr_open", dict(url=url, head=current))
                print(url)
            elif command in ("guard-pr", "record-pr", "guard-merge"):
                require(len(opts) in (1, 2), "boundary requires URL [HEAD]")
                current = approved(record, opts[0], opts[1] if len(opts) == 2 else None)
                if command == "record-pr":
                    require(len(opts) == 2 and bool(opts[1]), "enrolled PR requires exact forge head")
                    transition(record, "pr_open", dict(url=opts[0], head=current))
                elif command == "guard-merge":
                    require(record["stage"] == "pr_open", "merge requires PR-open stage")
                    if "requirements" in record:
                        require(accepted_metadata(record) == "ready" and record["acceptance"]["head"] == current, "acceptance evidence pending or stale")
                        for entry in record["requirements"]["requirements"]:
                            verify_item(record, entry, record["acceptance_evidence"][entry["id"]], current)
            elif command == "merged":
                require(len(opts) == 1 and record["stage"] in ("pr_open", "merged"), "merged receipt requires PR-open stage")
                require(record["evidence"]["pr_open"]["url"] == opts[0], "merged receipt is for another PR")
                transition(record, "merged", dict(url=opts[0]))
            elif command == "notified":
                require(len(opts) == 1, "notified requires token")
                if token(record) == opts[0]:
                    record["notified"] = opts[0]
                    save(record)


if __name__ == "__main__":
    try:
        main()
    except BlockingIOError:
        # A producer still owns the journal. Its existing queued wake remains
        # durable and the next scanner retries acknowledgement without blocking.
        sys.exit(0)
    except (Refused, OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(f"fm-fix-stage: refused: {exc}", file=sys.stderr)
        sys.exit(1)
