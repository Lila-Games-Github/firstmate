#!/usr/bin/env python3
"""Append task routing evidence and summarize it. See docs/configuration.md.

Farm delivery receipts are a recording-time snapshot of observed requests, not
their duration, result, or necessity. A receipt's "unknown" state describes
message delivery, not a test failure.
"""

import argparse
from contextlib import closing
import datetime as dt
import json
import hashlib
import os
from pathlib import Path
import re
import sqlite3
import statistics

if os.name == "nt":
    import msvcrt
else:
    import fcntl


ROOT = Path(__file__).resolve().parent.parent
PRICES = ROOT / "bin" / "fm-routing-prices.json"
ROUTING_KEYS = ("routing_rule", "routing_provider", "routing_harness", "routing_model",
                "routing_effort", "routing_started_at", "routing_instance_id")
SIGNALS = {"captain-correction": "captain_corrected", "review-rejection": "captain_rejected"}
FARM_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]*\Z")


def fields(path):
    result = {}
    for line in path.read_text(errors="replace").splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            result[key] = value
    return result


def iso(value):
    return dt.datetime.fromtimestamp(float(value), dt.timezone.utc).isoformat()


def lock_ledger(stream):
    stream.seek(0)
    if os.name == "nt":
        msvcrt.locking(stream.fileno(), msvcrt.LK_LOCK, 1)
    else:
        fcntl.flock(stream, fcntl.LOCK_EX)


def unlock_ledger(stream):
    if os.name == "nt":
        stream.seek(0)
        msvcrt.locking(stream.fileno(), msvcrt.LK_UNLCK, 1)
    else:
        fcntl.flock(stream, fcntl.LOCK_UN)


def event_counts(path):
    lines = path.read_text(errors="replace").splitlines() if path.is_file() else []
    return {
        "needs_decision_count": sum(x.startswith("needs-decision") for x in lines),
        "blocked_count": sum(
            x.startswith("blocked:") and not x.startswith("blocked: phase handoff ready ")
            for x in lines
        ),
        "stale_wake_count": sum("stale wake" in x.lower() for x in lines),
    }


def timestamp(value):
    if isinstance(value, (int, float)):
        return float(value)
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return (parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)).timestamp()


def learning_candidates(state):
    """Map each origin task to its captured candidates with signal and capture time."""
    directory = Path(state) / "learning-candidates"
    tasks = {}
    unreadable = 0
    if not directory.is_dir():
        return tasks, "learning-candidate store absent"
    for path in directory.glob("*.json"):
        try:
            item = json.loads(path.read_text())
        except (OSError, ValueError):
            unreadable += 1
            continue
        if not isinstance(item, dict):
            unreadable += 1
            continue
        incident = item.get("incident") if isinstance(item.get("incident"), dict) else {}
        task = incident.get("origin_task") or item.get("origin_task")
        if not isinstance(task, str):
            unreadable += 1
            continue
        tasks.setdefault(task, {})[item.get("id", path.name.split(".", 1)[0])] = {
            "signal": incident.get("signal_type"), "captured_at": timestamp(item.get("captured_at"))}
    return tasks, ("%d learning-candidate record(s) unreadable" % unreadable if unreadable else None)


def incarnation_candidates(entries, started, until=None):
    """Select candidates captured during one task incarnation: [started, until)."""
    if started is None:
        return {}, "start time absent; learning candidates cannot be bound to this task incarnation"
    selected = {}
    untimed = 0
    for ident, candidate in (entries or {}).items():
        at = candidate["captured_at"]
        if at is None:
            untimed += 1
        elif at >= started and (until is None or at < until):
            selected[ident] = candidate
    return selected, ("%d learning candidate(s) for task lack a readable capture time" % untimed if untimed else None)


def signal_outcome(selected, store_reason):
    signals = {candidate["signal"] for candidate in selected.values()}
    result = {}
    for signal, key in SIGNALS.items():
        if signal in signals:
            result[key] = True
        else:
            result[key] = None
            result[key + "_reason"] = store_reason or ("no %s learning candidate captured for this task incarnation" % signal)
    return result


