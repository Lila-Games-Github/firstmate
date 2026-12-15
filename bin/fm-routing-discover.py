#!/usr/bin/env python3
"""Weekly routing catalog discovery. Run after the weekly trigger, never inside its check.

Usage: FM_HOME=<isolated or live home> python3 bin/fm-routing-discover.py
Writes data/routing-discovery/report.json and, only for actionable findings,
 data/routing-discovery/note.txt. Snapshot files are last-good per tool.
CODEX_HOME and PLAYBOT_HARNESS_HOME select the same catalogs as dispatch.
"""
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
HOME = Path(os.environ.get("FM_HOME", ROOT))
CONFIG = Path(os.environ.get("FM_CONFIG_OVERRIDE", HOME / "config")) / "crew-dispatch.json"
OUT = HOME / "data" / "routing-discovery"
PRICES = ROOT / "bin" / "fm-routing-prices.json"
STALE_DAYS = 14


def load_json(path):
    with path.open(encoding="utf-8") as stream:
        return json.load(stream)


def atomic_json(path, value):
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tmp.replace(path)


def command(*args):
    result = subprocess.run(args, capture_output=True, text=True, timeout=30, check=False)
    if result.returncode:
        raise ValueError(f"{args[0]} exited {result.returncode}: {result.stderr.strip()[:160]}")
    return result.stdout.strip()


def version(tool):
    if tool == "playbot":
        # The desktop launcher has no version flag; its mounted app bundle is
        # an exact build fingerprint and changes with the installed client.
        launcher = Path(os.environ.get("PLAYBOT_LAUNCHER", Path.home() / ".playbot/bin/playbot"))
        try:
            match = re.search(r"^APP_PATH='([^']+)'$", launcher.read_text(encoding="utf-8"), re.M)
            bundle = Path(match.group(1)).parent / "resources/app.asar" if match else None
            if bundle and bundle.is_file():
                digest = hashlib.sha256()
                with bundle.open("rb") as stream:
                    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                        digest.update(chunk)
                return "app-asar-sha256:" + digest.hexdigest()
        except OSError:
            pass
        return None
    try:
        output = command(tool, "--version")
        return output.splitlines()[0].strip() if output else None
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def file_catalog(path, tool):
    if not path.is_file():
        raise ValueError("catalog absent")
    age = dt.datetime.now(dt.timezone.utc).timestamp() - path.stat().st_mtime
    if age > STALE_DAYS * 86400:
        raise ValueError(f"catalog stale ({age / 86400:.1f} days)")
    raw = load_json(path)
    rows = raw.get("models")
    if not isinstance(rows, list) or not rows:
        raise ValueError("catalog incomplete: models missing or empty")
    models = {}
    deprecated = []
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get("slug"), str) or not row["slug"]:
            raise ValueError("catalog incomplete: invalid model row")
        levels = row.get("supported_reasoning_levels", [])
        if not isinstance(levels, list):
            raise ValueError("catalog incomplete: invalid effort levels")
        efforts = []
        for level in levels:
            effort = level if isinstance(level, str) else level.get("effort") if isinstance(level, dict) else None
            if not isinstance(effort, str):
                raise ValueError("catalog incomplete: invalid effort level")
            efforts.append(effort)
        if row.get("deprecated") is True or row.get("visibility") == "hide":
            deprecated.append(row["slug"])
            continue
        models[row["slug"]] = sorted(set(efforts))
    if not models:
        raise ValueError("catalog incomplete: no selectable models")
    return models, {"kind": "installed-file", "path": str(path), "age_days": round(age / 86400, 2), "source_count": len(rows), "deprecated_models": sorted(deprecated)}


def pi_catalog():
    output = command("pi", "--list-models")
    lines = output.splitlines()
    if not lines or re.split(r"\s{2,}", lines[0].strip())[:2] != ["provider", "model"]:
        raise ValueError("inventory header missing")
    models = {}
    for line in lines[1:]:
        fields = line.split()
        if len(fields) < 2 or not re.fullmatch(r"[a-z0-9][a-z0-9_-]*", fields[0]):
            raise ValueError("inventory incomplete: invalid row")
        models[f"{fields[0]}/{fields[1]}"] = []
    if not models:
        raise ValueError("inventory incomplete: empty")
    return models, {"kind": "pi --list-models", "source_count": len(lines) - 1, "freshness": "inventory age not exposed"}


