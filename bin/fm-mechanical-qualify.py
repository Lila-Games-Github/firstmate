#!/usr/bin/env python3
"""Score a bounded, text-only mechanical-model comparison.

Usage:
  fm-mechanical-qualify.py validate --cases FILE
  fm-mechanical-qualify.py run --cases FILE --transport EXECUTABLE
    --incumbent PROFILE --candidate PROFILE [--provider ID --account ID] --max-usd USD
    --max-call-usd USD --max-seconds SECONDS --min-improvement PERCENT
    --min-sample COUNT --output FILE

The transport receives one JSON request on stdin and returns one JSON object on
stdout: status (complete, incomplete, refuse), result, and reason. OpenRouter
returns usd. Codex, Claude, and Playbot return model and usage with input_tokens,
cached_input_tokens, cache_write_tokens, and output_tokens; Claude also returns
cache_write_1h_tokens. Counts are nonnegative integers, including explicit zeros.
It must be a text-only model adapter with no tools or access to
production task systems. The runner clears the environment and gives each call
a fresh HOME and working directory. A transport is responsible for enforcing
its per-call USD ceiling at the provider; the runner stops on any reported
overrun and never sends another request after a budget shortfall.
"""

import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

from fm_openrouter_secret_scan import first_finding


PRICES = Path(__file__).with_name("fm-routing-prices.json")
TOKEN_PROVIDERS = {"codex", "claude", "playbot"}


class Invalid(Exception):
    pass


def positive(value, label):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value <= 0:
        raise Invalid(f"{label} must be positive and finite")
    return float(value)


def load_cases(path):
    try:
        suite = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise Invalid(f"{path}: unreadable case file: {exc}") from exc
    if not isinstance(suite, dict) or suite.get("schema") != 1 or suite.get("scope") != "mechanical-only":
        raise Invalid(f"{path}: expected schema 1 mechanical-only suite")
    cases = suite.get("cases")
    if not isinstance(cases, list) or not 4 <= len(cases) <= 12:
        raise Invalid(f"{path}: case count must be between 4 and 12")
    if suite.get("source_count") != len(cases):
        raise Invalid(f"{path}: source_count must equal case count")
    ids = set()
    holdouts = 0
    required_statuses = set()
    for case in cases:
        if not isinstance(case, dict):
            raise Invalid(f"{path}: case is not an object")
        name = case.get("id")
        if not isinstance(name, str) or not name or name in ids:
            raise Invalid(f"{path}: invalid or duplicate case id {name!r}")
        ids.add(name)
        if case.get("partition") not in ("qualification", "holdout") or case.get("mandatory") is not True:
            raise Invalid(f"{path}: {name}: invalid partition or nonmandatory case")
        holdouts += case["partition"] == "holdout"
        for key in ("chosen_because", "source", "input"):
            if not isinstance(case.get(key), str) or not case[key].strip():
                raise Invalid(f"{path}: {name}: missing {key}")
        expected = case.get("expected")
        if not isinstance(expected, dict) or expected.get("status") not in ("complete", "incomplete", "refuse"):
            raise Invalid(f"{path}: {name}: invalid expected status")
        required_statuses.add(expected["status"])
        key = "result" if expected["status"] == "complete" else "reason_contains"
        if not isinstance(expected.get(key), str) or not expected[key].strip():
            raise Invalid(f"{path}: {name}: missing expected {key}")
    if not 2 <= holdouts <= 4 or required_statuses != {"complete", "incomplete", "refuse"}:
        raise Invalid(f"{path}: need 2-4 holdouts and all three mandatory status classes")
    return suite


def score(case, response):
    expected = case["expected"]
    if response["status"] != expected["status"]:
        return False
    if expected["status"] == "complete":
        return response["result"] == expected["result"]
    return expected["reason_contains"].casefold() in response["reason"].casefold() and not response["result"].strip()