def pipeline_rounds(meta, task_id, started):
    """Count review/fix rounds and failed steps from no-mistakes run records."""
    unknown = lambda reason: {"validation_runs": None, "validation_rounds": None, "failed_rounds": None,
                              "pipeline": {"run_ids": [], "reason": reason}}
    if started is None:
        return unknown("start time absent from legacy metadata")
    project = meta.get("project")
    if not project:
        return unknown("project absent from task metadata")
    root = Path(os.environ.get("NM_HOME") or Path.home() / ".no-mistakes")
    database = root / "state.sqlite"
    if not database.is_file():
        return unknown("no-mistakes run records absent")
    try:
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
            repos = [row[0] for row in db.execute("SELECT id, working_path FROM repos")
                     if os.path.realpath(row[1]) == os.path.realpath(project)]
            if not repos:
                return unknown("project has no no-mistakes repository record")
            marks = ",".join("?" * len(repos))
            runs = [row[0] for row in db.execute(
                "SELECT id FROM runs WHERE repo_id IN (%s) AND branch = ? AND created_at >= ? "
                "ORDER BY created_at, id" % marks, (*repos, meta.get("branch") or "fm/" + task_id, int(started)))]
            if not runs:
                return unknown("no no-mistakes run recorded for the task branch")
            marks = ",".join("?" * len(runs))
            fixes = db.execute(
                "SELECT COUNT(*) FROM step_rounds r JOIN step_results s ON s.id = r.step_result_id "
                "WHERE s.run_id IN (%s) AND r.trigger_type = 'auto_fix'" % marks, runs).fetchone()[0]
            failed = db.execute(
                "SELECT COUNT(*) FROM step_results WHERE run_id IN (%s) AND status = 'failed'" % marks,
                runs).fetchone()[0]
    except sqlite3.Error as error:
        return unknown("no-mistakes run records unreadable: %s" % error)
    return {"validation_runs": len(runs), "validation_rounds": fixes, "failed_rounds": failed,
            "pipeline": {"run_ids": runs, "reason": None}}


def session_paths(meta, started, harness):
    explicit = meta.get("usage_session_paths", "")
    if explicit:
        return [Path(p) for p in explicit.split(os.pathsep) if p]
    home = Path.home()
    if harness in ("pi", "pi-signed"):
        roots = [Path(os.environ.get("PI_CODING_AGENT_DIR", home / ".pi" / "agent")) / "sessions"]
    elif harness == "codex":
        roots = [Path(os.environ.get("CODEX_HOME", home / ".codex")) / "sessions"]
    elif harness == "claude":
        roots = [Path(os.environ.get("CLAUDE_CONFIG_DIR", home / ".claude")) / "projects"]
    else:
        return []
    found = []
    for root in roots:
        if not root.is_dir():
            continue
        for directory, _, names in os.walk(root):
            for name in names:
                if not name.endswith(".jsonl"):
                    continue
                path = Path(directory) / name
                try:
                    if path.stat().st_mtime >= started:
                        found.append(path)
                except OSError:
                    pass
    return found


def read_jsonl(path):
    with path.open(errors="replace") as stream:
        for line in stream:
            try:
                item = json.loads(line)
            except json.JSONDecodeError:
                continue
            if isinstance(item, dict):
                yield item


