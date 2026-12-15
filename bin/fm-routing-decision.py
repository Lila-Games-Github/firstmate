#!/usr/bin/env python3
"""Write and validate local dispatch decisions; no network or launcher access.

Usage: fm-routing-decision.py write --home HOME --task ID --brief FILE --config FILE --record FILE --result FILE [--evidence FILE]
       fm-routing-decision.py validate --home HOME --task ID --brief FILE --config FILE --record FILE --harness H [--model M] [--effort E] [--provider P]
       fm-routing-decision.py validate --home HOME --task ID --brief FILE --config FILE --record FILE --surface playbot --model M [--effort E]
The resolver owns record creation. The validator reads only local files and prints
"pass" or "refuse: <named reason>" (exit 0 or 1). It never changes the record.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
from datetime import datetime, timezone


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def profile(raw):
    if not isinstance(raw, dict):
        return None
    return {key: raw[key] for key in ("surface", "harness", "model", "effort", "provider") if key in raw and raw[key] is not None}


def refuse(reason):
    print(f"refuse: {reason}")
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("write", "validate"):
        p = sub.add_parser(command)
        for key in ("home", "task", "brief", "config", "record"):
            p.add_argument(f"--{key}", required=True)
        if command == "write":
            p.add_argument("--result", required=True)
            p.add_argument("--evidence")
        else:
            for key in ("harness", "surface", "model", "effort", "provider"):
                p.add_argument(f"--{key}")
    args = parser.parse_args()
    try:
        home = str(Path(args.home).resolve(strict=True))
        config = json.loads(Path(args.config).read_text())
        if args.command == "write":
            result = json.loads(Path(args.result).read_text())
            evidence = json.loads(Path(args.evidence).read_text()) if args.evidence else {}
            chosen = result.get("chosen") or {}
            requested = profile(chosen.get("profile"))
            if requested and chosen.get("provider"):
                requested["provider"] = chosen["provider"]
            record = {
                "schema": 1,
                "home": home,
                "task_id": args.task,
                "brief_sha256": digest(args.brief),
                "config_sha256": digest(args.config),
                "status": result["status"],
                "matched_rule_id": result.get("rule"),
                "selected_rule_id": result.get("routing_rule"),
                "selection_reason": result.get("selection_reason") or result.get("reason") or result.get("note") or "no selection",
                "selected_profile": requested,
                "requested_profile": requested,
                "observed_profile": None,
                "capability_evidence": {
                    "source": evidence.get("source"),
                    "author_family": evidence.get("author_family"),
                    "capabilities": evidence.get("capabilities", {}),
                },
                "decided_at": datetime.now(timezone.utc).isoformat(),
            }
            target = Path(args.record)
            target.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile("w", dir=target.parent, prefix=f".{target.name}.", delete=False) as stream:
                json.dump(record, stream, separators=(",", ":"), sort_keys=True)
                stream.write("\n")
                stream.flush()
                os.fsync(stream.fileno())
                temp = stream.name
            os.replace(temp, target)
            return 0
        record = json.loads(Path(args.record).read_text())
        if record.get("schema") != 1:
            return refuse("unknown schema")
        if record.get("home") != home or record.get("task_id") != args.task:
            return refuse("identity mismatch")
        if record.get("brief_sha256") != digest(args.brief):
            return refuse("stale brief")
        if record.get("config_sha256") != digest(args.config):
            return refuse("stale config")
        rules = config.get("rules", [])
        rule_id = record.get("matched_rule_id")
        rule = next((r for r in rules if r.get("id") == rule_id), None)
        if rule_id != "default" and rule is None:
            return refuse("unknown rule id")
        if record.get("status") != "clear" or not record.get("selected_profile"):
            return refuse("decision not clear")
        proposed = profile({key: getattr(args, key) for key in ("surface", "harness", "model", "effort", "provider")})
        selected = record["selected_profile"]
        # A caller may omit axes that the configured profile leaves to the harness.
        if proposed != selected:
            return refuse("profile differs from decision")
        selected_rule_id = record.get("selected_rule_id")
        if selected_rule_id not in (rule_id, "default"):
            return refuse("selected rule id mismatch")
        configured = rule.get("use") if selected_rule_id != "default" and rule else config.get("default")
        profiles = configured if isinstance(configured, list) else [configured]
        if not any(profile(p) == profile(selected) or all(p.get(k) == v for k, v in selected.items() if k != "provider") for p in profiles if isinstance(p, dict)):
            return refuse("profile absent from rule")
        constraints = rule.get("constraints", {}) if rule else {}
        family = selected.get("provider")
        if constraints.get("allowed_reviewer_families") and family not in constraints["allowed_reviewer_families"]:
            return refuse("reviewer family outside allowed_reviewer_families")
        evidence = record.get("capability_evidence") or {}
        if constraints.get("different_from_author"):
            if not evidence.get("author_family"):
                return refuse("author family evidence missing")
            if family == evidence["author_family"]:
                return refuse("reviewer family matches author family")
        for capability in constraints.get("required_capabilities", []):
            if evidence.get("capabilities", {}).get(capability) is not True:
                return refuse(f"required capability evidence missing: {capability}")
        print("pass")
        return 0
    except (OSError, ValueError, KeyError, TypeError) as exc:
        return refuse(f"invalid local input: {exc}")


if __name__ == "__main__":
    sys.exit(main())
