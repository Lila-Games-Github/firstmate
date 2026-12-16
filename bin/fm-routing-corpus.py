#!/usr/bin/env python3
"""Validate labelled dispatch briefs through fm-dispatch-resolve.sh.

Usage: fm-routing-corpus.py --config FILE --corpus FILE [--live]
Offline mode replays recorded classifier answers with controlled curl and quota
transports in a fresh temporary home. --live alone permits real classification.
The corpus binds each label to the exact rule `when` wording by SHA-256; a rule
wording change requires fresh live evaluation and new recorded classifications.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
RESOLVER = ROOT / "bin/fm-dispatch-resolve.sh"


def fail(message):
    raise ValueError(message)


def digest(when):
    return hashlib.sha256(when.encode("utf-8")).hexdigest()


def load_inputs(config_path, corpus_path, live=False, record_live=False):
    config = json.loads(config_path.read_text())
    corpus = json.loads(corpus_path.read_text())
    rules = config.get("rules")
    cases = corpus.get("cases")
    if not isinstance(rules, list) or not isinstance(cases, list) or not cases:
        fail("config rules and nonempty corpus cases are required")
    by_id = {}
    for rule in rules:
        rule_id = rule.get("id")
        if not isinstance(rule_id, str) or not re.fullmatch(r"[a-z][a-z0-9_-]*", rule_id):
            fail("every rule needs a stable id (12A prerequisite)")
        if rule_id in by_id:
            fail(f"duplicate rule id: {rule_id}")
        by_id[rule_id] = rule
    seen = set()
    choices = set(by_id) | {"default"}
    for case in cases:
        case_id = case.get("id")
        if not isinstance(case_id, str) or not re.fullmatch(r"[a-z][a-z0-9_-]*", case_id) or case_id in seen:
            fail("case ids must be unique safe slugs")
        seen.add(case_id)
        expected = case.get("expected_rule")
        if expected not in choices:
            fail(f"{case_id}: unknown expected rule id: {expected}")
        if not isinstance(case.get("brief"), str) or not case["brief"].strip():
            fail(f"{case_id}: brief must be nonempty")
        if expected != "default" and case.get("when_sha256") != digest(by_id[expected]["when"]):
            if not live:
                fail(f"{case_id}: rule wording changed for {expected}; reclassify with --live")
            print(f"{case_id}: rule wording changed for {expected}; live result uses the existing human label", file=sys.stderr)
            if record_live:
                case["when_sha256"] = digest(by_id[expected]["when"])
        if case.get("expected_status") not in {"clear", "ambiguous", "escalate", "error"}:
            fail(f"{case_id}: expected_status is invalid")
        recorded = case.get("recorded")
        if not isinstance(recorded, dict) or recorded.get("choice") not in choices:
            fail(f"{case_id}: recorded choice is unknown")
        if not isinstance(recorded.get("confidence"), (int, float)) or not 0 <= recorded["confidence"] <= 1:
            fail(f"{case_id}: invalid recorded confidence")
        if set(recorded.get("probabilities", {})) != choices:
            fail(f"{case_id}: recorded probability keys differ from config rule IDs")
        if any(not isinstance(x, (int, float)) or x < 0 or x > 1 for x in recorded["probabilities"].values()):
            fail(f"{case_id}: invalid probability")
        if not 0.99 <= sum(recorded["probabilities"].values()) <= 1.01:
            fail(f"{case_id}: probabilities do not sum to one")
    return config, cases


def write_offline_transports(bin_dir, quota_path):
    curl = bin_dir / "curl"
    curl.write_text("""#!/usr/bin/env python3
import json, os, sys
args=sys.argv[1:]
output=args[args.index('-o')+1]
request=json.load(sys.stdin)
if not request.get('state',{}).get('task',{}).get('brief'):
    sys.exit(12)
with open(os.environ['FM_CORPUS_RESPONSE'], encoding='utf-8') as src:
    response=json.load(src)
with open(output,'w',encoding='utf-8') as dst:
    json.dump(response,dst)