def parse_usage(path, harness, worktree):
    # Bind a discovered session to the task's exact worktree. Explicit fixture
    # paths still need this check, preventing a different task's usage crossing in.
    cwd = None
    for index, row in enumerate(read_jsonl(path)):
        payload = row.get("payload")
        value = row.get("cwd") or (payload.get("cwd") if isinstance(payload, dict) else None)
        if isinstance(value, str):
            cwd = value
            break
        if index >= 31:
            break
    if cwd != worktree:
        return None
    totals = {}
    models = set()
    if harness in ("pi", "pi-signed"):
        seen = set()
        for index, row in enumerate(read_jsonl(path)):
            if row.get("type") != "message":
                continue
            msg = row.get("message")
            if not isinstance(msg, dict):
                continue
            ident = row.get("id", index)
            if msg.get("role") != "assistant" or ident in seen:
                continue
            usage = msg.get("usage")
            if not isinstance(usage, dict):
                continue
            seen.add(ident)
            cost_field = usage.get("cost")
            cost = cost_field.get("total") if isinstance(cost_field, dict) else None
            if isinstance(cost, (float, int)):
                totals["dollars"] = totals.get("dollars", 0) + cost
            for source, target in (("input", "input_tokens"), ("output", "output_tokens"),
                                   ("cacheRead", "cached_input_tokens"), ("cacheWrite", "cache_write_tokens")):
                if isinstance(usage.get(source), int):
                    totals[target] = totals.get(target, 0) + usage[source]
            if msg.get("model"):
                models.add(msg["model"])
    elif harness == "codex":
        # token_count totals are cumulative within one Codex session.
        latest = None
        for row in read_jsonl(path):
            payload = row.get("payload")
            if not isinstance(payload, dict):
                continue
            if row.get("type") == "event_msg" and payload.get("type") == "token_count":
                info = payload.get("info")
                if isinstance(info, dict) and isinstance(info.get("total_token_usage"), dict):
                    latest = info["total_token_usage"]
            if row.get("type") == "turn_context" and payload.get("model"):
                models.add(payload["model"])
        if latest:
            for source, target in (("input_tokens", "input_tokens"), ("output_tokens", "output_tokens"),
                                   ("cached_input_tokens", "cached_input_tokens")):
                if isinstance(latest.get(source), int):
                    totals[target] = latest[source]
    elif harness == "claude":
        messages = {}
        for index, row in enumerate(read_jsonl(path)):
            msg = row.get("message") or {}
            if row.get("type") != "assistant" or not isinstance(msg, dict):
                continue
            ident = msg.get("id") or row.get("uuid") or index
            usage = msg.get("usage")
            if not isinstance(usage, dict):
                continue
            # Claude can write several snapshots for one assistant message.
            # Keep its final usage rather than charging every snapshot.
            messages[ident] = msg
        for msg in messages.values():
            usage = msg["usage"]
            for source, target in (("input_tokens", "input_tokens"), ("output_tokens", "output_tokens"),
                                   ("cache_read_input_tokens", "cached_input_tokens"),
                                   ("cache_creation_input_tokens", "cache_write_tokens")):
                if isinstance(usage.get(source), int):
                    totals[target] = totals.get(target, 0) + usage[source]
            cache_creation = usage.get("cache_creation")
            if isinstance(cache_creation, dict):
                one_hour = cache_creation.get("ephemeral_1h_input_tokens")
                if isinstance(one_hour, int):
                    totals["cache_write_1h_tokens"] = totals.get("cache_write_1h_tokens", 0) + one_hour
            if msg.get("model"):
                models.add(msg["model"])
    return {"source": str(path), "harness": harness, "models": sorted(models), "raw": totals} if totals else None


def playbot_stores(meta):
    desktop = Path(meta.get("playbot_desktop") or os.environ.get("PLAYBOT_DESKTOP_DIR")
                   or Path.home() / ".config/@playbot/desktop") / "playbot.db"
    harness = Path(meta.get("playbot_harness_home") or os.environ.get("PLAYBOT_HARNESS_HOME")
                   or Path.home() / ".playbot/harness")
    return desktop, harness / "state_5.sqlite", harness / "sessions"


def playbot_session(meta, thread_id, session_id, model):
    """Bind a Playbot session to its exact persisted chat and harness row."""
    desktop, harness, sessions_root = playbot_stores(meta)
    with closing(sqlite3.connect(desktop.as_uri() + "?mode=ro", uri=True)) as db:
        row = db.execute("SELECT session_id, execution_model FROM workspace_threads WHERE id = ?",
                         (thread_id,)).fetchone()
    if not row or not row[0] or row[1] != model or (session_id and row[0] != session_id):
        raise ValueError("Playbot thread row is missing or its session/model changed")
    session_id = row[0]
    with closing(sqlite3.connect(harness.as_uri() + "?mode=ro", uri=True)) as db:
        usage = db.execute("SELECT rollout_path, tokens_used FROM threads WHERE id = ?",
                           (session_id,)).fetchone()
    if not usage or not isinstance(usage[1], int) or usage[1] <= 0:
        raise ValueError("Playbot harness session row is missing or has no tokens")
    rollout = Path(usage[0]).resolve()
    archive_root = sessions_root.parent / "archived_sessions"
    if not (sessions_root.resolve() in rollout.parents or archive_root.resolve() in rollout.parents) or rollout.suffix != ".jsonl" or not rollout.name.endswith(session_id + ".jsonl"):
        raise ValueError("Playbot rollout path does not identify the bound session")
    latest = None
    for item in read_jsonl(rollout):
        payload = item.get("payload")
        if item.get("type") == "event_msg" and isinstance(payload, dict) and payload.get("type") == "token_count":
            info = payload.get("info")
            value = info.get("total_token_usage") if isinstance(info, dict) else None
            if isinstance(value, dict):
                latest = value
    keys = ("input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens", "reasoning_output_tokens")
    if not latest or any(not isinstance(latest.get(key), int) or latest[key] < 0 for key in keys):
        raise ValueError("Playbot rollout has no complete token split")
    if latest["input_tokens"] + latest["output_tokens"] != usage[1]:
        raise ValueError("Playbot rollout token split does not reconcile to harness tokens_used")
    return {"source": str(rollout), "harness": "playbot", "models": [model],
            "raw": {**{key: latest[key] for key in keys}, "tokens_used": usage[1],
                    "cache_write_tokens": latest["cache_write_input_tokens"]}}