def profiles(config):
    result = []
    for rule in config.get("rules", []):
        for profile in (rule.get("use") if isinstance(rule.get("use"), list) else [rule.get("use")]):
            if isinstance(profile, dict):
                result.append(profile)
    default = config.get("default")
    for profile in (default if isinstance(default, list) else [default]):
        if isinstance(profile, dict):
            result.append(profile)
    return result


def tool_name(profile):
    return "playbot" if profile.get("surface") == "playbot" else profile.get("harness")


def validate_exceptions(config):
    rows = config.get("routing_exceptions", [])
    if not isinstance(rows, list):
        raise ValueError("routing_exceptions must be an array")
    seen = set()
    for row in rows:
        if not isinstance(row, dict) or set(row) != {"id", "tool", "tested_version", "limitation", "recheck_condition"}:
            raise ValueError("routing exception requires id, tool, tested_version, limitation and recheck_condition")
        if not isinstance(row["id"], str) or not row["id"] or row["id"] in seen:
            raise ValueError("routing exception IDs must be unique nonempty strings")
        seen.add(row["id"])
        if row["tool"] not in ("codex", "playbot", "pi", "claude"):
            raise ValueError("routing exception tool must be a configured tool")
        if row["tested_version"] is not None and (not isinstance(row["tested_version"], str) or not row["tested_version"]):
            raise ValueError("routing exception tested_version must be a version string or null")
        if not isinstance(row["limitation"], str) or not row["limitation"].strip():
            raise ValueError("routing exception limitation must be nonempty")
        if row["recheck_condition"] != "tool-version-change":
            raise ValueError("routing exception recheck_condition must be tool-version-change")
    return rows