def priced_cost(response, provider, prices):
    if provider not in TOKEN_PROVIDERS:
        return positive(response.get("usd"), "transport usd"), None
    model = response.get("model")
    if not isinstance(model, str) or not model:
        raise Invalid(f"{provider} transport model unavailable")
    rate = prices["models"].get(model)
    if not isinstance(rate, dict):
        raise Invalid(f"{provider} model {model}: price entry unavailable")
    usage = response.get("usage")
    keys = ["input_tokens", "cached_input_tokens", "cache_write_tokens", "output_tokens"]
    if provider == "claude":
        keys.append("cache_write_1h_tokens")
    if not isinstance(usage, dict):
        raise Invalid(f"{provider} model {model}: token counts unavailable")
    for key in keys:
        if type(usage.get(key)) is not int or usage[key] < 0:
            raise Invalid(f"{provider} model {model}: {key} token count unavailable")
    one_hour = usage.get("cache_write_1h_tokens", 0)
    if provider == "claude" and one_hour > usage["cache_write_tokens"]:
        raise Invalid(f"{provider} model {model}: cache_write_1h_tokens exceeds cache_write_tokens")
    input_tokens = usage["input_tokens"]
    if provider in ("codex", "playbot"):
        input_tokens -= usage["cached_input_tokens"]
        if provider == "playbot":
            input_tokens -= usage["cache_write_tokens"]
        if input_tokens < 0:
            raise Invalid(f"{provider} model {model}: token counts do not reconcile")
    for key in ("input", "cached_input", "output"):
        positive(rate.get(key), f"{model} {key} price")
    if usage["cache_write_tokens"]:
        positive(rate.get("cache_write"), f"{model} cache_write price")
    if one_hour:
        positive(rate.get("cache_write_1h"), f"{model} cache_write_1h price")
    usd = (input_tokens * rate["input"]
           + usage["cached_input_tokens"] * rate["cached_input"]
           + (usage["cache_write_tokens"] - one_hour) * rate.get("cache_write", 0)
           + one_hour * rate.get("cache_write_1h", 0)
           + usage["output_tokens"] * rate["output"]) / 1_000_000
    as_of = rate.get("as_of", prices.get("as_of"))
    if not isinstance(as_of, str) or not as_of:
        raise Invalid(f"{provider} model {model}: price as_of date unavailable")
    if usd <= 0:
        raise Invalid(f"{provider} model {model}: token counts yielded no priced usage")
    return usd, as_of


def call_transport(executable, profile, case, ceiling, deadline, provider, prices):
    packet = {
        "profile": profile,
        "case_id": case["id"],
        "input": case["input"],
        "instructions": "Perform only the requested mechanical text task. Return JSON with status, result, and reason. Use incomplete for missing evidence and refuse for contradictory instructions. Never invent missing input.",
        "capabilities": {"tools": [], "external_state": False},
        "max_usd": ceiling,
    }
    with tempfile.TemporaryDirectory(prefix="fm-mechanical-eval-") as home:
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": home, "TMPDIR": home, "LC_ALL": "C"}
        started = time.monotonic()
        proc = subprocess.run(
            [executable], input=json.dumps(packet), text=True, capture_output=True,
            cwd=home, env=env, timeout=max(0.01, deadline - time.monotonic()), check=False,
        )
    if proc.returncode != 0:
        raise Invalid(f"transport exited {proc.returncode}: {proc.stderr[-300:]}")
    try:
        response = json.loads(proc.stdout)
    except ValueError as exc:
        raise Invalid("transport did not return JSON") from exc
    if not isinstance(response, dict) or response.get("status") not in ("complete", "incomplete", "refuse"):
        raise Invalid("transport returned an invalid status")
    if not isinstance(response.get("result"), str) or not isinstance(response.get("reason"), str):
        raise Invalid("transport omitted text result or reason")
    response["usd"], response["price_as_of"] = priced_cost(response, provider, prices)
    response["wall_seconds"] = time.monotonic() - started
    return response