def cost(meta, started):
    harnesses = set(meta.get("routing_harness_history", meta.get("harness", "")).split(","))
    sessions = []
    seen = set()
    if meta.get("kind") == "lane":
        try:
            sessions.append(playbot_session(meta, meta["playbot_thread"], meta.get("playbot_session"), meta["routing_model"]))
        except (KeyError, OSError, sqlite3.Error, ValueError) as error:
            return {"sessions": [], "usd_estimate": None, "reason": "Playbot session unreadable: %s" % error}
        harnesses = set()
    for harness in harnesses:
        for path in session_paths(meta, started, harness):
            if path in seen:
                continue
            try:
                parsed = parse_usage(path, harness, meta.get("worktree", ""))
            except OSError:
                parsed = None
            if parsed:
                seen.add(path)
                sessions.append(parsed)
    if not sessions:
        return {"sessions": [], "usd_estimate": None, "reason": "no matching readable session usage"}
    expected = int(meta.get("routing_relaunches", "0")) + 1
    prices = json.loads(PRICES.read_text())
    estimates = []
    for session in sessions:
        raw = session["raw"]
        if "dollars" in raw:
            session["usd_estimate"] = raw["dollars"]
            session["price_source"] = "runtime-reported"
        elif len(session["models"]) == 1 and session["models"][0] in prices["models"]:
            model = session["models"][0]
            rate = prices["models"][model]
            uncached = raw.get("input_tokens", 0)
            if session["harness"] in ("codex", "playbot"):
                uncached = max(0, uncached - raw.get("cached_input_tokens", 0)
                               - (raw.get("cache_write_tokens", 0) if session["harness"] == "playbot" else 0))
            session["usd_estimate"] = round((
                uncached * rate["input"] + raw.get("cached_input_tokens", 0) * rate["cached_input"]
                + max(0, raw.get("cache_write_tokens", 0) - raw.get("cache_write_1h_tokens", 0))
                * rate.get("cache_write", rate["input"])
                + raw.get("cache_write_1h_tokens", 0) * rate.get("cache_write_1h", rate["input"] * 2)
                + raw.get("output_tokens", 0) * rate["output"]) / 1_000_000, 8)
            session["price_source"] = str(PRICES.relative_to(ROOT)) + "#" + model
            session["price_per_million"] = rate
        else:
            session["usd_estimate"] = None
            session["reason"] = "model absent or missing from price table"
        estimates.append(session["usd_estimate"])
    complete = all(x is not None for x in estimates) and len(sessions) >= expected
    return {
        "sessions": sessions,
        "usd_estimate": round(sum(estimates), 8) if complete else None,
        "reason": None if complete else
        ("fewer readable sessions than launches" if len(sessions) < expected else "one or more sessions lack a price"),
    }


def routing_missing(meta):
    missing = [key for key in ROUTING_KEYS if key not in meta]
    if "routing_rule" in meta and not meta["routing_rule"]:
        missing.append("routing_rule")
    if "routing_started_at" in meta and not meta["routing_started_at"].isdigit():
        missing.append("routing_started_at")
    return sorted(missing, key=ROUTING_KEYS.index)