def main():
    config = load_json(CONFIG)
    if not isinstance(config, dict):
        raise ValueError("routing config must be an object")
    ps = profiles(config)
    exceptions = validate_exceptions(config)
    prices = load_json(PRICES).get("models", {})
    tools = sorted(set(tool_name(p) for p in ps if tool_name(p)) | {e["tool"] for e in exceptions})
    OUT.mkdir(parents=True, exist_ok=True)
    versions_path = OUT / "tool-versions.json"
    old_versions = load_json(versions_path) if versions_path.exists() else {}
    current_versions = {tool: version(tool) for tool in tools}
    pending_path = OUT / "pending-rechecks.json"
    pending = load_json(pending_path) if pending_path.exists() else {}
    pending = {key: value for key, value in pending.items() if key in {row["id"] for row in exceptions}}
    actions_path = OUT / "notified-actions.json"
    old_actions = {tuple(item) for item in load_json(actions_path)} if actions_path.exists() else set()
    active_actions = set(old_actions)
    findings = []
    sources = {}
    snapshots = {}
    for tool in tools:
        snap_path = OUT / f"{tool}.snapshot.json"
        previous = load_json(snap_path) if snap_path.exists() else None
        current_version = current_versions[tool]
        try:
            if tool == "codex":
                catalog_home = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
                models, source = file_catalog(catalog_home / "models_cache.json", tool)
            elif tool == "playbot":
                catalog_home = Path(os.environ.get("PLAYBOT_HARNESS_HOME", Path.home() / ".playbot/harness"))
                models, source = file_catalog(catalog_home / "playbot-model-catalog.json", tool)
            elif tool == "pi":
                models, source = pi_catalog()
            else:
                sources[tool] = {"status": "unsupported-discovery", "reason": "no verified authoritative model inventory", "version": current_version}
                continue
        except (OSError, ValueError, json.JSONDecodeError, subprocess.TimeoutExpired) as error:
            sources[tool] = {"status": "unknown", "reason": str(error), "last_good": previous is not None, "version": current_version}
            continue
        source.update(status="complete", observed_count=len(models), version=current_version)
        sources[tool] = source
        priced = {model: prices[model] for model in models if model in prices}
        snapshot = {"models": models, "prices": priced, "version": current_version, "source": source}
        snapshots[tool] = (snap_path, snapshot)
        active_actions = {item for item in active_actions if item[0] != tool}
        configured = {(p.get("model"), p.get("effort")) for p in ps if tool_name(p) == tool and p.get("model")}
        for model, effort in sorted(configured, key=lambda item: (str(item[0]), str(item[1]))):
            if model not in models:
                fact = "configured-model-deprecated" if model in source.get("deprecated_models", []) else "configured-model-absent"
                findings.append({"tool": tool, "model": model, "fact": fact, "actionable": True})
            elif effort and models[model] and effort not in models[model]:
                findings.append({"tool": tool, "model": model, "fact": f"configured-effort-unsupported:{effort}", "actionable": True})
        if previous:
            old = previous["models"]
            for model in sorted(models.keys() - old.keys()):
                findings.append({"tool": tool, "model": model, "fact": "new-model", "actionable": False})
            for model in sorted(old.keys() - models.keys()):
                findings.append({"tool": tool, "model": model, "fact": "removed-model", "actionable": model in {m for m, _ in configured}})
            for model in sorted(models.keys() & old.keys()):
                for effort in sorted(set(models[model]) - set(old[model])):
                    findings.append({"tool": tool, "model": model, "fact": f"new-effort:{effort}", "actionable": False})
            for model in sorted(priced.keys() & previous.get("prices", {}).keys()):
                for key in sorted(priced[model].keys() & previous["prices"][model].keys()):
                    if key in {"input", "cached_input", "cache_write", "cache_write_1h", "output"} and priced[model][key] != previous["prices"][model][key]:
                        findings.append({"tool": tool, "model": model, "fact": f"price-change:{key}", "before": previous["prices"][model][key], "after": priced[model][key], "actionable": False})
    for row in exceptions:
        tool = row["tool"]
        current_version = current_versions[tool]
        old_version = old_versions.get(tool)
        if current_version and row["tested_version"] == current_version:
            pending.pop(row["id"], None)
        elif row["tested_version"] is None:
            pending.setdefault(row["id"], {"tool": tool, "limitation": row["limitation"], "reason": "unverifiable: no tested version"})
        elif not current_version:
            pending.setdefault(row["id"], {"tool": tool, "limitation": row["limitation"], "reason": "unverifiable: installed version unavailable"})
        elif old_version and current_version and old_version != current_version and current_version != row["tested_version"]:
            pending.setdefault(row["id"], {"tool": tool, "limitation": row["limitation"], "reason": f"tested {row['tested_version']}; installed {current_version}"})
    dedup = {(f["tool"], f["model"], f["fact"]): f for f in findings}
    findings = sorted(dedup.values(), key=lambda f: (f["tool"], f["model"], f["fact"]))
    previous_pending = load_json(pending_path) if pending_path.exists() else {}
    new_pending = {key: value for key, value in pending.items()
                   if key not in previous_pending and not value["reason"].startswith("unverifiable:")}
    # A report is published before replacing last-good snapshots, so a failed read never erases evidence.
    report = {"schema": 1, "trigger": "manual weekly review step", "completed": True,
              "config_source_count": len(ps), "configured_tool_count": len(tools),
              "sources": sources, "findings": findings, "pending_rechecks": pending,
              "new_rechecks": new_pending}
    atomic_json(OUT / "report.json", report)
    atomic_json(pending_path, pending)
    atomic_json(versions_path, {tool: current_versions[tool] or old_versions.get(tool) for tool in tools})
    for path, snapshot in snapshots.values():
        atomic_json(path, snapshot)
    note = OUT / "note.txt"
    actionable = [f for f in findings if f["actionable"] and (f["tool"], f["model"], f["fact"]) not in old_actions]
    active_actions.update((f["tool"], f["model"], f["fact"]) for f in findings if f["actionable"])
    if actionable or new_pending:
        note.write_text(f"Routing discovery: {len(actionable)} new incompatibilities; {len(new_pending)} new limitation rechecks. See {OUT / 'report.json'}.\n", encoding="utf-8")
    else:
        note.unlink(missing_ok=True)
    atomic_json(actions_path, sorted(active_actions))
    print(json.dumps({"report": str(OUT / "report.json"), "note": str(note) if note.exists() else None,
                      "source_count": len(tools), "observed_count": sum(s.get("observed_count", 0) for s in sources.values())}))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, json.JSONDecodeError) as error:
        print(f"routing discovery: {error}", file=sys.stderr)
        sys.exit(2)
