#!/usr/bin/env python3
"""Write and validate local dispatch decisions; no network or launcher access.

Usage: fm-routing-decision.py write --home HOME --task ID --brief FILE --config FILE --record FILE --result FILE [--evidence FILE]
       fm-routing-decision.py validate --home HOME --task ID --brief FILE --config FILE --record FILE --harness H [--model M] [--effort E] [--provider P]
       fm-routing-decision.py validate --home HOME --task ID --brief FILE --config FILE --record FILE --surface playbot --model M [--effort E]
       fm-routing-decision.py launch --home HOME --task ID --brief FILE --config FILE --record FILE --harness H [--model M] [--effort E] [--provider P] [--routing-rule ID] [--override-category owner|fallback] [--override-reason TEXT] [--approval-reason TEXT]
       fm-routing-decision.py launch --home HOME --task ID --brief FILE --config FILE --record FILE --surface playbot --model M [--effort E] [--routing-rule ID] [--override-category owner|fallback] [--override-reason TEXT] [--approval-reason TEXT]
The resolver owns record creation. The validators read only local files and print
"pass" (validate), "pass: <outcome>" (launch), or "refuse: <named reason>".
They never change the record or contact external services.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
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


def launch(args, config, record):
    if not isinstance(config, dict) or not isinstance(record, dict):
        return refuse("invalid routing configuration or decision")
    rules = config.get("rules", [])
    if not isinstance(rules, list) or any(not isinstance(rule, dict) or not isinstance(rule.get("id"), str) or not isinstance(rule.get("when"), str) or "use" not in rule for rule in rules):
        return refuse("invalid routing configuration")
    ids = [rule["id"] for rule in rules]
    if len(ids) != len(set(ids)) or "default" in ids or any(re.fullmatch(r"[a-z][a-z0-9_-]*", item) is None for item in ids):
        return refuse("invalid routing configuration")
    for declaration in [item.get("use") for item in rules] + ([config["default"]] if "default" in config else []):
        candidates = declaration if isinstance(declaration, list) else [declaration]
        if not candidates or any(not isinstance(candidate, dict) or
                                 (candidate.get("surface") not in (None, "playbot")) or
                                 (candidate.get("surface") != "playbot" and (not isinstance(candidate.get("harness"), str) or not candidate["harness"])) or
                                 (candidate.get("surface") == "playbot" and ("harness" in candidate or not isinstance(candidate.get("model"), str) or not candidate["model"])) or
                                 any(key in candidate and (not isinstance(candidate[key], str) or not candidate[key]) for key in ("model", "effort", "provider"))
                                 for candidate in candidates):
            return refuse("invalid routing configuration")
    if any(rule.get("approval") not in (None, "captain") or not isinstance(rule.get("constraints", {}), dict) or
           any(key not in ("allowed_reviewer_families", "different_from_author", "required_capabilities") for key in rule.get("constraints", {})) or
           ("allowed_reviewer_families" in rule.get("constraints", {}) and (not isinstance(rule["constraints"]["allowed_reviewer_families"], list) or not rule["constraints"]["allowed_reviewer_families"] or any(not isinstance(value, str) or not value for value in rule["constraints"]["allowed_reviewer_families"]))) or
           ("required_capabilities" in rule.get("constraints", {}) and (not isinstance(rule["constraints"]["required_capabilities"], list) or any(not isinstance(value, str) or not value for value in rule["constraints"]["required_capabilities"]))) or
           ("different_from_author" in rule.get("constraints", {}) and not isinstance(rule["constraints"]["different_from_author"], bool))
           for rule in rules):
        return refuse("invalid routing configuration")
    if record.get("schema") != 1 or record.get("home") != str(Path(args.home).resolve(strict=True)) or record.get("task_id") != args.task:
        return refuse("decision identity mismatch")
    required = ("brief_sha256", "config_sha256", "status", "matched_rule_id", "selected_rule_id",
                "selection_reason", "selected_profile", "capability_evidence", "decided_at")
    if any(key not in record for key in required) or not isinstance(record["selection_reason"], str) or not record["selection_reason"] or not isinstance(record["decided_at"], str):
        return refuse("malformed decision record")
    if record.get("brief_sha256") != digest(args.brief) or record.get("config_sha256") != digest(args.config):
        return refuse("stale decision")
    status = record.get("status")
    if status not in ("clear", "off", "ambiguous", "escalate", "error"):
        return refuse("invalid decision status")
    if status != "clear" and record["selected_profile"] is not None:
        return refuse("malformed non-clear decision")
    rule_id = record.get("matched_rule_id")
    rule = next((item for item in rules if item["id"] == rule_id), None)
    if rule_id not in (None, "default") and rule is None:
        return refuse("unknown matched rule")
    if any(value and any(char in value for char in "\r\n\t") for value in (args.routing_rule, args.override_reason, args.approval_reason)):
        return refuse("routing arguments must be single-line values")
    if args.override_category and (args.override_category not in ("owner", "fallback") or not args.override_reason or not args.override_reason.strip()):
        return refuse("override needs a valid category and reason")
    if args.override_reason and not args.override_category:
        return refuse("override category missing")
    proposed = profile({key: getattr(args, key) for key in ("surface", "harness", "model", "effort", "provider")})
    if not proposed or ("surface" not in proposed and "harness" not in proposed):
        return refuse("launch profile missing")
    if status == "clear":
        selected = record.get("selected_profile")
        selected_rule = record.get("selected_rule_id")
        if not isinstance(selected, dict) or selected_rule not in (rule_id, "default"):
            return refuse("malformed clear decision")
        source = rule if selected_rule != "default" else None
        configured = source.get("use") if source else config.get("default")
        candidates = configured if isinstance(configured, list) else [configured]
        if not any(isinstance(candidate, dict) and all(candidate.get(key) == value for key, value in selected.items() if key != "provider") for candidate in candidates):
            return refuse("selected profile absent from rule")
        if args.routing_rule and args.routing_rule != selected_rule:
            return refuse("routing rule differs from decision")
        if proposed != selected:
            if args.override_category != "owner":
                return refuse("profile differs from decision")
            outcome = "owner-override"
        else:
            outcome = "clear-adhered"
    else:
        if args.routing_rule and args.routing_rule not in (*ids, "default", "manual"):
            return refuse("routing rule differs from decision")
        if args.override_category == "owner":
            outcome = "owner-override"
        else:
            outcome = "recorded-fallback"
    evidence = record.get("capability_evidence") or {}
    if not isinstance(evidence, dict) or not isinstance(evidence.get("capabilities", {}), dict):
        return refuse("invalid capability evidence")
    family = proposed.get("provider") or ("playbot" if proposed.get("surface") == "playbot" else None)
    selected_rule = next((item for item in rules if item["id"] == args.routing_rule), None)
    for gated_rule in (rule, selected_rule):
        if gated_rule is None:
            continue
        if gated_rule.get("approval") == "captain" and not (args.approval_reason and args.approval_reason.strip()):
            return refuse("captain approval required")
        constraints = gated_rule.get("constraints", {})
        if not isinstance(constraints, dict):
            return refuse("invalid rule constraints")
        if constraints.get("allowed_reviewer_families") and family not in constraints["allowed_reviewer_families"]:
            return refuse("reviewer family outside allowed_reviewer_families")
        if constraints.get("different_from_author") and evidence.get("author_family") and family == evidence["author_family"]:
            return refuse("reviewer family matches author family")
        for capability in constraints.get("required_capabilities", []):
            if evidence.get("capabilities", {}).get(capability) is not True:
                return refuse(f"required capability evidence missing: {capability}")
    print(f"pass: {outcome}")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for command in ("write", "validate", "launch"):
        p = sub.add_parser(command)
        for key in ("home", "task", "brief", "config", "record"):
            p.add_argument(f"--{key}", required=True)
        if command == "write":
            p.add_argument("--result", required=True)
            p.add_argument("--evidence")
        else:
            for key in ("harness", "surface", "model", "effort", "provider"):
                p.add_argument(f"--{key}")
            if command == "launch":
                for key in ("routing-rule", "override-category", "override-reason", "approval-reason"):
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
        if args.command == "launch":
            return launch(args, config, record)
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