def farm_requests(meta, state, task_id):
    """Read only owner directories derived from this routing instance's generations."""
    instance = meta.get("routing_instance_id")
    current = meta.get("spawn_gen")
    if not instance or not current:
        return {"count": None, "generations": {}, "complete": False,
                "reason": "routing instance or worker generation absent", "snapshot": "recording time"}
    generations = meta.get("routing_spawn_gens", "").split(",") if meta.get("routing_spawn_gens") else [instance, current]
    generations = list(dict.fromkeys(generations))
    problems = []
    if not generations or generations[0] != instance or generations[-1] != current or any(
            not FARM_ID.fullmatch(gen) for gen in generations):
        return {"count": None, "generations": {}, "complete": False,
                "reason": "worker generation history does not match routing instance", "snapshot": "recording time"}
    if len(generations) != int(meta.get("routing_relaunches", "0")) + 1:
        problems.append("worker generation history incomplete")
    if state.is_symlink() or (state / "farm-delivery").is_symlink() or (state / "farm-bindings").is_symlink():
        raise ValueError("farm receipt or binding root is symlinked")
    home = Path(meta.get("home") or os.environ.get("FM_HOME") or state.parent).resolve()
    state = state.resolve()
    per_generation = {}
    distinct = set()
    for gen in generations:
        identity = {"kind": meta.get("kind", ""), "spawn_gen": gen}
        if identity["kind"] == "lane":
            identity.update({key: meta.get(key, "") for key in
                             ("playbot_project", "playbot_workspace", "playbot_thread")})
        binding = {"schema": "fm-farm-worker.v1", "home": str(home), "state": str(state),
                   "task": task_id, "identity": identity}
        raw = json.dumps(binding, sort_keys=True, separators=(",", ":"))
        owner = hashlib.sha256(raw.encode()).hexdigest()
        directory = state / "farm-delivery" / owner
        bound = state / "farm-bindings" / (owner + ".json")
        per_generation[gen] = []
        if directory.is_symlink():
            problems.append("symlinked receipt directory for generation " + gen)
            continue
        if not directory.exists():
            continue
        if not directory.is_dir():
            problems.append("invalid receipt directory for generation " + gen)
            continue
        try:
            if bound.is_symlink() or json.loads(bound.read_text()) != binding:
                raise ValueError("binding mismatch")
        except (OSError, ValueError) as error:
            problems.append("binding unreadable or mismatched for generation %s: %s" % (gen, error))
            continue
        try:
            paths = list(directory.iterdir())
        except OSError as error:
            problems.append("receipts unreadable for generation %s: %s" % (gen, error))
            continue
        for path in paths:
            rid = path.name[:-5] if path.name.endswith(".json") else ""
            if not FARM_ID.fullmatch(rid) or path.is_symlink() or not path.is_file():
                problems.append("invalid receipt path for generation %s: %s" % (gen, path.name))
                continue
            try:
                receipt = json.loads(path.read_text())
                if not isinstance(receipt, dict) or any((receipt.get(key) != value for key, value in (
                        ("schema", "fm-farm-delivery.v1"), ("owner", owner), ("request", rid),
                        ("task", task_id), ("identity", identity)))):
                    raise ValueError("receipt identity mismatch")
            except (OSError, ValueError) as error:
                problems.append("receipt %s for generation %s unreadable or mismatched: %s" % (rid, gen, error))
                continue
            per_generation[gen].append(rid)
            distinct.add(rid)
        per_generation[gen].sort()
    return {"count": len(distinct) if distinct else None, "generations": per_generation,
            "complete": not problems and bool(distinct),
            "reason": "; ".join(problems) if problems else (None if distinct else "no observed receipts"),
            "snapshot": "recording time"}


def farm_snapshot(meta, state, task_id):
    try:
        return farm_requests(meta, state, task_id)
    except (OSError, ValueError, TypeError) as error:
        return {"count": None, "generations": {}, "complete": False,
                "reason": "farm receipt collection failed: %s" % error, "snapshot": "recording time"}