sys.stdout.write('200')
""")
    curl.chmod(0o755)
    quota = bin_dir / "quota-axi"
    quota.write_text("#!/bin/sh\ncat \"$FM_CORPUS_QUOTA\"\n")
    quota.chmod(0o755)
    quota_path.write_text(json.dumps({
        "schemaVersion": 5, "generatedAt": "2030-01-01T00:00:00Z",
        "providers": [{"provider": provider, "state": {"status": "fresh"},
            "quotaSemantics": {"status": "known", "effectiveAvailability": [{
                "scope": "all_models", "status": "known", "effectivePercentRemaining": 80,
                "runway": {"status": "through_reset"}, "selection": {"spendPriority": priority}}]}}
            for provider, priority in (("claude", 0.5), ("codex", 0.6), ("openrouter", 0.4))]}))


def run_case(case, config_path, live, tmp_root, bin_dir, quota_path):
    home = tmp_root / case["id"]
    brief = home / "data" / "corpus" / "brief.md"
    rules = home / "config" / "crew-dispatch.json"
    brief.parent.mkdir(parents=True)
    rules.parent.mkdir(parents=True)
    brief.write_text(case["brief"])
    rules.write_bytes(config_path.read_bytes())
    env = os.environ.copy()
    env["FM_HOME"] = str(home)
    if not live:
        recorded = case["recorded"]
        response = {"model": "jev-corpus-recorded", "answers": {"rule": {"type": "choice", **recorded}},
                    "usage": {"input_tokens": 2589, "output_tokens": 60}}
        response_path = home / "response.json"
        response_path.write_text(json.dumps(response))
        env.update({"PATH": f"{bin_dir}:{env['PATH']}", "FM_CORPUS_RESPONSE": str(response_path),
                    "FM_CORPUS_QUOTA": str(quota_path), "TYPESAFE_API_KEY": "offline-fixture-key"})
    result = subprocess.run([str(RESOLVER), str(brief), "--project", "corpus"],
                            env=env, text=True, capture_output=True, check=False)
    if result.returncode:
        fail(f"{case['id']}: resolver exit {result.returncode}: {result.stderr.strip()}")
    status = re.search(r"^  status: (\S+)", result.stdout, re.M)
    rule = re.search(r"^  rule: (\S+)", result.stdout, re.M)
    profile = re.search(r"^  profile: (.+)$", result.stdout, re.M)
    if not status or not rule:
        fail(f"{case['id']}: resolver did not return a classification: {result.stdout.strip()}")
    confidence = re.search(r"^  rule: .*   confidence: ([0-9.]+)$", result.stdout, re.M)
    probabilities = re.search(r"^  probabilities: (.+)$", result.stdout, re.M)
    recorded = None
    if confidence and probabilities:
        recorded = {"choice": rule.group(1), "confidence": float(confidence.group(1)),
                    "probabilities": {key: float(value) for key, value in
                                      (item.split("=", 1) for item in probabilities.group(1).split())}}
    return status.group(1), rule.group(1), profile.group(1) if profile else None, recorded


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--corpus", required=True, type=Path)
    parser.add_argument("--live", action="store_true", help="explicitly allow paid live classifier requests")
    parser.add_argument("--record-live", type=Path, help="write actual live Choice answers to a new corpus file")
    args = parser.parse_args()
    if args.record_live and not args.live:
        fail("--record-live requires --live")
    if args.record_live and args.record_live.exists():
        fail(f"recording path already exists: {args.record_live}")
    _, cases = load_inputs(args.config, args.corpus, args.live, bool(args.record_live))
    if args.live:
        baseline = len(cases) * 2589
        print(f"LIVE COST BEFORE REQUESTS: {len(cases)} briefs x September median 2,589 = about {baseline:,} input tokens; twelve-rule wording and brief lengths may change actual cost. About {len(cases) * 60:,} output tokens at September median.", flush=True)
        if not os.getenv("TYPESAFE_API_KEY"):
            fail("live evaluation requires TYPESAFE_API_KEY in the process environment")
    correct = ambiguous = errors = 0
    with tempfile.TemporaryDirectory(prefix="fm-routing-corpus-") as dirname:
        tmp_root = Path(dirname)
        bin_dir = tmp_root / "bin"
        bin_dir.mkdir()
        quota_path = tmp_root / "quota.json"
        if not args.live:
            write_offline_transports(bin_dir, quota_path)
        for case in cases:
            status, rule, profile, recorded = run_case(case, args.config, args.live, tmp_root, bin_dir, quota_path)
            if args.record_live:
                if recorded is None:
                    fail(f"{case['id']}: live response lacks recorded Choice values")
                case["recorded"] = recorded
            correct += rule == case["expected_rule"]
            ambiguous += status == "ambiguous"
            errors += status == "error"
            if not args.live:
                if status != case["expected_status"]:
                    fail(f"{case['id']}: expected status {case['expected_status']}, observed {status}")
                if rule != case["recorded"]["choice"]:
                    fail(f"{case['id']}: recorded choice {case['recorded']['choice']}, observed {rule}")
                if status == "clear" and (not profile or f"{rule}" not in profile):
                    fail(f"{case['id']}: clear result lacks selected rule profile")
            print(f"{case['id']}: {status} expected={case['expected_rule']} observed={rule}")
    print(f"{'live observation' if args.live else 'fixture result'}: source_cases={len(cases)} observed_cases={len(cases)} accurate={correct} ambiguous={ambiguous} errors={errors}")
    if args.record_live:
        args.record_live.write_text(json.dumps({"schema": 1, "cases": cases}, indent=2, ensure_ascii=False) + "\n")
        print(f"recorded live Choice answers: {args.record_live}")
    if errors:
        return 1
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        sys.exit(2)
