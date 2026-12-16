#!/usr/bin/env python3
"""Review a completed mechanical trial or reconcile an adopted model.

Usage: fm-model-adopt.py review --home HOME --result TRIAL.json --rule RULE_ID
       fm-model-adopt.py event --home HOME --event EVENT.json

The private config/model-adoption.json is absent or disabled by default. Review
never starts a trial. Output is one JSON line for firstmate to relay once.
Event JSON has revision, kind (correctness, capability, evaluation-limit,
infrastructure, uncertain, reconciled), verified, and model_attributable fields.
"""

import argparse
import contextlib
import datetime as dt
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sys
import tempfile


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def read(path):
    return json.loads(path.read_text(encoding="utf-8"))


def stamp():
    return dt.datetime.now(dt.timezone.utc)


def valid_policy(policy):
    if policy.get("schema") != 1 or policy.get("enabled") is not True:
        return False
    scopes = policy.get("mechanical_profiles")
    eligible = policy.get("eligible")
    if not isinstance(scopes, list) or not scopes or not isinstance(eligible, list) or not eligible:
        raise ValueError("enabled policy needs mechanical_profiles and eligible accounts")
    for item in scopes:
        if not isinstance(item, dict) or set(item) != {"rule_id", "profile_index", "scope"} or item["scope"] != "mechanical-only" or not re.fullmatch(r"[a-z][a-z0-9_-]*", str(item["rule_id"])) or type(item["profile_index"]) is not int or item["profile_index"] < 0:
            raise ValueError("invalid authorized mechanical profile")
    for item in eligible:
        if not isinstance(item, dict) or set(item) != {"provider", "account"} or not all(isinstance(item[k], str) and item[k] for k in item):
            raise ValueError("invalid eligible provider/account")
    for key in ("max_evaluation_usd", "min_interval_days", "probation_days"):
        value = policy.get(key)
        if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0:
            raise ValueError(f"invalid {key}")
    return True


def write_atomic(path, value, expected=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    if expected is not None and digest(path.read_bytes()) != expected:
        raise ValueError("configuration changed concurrently")
    raw = (json.dumps(value, indent=2, sort_keys=True) + "\n").encode()
    mode = (path.stat().st_mode & 0o777) if path.exists() else 0o600
    fd, name = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as stream:
            stream.write(raw)
            stream.flush()
            os.fsync(stream.fileno())
        if expected is not None and digest(path.read_bytes()) != expected:
            raise ValueError("configuration changed concurrently")
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)
    return digest(raw)


@contextlib.contextmanager
def locked(home):
    directory = home / "data" / "model-adoption"
    directory.mkdir(parents=True, exist_ok=True)
    with (directory / "lock").open("a+b") as stream:
        fcntl.flock(stream, fcntl.LOCK_EX)
        yield directory


def emit(status, **fields):
    print(json.dumps({"status": status, **fields}, sort_keys=True))


def profile_at(config, rule_id, index):
    rules = config.get("rules", [])
    matches = [r for r in rules if isinstance(r, dict) and r.get("id") == rule_id]
    if len(matches) != 1:
        raise ValueError("stable rule id missing or duplicated")
    rule = matches[0]
    profiles = rule.get("use")
    profiles = profiles if isinstance(profiles, list) else [profiles]
    if index >= len(profiles) or not isinstance(profiles[index], dict):
        raise ValueError("authorized profile index missing")
    return rule, profiles, profiles[index]