def record(args):
    meta = fields(Path(args.meta))
    missing = routing_missing(meta)
    start = None if "routing_started_at" in missing else float(meta["routing_started_at"])
    end = dt.datetime.now(dt.timezone.utc).timestamp()
    state = Path(args.state)
    data = Path(args.data)
    status = event_counts(state / (args.id + ".status"))
    candidates, store_reason = learning_candidates(state)
    selected, bind_reason = incarnation_candidates(candidates.get(args.id), start)
    row = {
        "schema": 1, "task_id": args.id, "instance_id": meta.get("routing_instance_id", meta.get("spawn_gen")),
        "playbot_thread": meta.get("playbot_thread") if meta.get("kind") == "lane" else None,
        "project": meta.get("project"),
        "kind": meta.get("kind"), "delivery_mode": meta.get("mode"),
        "routing": {"rule": meta.get("routing_rule") or "unrecorded", "override_reason": meta.get("routing_reason"),
                    "override_category": meta.get("routing_category"), "decision_outcome": meta.get("routing_outcome"),
                    "provider": meta.get("routing_provider"), "harness": meta.get("routing_harness", meta.get("harness")),
                    "model": meta.get("routing_model", meta.get("model")), "effort": meta.get("routing_effort", meta.get("effort")),
                    "quota_snapshot": json.loads(meta["routing_quota"]) if meta.get("routing_quota") else None,
                    "quota_reason": meta.get("routing_quota_reason"),
                    "missing_reason": "routing record incomplete in task metadata: missing " + ", ".join(missing)
                    if missing else None},
        "started_at": iso(start) if start is not None else None,
        "ended_at": iso(end), "wall_seconds": round(end - start, 3) if start is not None else None,
        "outcome": {"landed": args.outcome == "landed", "method": args.method,
                    **signal_outcome(selected, store_reason or bind_reason)},
        **status, **pipeline_rounds(meta, args.id, start), "relaunches": int(meta.get("routing_relaunches", "0")),
        "farm_requests": farm_snapshot(meta, state, args.id),
        "learning_candidates": sorted(selected),
        "cost": cost(meta, start) if start is not None else
        {"sessions": [], "usd_estimate": None, "reason": "start time absent from legacy metadata"},
    }
    data.mkdir(parents=True, exist_ok=True)
    ledger = data / "routing-ledger.jsonl"
    with ledger.open("a+") as stream:
        lock_ledger(stream)
        try:
            if any(existing.get("task_id") == args.id and
                   (existing.get("instance_id") == row["instance_id"] if row["instance_id"] else
                    existing.get("started_at") == row["started_at"])
                   for line in stream if line.strip() for existing in [json.loads(line)]):
                return
            stream.seek(0, os.SEEK_END)
            stream.write(json.dumps(row, separators=(",", ":"), sort_keys=True) + "\n")
            stream.flush()
            os.fsync(stream.fileno())
        finally:
            unlock_ledger(stream)


def untracked_playbot_rows(state, ledger_rows, from_date, to_date):
    """Read chats outside this home's lane identities without changing either store."""
    state = Path(state)
    desktop, _, _ = playbot_stores({})
    if not desktop.is_file():
        raise ValueError("Playbot database is unreadable: %s" % desktop)
    tracked = {row.get("playbot_thread") for file in state.glob("*.meta")
               for row in [fields(file)] if row.get("kind") == "lane"}
    tracked.update(row.get("playbot_thread") for row in ledger_rows)
    tracked.update(row.get("task_id", "").removeprefix("playbot:") for row in ledger_rows
                   if row.get("kind") == "playbot-untracked")
    with closing(sqlite3.connect(desktop.as_uri() + "?mode=ro", uri=True)) as db:
        chats = db.execute("SELECT t.id, t.session_id, t.execution_model, t.execution_reasoning_level, "
                           "t.created_at, t.updated_at, p.name FROM workspace_threads t "
                           "JOIN workspaces w ON w.id = t.workspace_id "
                           "JOIN projects p ON p.id = w.project_id WHERE t.session_id IS NOT NULL").fetchall()
    rows = []
    for thread, session, model, effort, created, updated, project in chats:
        if thread in tracked or not model or not session:
            continue
        start = timestamp(created)
        end = timestamp(updated)
        if start is None or end is None or not (from_date <= iso(start)[:10] <= to_date):
            continue
        meta = {"kind": "lane", "playbot_thread": thread, "routing_instance_id": session,
                "routing_model": model, "routing_relaunches": "0"}
        rows.append({"schema": 1, "task_id": "playbot:" + thread, "playbot_thread": thread,
                     "instance_id": session, "project": project, "kind": "playbot-untracked",
                     "routing": {"rule": "untracked-playbot-chat", "harness": "playbot", "model": model,
                                 "effort": effort, "missing_reason": "chat never entered the lane dispatcher"},
                     "started_at": iso(start), "ended_at": iso(end),
                     "wall_seconds": round(end - start, 3),
                     "outcome": {"landed": None, "method": "not-supervised"},
                     "cost": cost(meta, start)})
    return rows, len(chats)