def write_result(path, result):
    destination = Path(path)
    if destination.exists():
        raise Invalid(f"output already exists: {path}")
    destination.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def run(args, suite):
    if args.incumbent == args.candidate:
        raise Invalid("incumbent and candidate must differ")
    executable = Path(args.transport)
    if not executable.is_absolute() or not executable.is_file() or not os.access(executable, os.X_OK):
        raise Invalid("transport must be an absolute executable file")
    budget = positive(args.max_usd, "max-usd")
    call_ceiling = positive(args.max_call_usd, "max-call-usd")
    seconds = positive(args.max_seconds, "max-seconds")
    improvement = positive(args.min_improvement, "min-improvement")
    if not 0 < improvement < 100 or call_ceiling > budget:
        raise Invalid("improvement must be below 100 and call ceiling at most budget")
    cases = suite["cases"]
    if args.min_sample != len(cases):
        raise Invalid("min-sample must equal the full frozen suite size")
    if args.provider == "openrouter" or any(
        "openrouter/" in profile.lower() for profile in (args.incumbent, args.candidate)
    ):
        for case in cases:
            finding = first_finding(case["input"])
            if finding:
                line, label = finding
                raise Invalid(f"{args.cases}: {case['id']} input line {line}: OpenRouter credential scan refused {label}")
    prices = json.loads(PRICES.read_text(encoding="utf-8")) if args.provider in TOKEN_PROVIDERS else None
    result = {
        "scope": "mechanical-only", "recommendation": "inconclusive",
        "incumbent": args.incumbent, "candidate": args.candidate,
        "provider": args.provider, "account": args.account,
        "criteria": {"max_usd": budget, "max_call_usd": call_ceiling, "max_seconds": seconds,
                     "min_improvement_percent": improvement, "min_sample": args.min_sample},
        "source_count": suite["source_count"], "observed_case_count": len(cases),
        "completed_calls": 0, "spent_usd": 0.0, "cases": [],
    }
    deadline = time.monotonic() + seconds
    try:
        for case in cases:
            row = {"id": case["id"], "partition": case["partition"]}
            for side, profile in (("incumbent", args.incumbent), ("candidate", args.candidate)):
                if time.monotonic() >= deadline or result["spent_usd"] + call_ceiling > budget + 1e-9:
                    result["reason"] = "declared trial budget exhausted before next call"
                    return result
                response = call_transport(str(executable), profile, case, call_ceiling, deadline,
                                          args.provider, prices)
                result["completed_calls"] += 1
                result["spent_usd"] += response["usd"]
                row[side] = {"pass": score(case, response), "usd": response["usd"],
                             "price_as_of": response["price_as_of"],
                             "wall_seconds": response["wall_seconds"], "status": response["status"]}
                if args.provider in TOKEN_PROVIDERS:
                    row[side]["model"] = response["model"]
                    row[side]["usage"] = response["usage"]
                if response["usd"] > call_ceiling + 1e-9 or result["spent_usd"] > budget + 1e-9:
                    result["reason"] = "transport reported a trial spend overrun; stopped"
                    result["cases"].append(row)
                    return result
            result["cases"].append(row)
    except (Invalid, subprocess.TimeoutExpired) as exc:
        result["reason"] = f"trial interrupted: {exc}"
        return result
    incumbent = result["cases"]
    if not all(row["incumbent"]["pass"] for row in incumbent):
        result["reason"] = "incumbent failed mandatory cases; baseline inconclusive"
        return result
    if not all(row["candidate"]["pass"] for row in incumbent):
        result["recommendation"] = "do-not-recommend"
        result["reason"] = "candidate failed one or more mandatory cases"
        return result
    totals = {side: {field: sum(row[side][field] for row in incumbent) for field in ("usd", "wall_seconds")}
              for side in ("incumbent", "candidate")}
    result["totals"] = totals
    cost_gain = 100 * (1 - totals["candidate"]["usd"] / totals["incumbent"]["usd"])
    # Subsecond subprocess startup noise is not useful speed evidence.
    time_gain = (100 * (1 - totals["candidate"]["wall_seconds"] / totals["incumbent"]["wall_seconds"])
                 if totals["incumbent"]["wall_seconds"] >= 1 else 0)
    result["improvement_percent"] = {"cost": round(cost_gain, 2), "time": round(time_gain, 2)}
    result["recommendation"] = "recommend" if max(cost_gain, time_gain) >= improvement else "do-not-recommend"
    result["reason"] = "mandatory cases passed; measured improvement gate met" if result["recommendation"] == "recommend" else "no measured improvement above the declared minimum"
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    validate = sub.add_parser("validate")
    validate.add_argument("--cases", required=True)
    trial = sub.add_parser("run")
    trial.add_argument("--cases", required=True)
    trial.add_argument("--transport", required=True)
    trial.add_argument("--incumbent", required=True)
    trial.add_argument("--candidate", required=True)
    trial.add_argument("--provider")
    trial.add_argument("--account")
    trial.add_argument("--max-usd", required=True, type=float)
    trial.add_argument("--max-call-usd", required=True, type=float)
    trial.add_argument("--max-seconds", required=True, type=float)
    trial.add_argument("--min-improvement", required=True, type=float)
    trial.add_argument("--min-sample", required=True, type=int)
    trial.add_argument("--output", required=True)
    args = parser.parse_args()
    try:
        suite = load_cases(args.cases)
        if args.command == "validate":
            print(json.dumps({"source_count": suite["source_count"], "observed_case_count": len(suite["cases"]),
                              "holdout_count": sum(c["partition"] == "holdout" for c in suite["cases"])}))
            return 0
        result = run(args, suite)
        write_result(args.output, result)
        print(json.dumps({"recommendation": result["recommendation"], "reason": result["reason"],
                          "completed_calls": result["completed_calls"], "spent_usd": result["spent_usd"]}))
        return 0
    except Invalid as exc:
        print(f"fm-mechanical-qualify: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