def review(home, result_path, rule_id, directory):
    policy_path = home / "config" / "model-adoption.json"
    if not policy_path.is_file() or not valid_policy(read(policy_path)):
        emit("disabled")
        return
    policy = read(policy_path)
    result_raw = result_path.read_bytes()
    result = json.loads(result_raw)
    count = result.get("source_count")
    cases = result.get("cases")
    if result.get("scope") != "mechanical-only" or result.get("recommendation") not in ("recommend", "do-not-recommend") or type(count) is not int or count < 4 or result.get("observed_case_count") != count or result.get("completed_calls") != 2 * count or not isinstance(cases, list) or len(cases) != count or not result.get("candidate") or not result.get("incumbent"):
        raise ValueError("trial lacks complete mechanical qualification verdict")
    if any(not isinstance(row, dict) or not isinstance(row.get("incumbent"), dict) or row["incumbent"].get("pass") is not True or not isinstance(row.get("candidate"), dict) or type(row["candidate"].get("pass")) is not bool for row in cases):
        raise ValueError("trial lacks complete mandatory case evidence")
    candidate_passed = all(row["candidate"]["pass"] for row in cases)
    if candidate_passed != (result["recommendation"] == "recommend") and not (candidate_passed and result["recommendation"] == "do-not-recommend"):
        raise ValueError("trial verdict disagrees with mandatory case evidence")
    if result.get("spent_usd", math.inf) > policy["max_evaluation_usd"] or result.get("criteria", {}).get("max_usd", math.inf) > policy["max_evaluation_usd"]:
        raise ValueError("evaluation spend exceeds authorized limit")
    if {"provider": result.get("provider"), "account": result.get("account")} not in policy["eligible"]:
        raise ValueError("trial provider/account is not authorized")
    state_path = directory / "state.json"
    state = read(state_path) if state_path.exists() else {"schema": 1, "seen": {}, "quarantine": {}, "suspended": False}
    evidence = digest(result_raw)
    review_key = f"{rule_id}:{evidence}"
    if review_key in state["seen"]:
        emit("already-reviewed", previous=state["seen"][review_key])
        return
    now = stamp()
    if state.get("suspended"):
        emit("suspended", reason=state.get("suspend_reason"))
        return
    last = state.get("last_reviewed_at")
    if last and now - dt.datetime.fromisoformat(last) < dt.timedelta(days=policy["min_interval_days"]):
        emit("frequency-limit")
        return
    key = f"{result['provider']}/{result['account']}/{result['candidate']}"
    if result["recommendation"] == "do-not-recommend":
        state["quarantine"][key] = evidence
        state["last_reviewed_at"] = now.isoformat()
        state["seen"][review_key] = "rejected"
        write_atomic(state_path, state)
        emit("rejected", candidate=result["candidate"], evidence_sha256=evidence)
        return
    if key in state["quarantine"] and state["quarantine"][key] == evidence:
        emit("quarantined", candidate=result["candidate"])
        return
    config_path = home / "config" / "crew-dispatch.json"
    before_raw = config_path.read_bytes()
    config = json.loads(before_raw)
    scope = next((p for p in policy["mechanical_profiles"] if p["rule_id"] == rule_id), None)
    if scope is None:
        outcome = "recommendation"
        message = f"Model {result['candidate']} qualifies for review; owner approval required for rule {rule_id}."
    else:
        _, profiles, current = profile_at(config, rule_id, scope["profile_index"])
        if current.get("model") != result["incumbent"]:
            raise ValueError("trial incumbent differs from current authorized profile")
        if state.get("active"):
            emit("probation-active", revision=state["active"]["adopted_revision"])
            return
        previous = dict(current)
        current["model"] = result["candidate"]
        rule = next(r for r in config["rules"] if r.get("id") == rule_id)
        rule["use"] = profiles if isinstance(rule["use"], list) else profiles[0]
        revision = write_atomic(config_path, config, digest(before_raw))
        state["active"] = {"rule_id": rule_id, "profile_index": scope["profile_index"],
                           "previous_profile": previous, "adopted_profile": dict(current),
                           "adopted_revision": revision, "previous_revision": digest(before_raw),
                           "candidate_key": key, "evidence": evidence,
                           "probation_until": (now + dt.timedelta(days=policy["probation_days"])).isoformat()}
        outcome = "adopted"
        message = f"Qualified model {result['candidate']} adopted for mechanical rule {rule_id}; probation is active."
    state["last_reviewed_at"] = now.isoformat()
    state["seen"][review_key] = outcome
    write_atomic(state_path, state)
    emit(outcome, message=message, evidence_sha256=evidence,
         source_count=result["source_count"], observed_count=result["observed_case_count"])


def event(home, event_path, directory):
    state_path = directory / "state.json"
    if not state_path.exists():
        emit("no-adoption")
        return
    state = read(state_path)
    active = state.get("active")
    if not active and not state.get("suspended"):
        emit("no-adoption")
        return
    event = read(event_path)
    if event.get("kind") == "reconciled":
        if event.get("verified") is not True or not state.get("suspended"):
            raise ValueError("verified suspension reconciliation required")
        state["suspended"] = False
        state.pop("suspend_reason", None)
        if active and state.get("manual_change"):
            state.pop("active")
            state.pop("manual_change")
        write_atomic(state_path, state)
        emit("reconciled")
        return
    if not active:
        emit("no-adoption")
        return
    if event.get("revision") != active["adopted_revision"]:
        raise ValueError("event is not for active adopted revision")
    kind = event.get("kind")
    if kind not in ("correctness", "capability", "evaluation-limit", "infrastructure", "uncertain"):
        raise ValueError("unknown event kind")
    if stamp() > dt.datetime.fromisoformat(active["probation_until"]):
        state.pop("active")
        write_atomic(state_path, state)
        emit("probation-complete")
        return
    if kind in ("infrastructure", "uncertain") or event.get("verified") is not True or (kind == "correctness" and event.get("model_attributable") is not True):
        state["suspended"] = True
        state["suspend_reason"] = kind if kind in ("infrastructure", "uncertain") else "attribution unverified"
        write_atomic(state_path, state)
        emit("suspended", reason=state["suspend_reason"])
        return
    config_path = home / "config" / "crew-dispatch.json"
    raw = config_path.read_bytes()
    if digest(raw) != active["adopted_revision"]:
        state["suspended"] = True
        state["suspend_reason"] = "manual configuration revision"
        state["manual_change"] = True
        write_atomic(state_path, state)
        emit("manual-change-preserved")
        return
    config = json.loads(raw)
    rule, profiles, current = profile_at(config, active["rule_id"], active["profile_index"])
    if current != active["adopted_profile"]:
        raise ValueError("adopted profile changed")
    profiles[active["profile_index"]] = active["previous_profile"]
    rule["use"] = profiles if isinstance(rule["use"], list) else profiles[0]
    write_atomic(config_path, config, active["adopted_revision"])
    state["quarantine"][active["candidate_key"]] = active["evidence"]
    state.pop("active")
    write_atomic(state_path, state)
    emit("rolled-back", reason=kind, candidate=active["candidate_key"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("review", "event"):
        p = sub.add_parser(name)
        p.add_argument("--home", required=True)
        if name == "review":
            p.add_argument("--result", required=True)
            p.add_argument("--rule", required=True)
        else:
            p.add_argument("--event", required=True)
    args = parser.parse_args()
    try:
        home = Path(args.home).resolve(strict=True)
        with locked(home) as directory:
            if args.command == "review":
                review(home, Path(args.result), args.rule, directory)
            else:
                event(home, Path(args.event), directory)
        return 0
    except (OSError, ValueError, TypeError, KeyError, json.JSONDecodeError) as exc:
        print(f"fm-model-adopt: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