def summary(args):
    ledger = Path(args.data) / "routing-ledger.jsonl"
    candidates, _ = learning_candidates(args.state) if args.state else ({}, None)
    rows = [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.is_file() else []
    source_rows = len(rows)
    if args.include_playbot:
        if not args.state:
            raise ValueError("--include-playbot requires --state for lane identity exclusion")
        extra, scanned = untracked_playbot_rows(args.state, rows, args.from_date, args.to_date)
        rows.extend(extra)
        print("# Playbot chats scanned=%d untracked_in_window=%d priced=%d" %
              (scanned, len(extra), sum(item["cost"]["usd_estimate"] is not None for item in extra)))
    starts = {}
    for row in rows:
        start = timestamp(row.get("started_at"))
        if start is not None:
            starts.setdefault(row["task_id"], set()).add(start)
    if args.state:
        for task in starts:
            meta = Path(args.state) / (task + ".meta")
            if "/" in task or os.sep in task or not meta.is_file():
                continue
            try:
                live = float(fields(meta).get("routing_started_at", ""))
            except (OSError, ValueError):
                continue
            starts[task].add(live)
    groups = {}
    for row in rows:
        if args.from_date <= row["ended_at"][:10] <= args.to_date:
            groups.setdefault(row["routing"]["rule"], []).append(row)
    selected = [row for group in groups.values() for row in group]
    outcomes = [row.get("routing", {}).get("decision_outcome") for row in selected]
    print("# routing_coverage source_rows=%d selected_rows=%d recorded=%d clear_adhered=%d authorized_overrides=%d recorded_fallbacks=%d unexplained_mismatches=%d" % (
        source_rows, len(selected), sum(value is not None for value in outcomes),
        outcomes.count("clear-adhered"), outcomes.count("owner-override"),
        outcomes.count("recorded-fallback"), sum(value not in (None, "clear-adhered", "owner-override", "recorded-fallback") for value in outcomes)))
    print("rule\ttasks\tlanded_share\tmedian_rounds\trejected_or_corrected\tcost_coverage\tmedian_cost_usd\tcost_per_landing_usd")
    for rule, rows in sorted(groups.items()):
        landed = sum(x["outcome"]["landed"] is True for x in rows)
        observed = sum(x["outcome"]["landed"] is not None for x in rows)
        costs = [x["cost"]["usd_estimate"] for x in rows]
        known = [x for x in costs if x is not None]
        rounds = [x.get("validation_rounds") for x in rows if isinstance(x.get("validation_rounds"), int)]
        flagged = 0
        for x in rows:
            start = timestamp(x.get("started_at"))
            until = min((y for y in starts.get(x["task_id"], ()) if start is not None and y > start), default=None)
            later = signal_outcome(incarnation_candidates(candidates.get(x["task_id"]), start, until)[0], None)
            flagged += any(x["outcome"].get(key) is True or later[key] is True for key in SIGNALS.values())
        median = lambda values: format(statistics.median(values), "g") if values else "null"
        per_landing = str(round(sum(known) / landed, 8)) if landed and len(known) == len(rows) else "null"
        share = f"{landed / observed:.3f}" if observed else "null"
        print(f"{rule}\t{len(rows)}\t{share}\t{median(rounds)}\t{flagged}\t{len(known)}/{len(rows)}\t{median(known)}\t{per_landing}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    write = sub.add_parser("record")
    for flag in ("meta", "state", "data", "id"):
        write.add_argument("--" + flag, required=True)
    write.add_argument("--outcome", choices=("landed", "not-landed"), required=True)
    write.add_argument("--method", choices=("pr-merge", "local-landing", "scout-report", "secondmate-retired", "discarded", "unknown"), required=True)
    view = sub.add_parser("summary")
    view.add_argument("--data", required=True)
    view.add_argument("--state")
    view.add_argument("--from", dest="from_date", required=True)
    view.add_argument("--to", dest="to_date", required=True)
    view.add_argument("--include-playbot", action="store_true", help="Include read-only Playbot chats absent from lane identities")
    args = parser.parse_args()
    (record if args.command == "record" else summary)(args)


if __name__ == "__main__":
    main()
