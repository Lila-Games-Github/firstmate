#!/usr/bin/env python3
"""Prepare and collect a Playbot lane's workspace-local Firstmate exchange.

Usage: fm-lane-workspace-bridge.py prepare HOME TASK WORKTREE
       fm-lane-workspace-bridge.py collect HOME TASK WORKTREE
       fm-lane-workspace-bridge.py collect-only HOME TASK WORKTREE
       fm-lane-workspace-bridge.py serve HOME TASK WORKTREE
       fm-lane-workspace-bridge.py request OP [ARG ...]
       fm-lane-workspace-bridge.py lookup REQUEST_ID

The copied request endpoint writes only below its own workspace directory.
The controller endpoint owns all reads and writes in the Firstmate home.

collect forwards status, handoffs, receipts, and captures, then answers
pending requests. collect-only forwards output without answering requests;
the lane's watcher poll uses it on the slow check sweep.
serve answers pending requests only. bin/fm-watch.sh starts it detached on
every watcher cycle for each lane with an unanswered request, so an answer
never waits for the check sweep. serve takes the same per-task lock without
blocking and exits at once when a collect or serve already holds it, and it
moves into its own session so a watcher exit cannot kill a half-run helper.

A non-submit request returns a pending lookup id when its local wait expires.
A test-service submit instead fails with an explicit unknown outcome at that
deadline. The watcher keeps either request and publishes its eventual answer
for `lookup REQUEST_ID`.

Each direct farm acknowledgement writes one timing record under
HOME/state/lane-submissions/<TASK>-<identity-hash>.ack.log.
"""
import hashlib
import fcntl
from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time
import uuid


TASK = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z")
OPS = {"base-check", "addon-guard", "uid-collisions", "test-service", "landing-queue", "ensure-agents"}
MAX_FILE = 64 * 1024 * 1024
# The 6 Dec daily lessons report measured bridge answer latency at 419-904 s.
# Keep the existing guard for other operations; submit has its own bound below.
COMMAND_TIMEOUT = 1200
REQUEST_WAIT = float(os.environ.get("FM_LANE_REQUEST_WAIT", "360"))
# The controller must answer before the caller's 360-second local wait.
# This covers the status preflight, remote push, and gateway acknowledgement.
SUBMIT_ACK_LIMIT = float(os.environ.get("FM_LANE_SUBMIT_ACK_LIMIT", "300"))


def fail(message):
    raise ValueError(message)


def plain_dir(path):
    if path.is_symlink() or not path.is_dir():
        fail(f"unsafe lane directory: {path}")


def plain_file(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_FILE:
        fail(f"unsafe lane file: {path}")


def atomic(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(f".{path.name}.{uuid.uuid4().hex}.tmp")
    temp.write_bytes(data)
    os.replace(temp, path)


def read_response(path):
    plain_file(path)
    try:
        result = json.loads(path.read_text())
    except json.JSONDecodeError as exc:
        fail(f"invalid lane answer file {path.name}: {exc}")
    if (not isinstance(result, dict) or type(result.get("code")) is not int
            or not isinstance(result.get("output"), str)):
        fail(f"invalid lane answer file {path.name}: expected code and output")
    return result


def safe_destination(base, relative):
    target = base / relative
    current = base
    for part in Path(relative).parts[:-1]:
        if part in {".", ".."}:
            fail("unsafe lane output path")
        current = current / part
        current.mkdir(exist_ok=True)
        plain_dir(current)
    if target.exists() or target.is_symlink():
        plain_file(target)
    return target


def exchange(root, task):
    if not TASK.fullmatch(task):
        fail("invalid lane task id")
    root = Path(root).resolve(strict=True)
    actual = subprocess.run(["git", "-C", str(root), "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True).stdout.strip()
    if Path(actual).resolve() != root:
        fail("lane root is not the registered worktree top level")
    return root, root / ".firstmate" / task


def prepare(home, task, root):
    root, box = exchange(root, task)
    git_dir = subprocess.run(["git", "-C", str(root), "rev-parse", "--git-common-dir"], capture_output=True, text=True, check=True).stdout.strip()
    common = Path(git_dir)
    if not common.is_absolute():
        common = root / common
    exclude = common / "info" / "exclude"
    plain_file(exclude) if exclude.exists() else plain_dir(exclude.parent)
    lines = exclude.read_text().splitlines() if exclude.exists() else []
    if "/.firstmate/" not in lines:
        with exclude.open("a") as stream:
            stream.write("\n/.firstmate/\n")
    box.parent.mkdir(exist_ok=True)
    plain_dir(box.parent)
    box.mkdir(exist_ok=True)
    plain_dir(box)
    for name in ("requests", "responses", "receipts", "captures"):
        (box / name).mkdir(exist_ok=True)
        plain_dir(box / name)
    copied = box / "fm-lane-workspace-bridge.py"
    atomic(copied, Path(__file__).resolve().read_bytes())
    copied.chmod(0o700)
    ignored = subprocess.run(["git", "-C", str(root), "check-ignore", "-q", str(copied)]).returncode == 0
    if not ignored:
        fail("workspace exchange is not Git-ignored")
    return box


def request(box, op, args):
    box = Path(box).resolve(strict=True)
    if box.name == ".firstmate" or box.parent.name != ".firstmate":
        fail("request endpoint is outside a task exchange")
    plain_dir(box)
    if op not in OPS:
        fail(f"unsupported lane request: {op}")
    ident = uuid.uuid4().hex
    payload = {"op": op, "args": args}
    atomic(box / "requests" / f"{ident}.json", (json.dumps(payload) + "\n").encode())
    response = box / "responses" / f"{ident}.json"
    deadline = time.monotonic() + REQUEST_WAIT
    while time.monotonic() < deadline:
        if response.exists():
            result = read_response(response)
            (box / "requests" / f"{ident}.json").unlink(missing_ok=True)
            response.unlink()
            print(result.get("output", ""), end="")
            return int(result.get("code", 1))
        time.sleep(1)
    lookup_command = f"{box / 'fm-lane-workspace-bridge.py'} lookup {ident}"
    if op == "test-service" and args[:1] == ["submit"]:
        print(f"error: timed out waiting for lane test-service submit {ident}; outcome unknown; run {lookup_command} for its final answer")
        return 1
    print(f"pending: lane request {ident}; run {lookup_command} for its final answer")
    return 0


def lookup(box, ident):
    box = Path(box).resolve(strict=True)
    if not re.fullmatch(r"[a-f0-9]{32}", ident):
        fail("invalid lane request id")
    response = box / "responses" / f"{ident}.json"
    request_file = box / "requests" / f"{ident}.json"
    if response.exists():
        result = read_response(response)
        request_file.unlink(missing_ok=True)
        response.unlink()
        print(result.get("output", ""), end="")
        return int(result.get("code", 1))
    if not request_file.exists():
        fail(f"unknown lane request {ident}")
    plain_file(request_file)
    print(f"pending: lane request {ident}")
    return 0


def farm_requests(code, env, root, timeout=COMMAND_TIMEOUT):
    result = subprocess.run([sys.executable, str(code / "fm-test-service.py"), "status", "--json"],
                            cwd=root, env=env, capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        fail(f"test-service status failed: {result.stderr.strip()}")
    payload = json.loads(result.stdout)
    if not isinstance(payload, dict) or not isinstance(payload.get("requests"), list):
        fail("test-service status did not return a request list")
    return payload["requests"]


def matching_requests(rows, project, task, sha, harnesses):
    return [row for row in rows if isinstance(row, dict) and row.get("project") == project
            and row.get("task") == task and row.get("original_sha", row.get("sha")) == sha
            and isinstance(row.get("options"), dict)
            and row["options"].get("harnesses", []) == harnesses]


def submission_path(home, task, project, sha, harnesses):
    key = hashlib.sha256(json.dumps([project, task, sha, harnesses]).encode()).hexdigest()
    directory = home / "state" / "lane-submissions"
    directory.mkdir(exist_ok=True)
    plain_dir(directory)
    return directory / f"{task}-{key}.json"


def submission_record(path):
    if not path.exists():
        return None
    plain_file(path)
    record = json.loads(path.read_text())
    if not isinstance(record, dict) or record.get("state") not in {"pending", "unknown", "accepted", "refused"}:
        fail(f"invalid submission record: {path}")
    return record


def save_submission(path, record):
    atomic(path, (json.dumps(record, sort_keys=True) + "\n").encode())


def unknown_submission(home, task, path, record, reason, checked):
    record.update(state="unknown", reason=reason, checked=checked)
    if not record.get("woke"):
        # Publish through the same durable check-wake API used by the watcher.
        code = Path(__file__).resolve().parent
        script = '. "$1/fm-wake-lib.sh" && fm_wake_append check "$2" "$3"'
        key = "lane-submit-unknown:" + path.stem
        notice = f"check: lane test-service submission outcome unknown task={task} bridge={record['bridge_id']} farm={record.get('farm_id') or 'unconfirmed'}; {reason}; {checked}"
        env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(home / "state"))
        save_submission(path, record)
        try:
            subprocess.run(["bash", "-c", script, "lane-submit", str(code), key, notice],
                           env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           check=True, timeout=10)
        except (OSError, subprocess.SubprocessError) as exc:
            record["wake_error"] = str(exc)
        else:
            record["woke"] = True
            record.pop("wake_error", None)
    save_submission(path, record)
    return {"code": 1, "output": f"unknown: test-service submission bridge request {record['bridge_id']}; farm request {record.get('farm_id') or 'unconfirmed'}; {reason}; {checked}\n"}


def reconcile_submission(code, env, root, home, task, path, record, deadline):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return unknown_submission(home, task, path, record, "acknowledgement deadline expired",
                                  "preflight found no matching request; post-submit farm status not checked: no time left")
    try:
        rows = farm_requests(code, env, root, timeout=remaining)
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        return unknown_submission(home, task, path, record, "farm reconciliation unavailable", str(exc))
    matches = matching_requests(rows, record["project"], task, record["sha"], record["harnesses"])
    farm_id = record.get("farm_id")
    if farm_id:
        matches = [row for row in matches if row.get("id") == farm_id]
    if len(matches) == 1 and isinstance(matches[0].get("id"), str) and matches[0]["id"]:
        farm_id = matches[0]["id"]
        record.update(state="accepted", farm_id=farm_id)
        save_submission(path, record)
        return {"code": 0, "output": farm_id + "\n"}
    checked = f"farm status matched {len(matches)} requests by task, SHA, harnesses and farm ID"
    return unknown_submission(home, task, path, record, "admission remains unconfirmed", checked)


def submit_acknowledgement(argv, root, env, deadline, output_path):
    # The farm client may keep waiting to copy a receipt after printing its ID.
    # Files keep both output streams alive after the bridge releases its lock.
    error_path = output_path.with_suffix(".error")
    with output_path.open("wb") as stream, error_path.open("wb") as errors:
        process = subprocess.Popen(argv, cwd=root, env=env, stdin=subprocess.DEVNULL,
                                   stdout=stream, stderr=errors, start_new_session=True)
    accepted = False
    try:
        while time.monotonic() < deadline:
            output = output_path.read_text(errors="replace")[:100_000]
            for line in output.splitlines():
                if re.fullmatch(r"[A-Za-z0-9_-]+", line):
                    accepted = True
                    return line, None
            if process.poll() is not None:
                error = error_path.read_text(errors="replace")[:100_000]
                detail = "\n".join(part for part in (output.strip(), error.strip()) if part)
                return None, f"farm client exited {process.returncode}: {detail}"
            time.sleep(min(0.1, max(0, deadline - time.monotonic())))
        return None, "acknowledgement deadline expired"
    finally:
        if process.poll() is None and not accepted:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass


def inside_exchange(root, task, value):
    target = (root / value).resolve()
    box = root / ".firstmate" / task
    if target != box and box not in target.parents:
        fail("lane request names a path outside its workspace exchange")
    return str(target)


def command(home, task, root, op, args, bridge_id=None):
    code = Path(__file__).resolve().parent
    env = dict(os.environ, FM_HOME=str(home), FM_STATE_OVERRIDE=str(home / "state"), FM_DATA_OVERRIDE=str(home / "data"))
    if op == "base-check":
        if len(args) not in (1, 2) or (len(args) == 2 and args[1] != "--publishes"):
            fail("base-check expects landing branch and optional --publishes")
        argv = [str(code / "fm-lane-base-check.sh"), *args]
    elif op == "addon-guard":
        if not args or args[0] not in {"verify", "check-index", "reset", "lane-rebase"} or len(args) > 2:
            fail("unsupported addon-guard action")
        argv = ["node", "--no-warnings", str(code / "fm-playbot-lanes.mjs"), "addon-guard", *args]
    elif op == "uid-collisions":
        if len(args) != 2 or args[0] not in {"check", "preserve"} or not re.fullmatch(r"[a-f0-9]{40}", args[1]):
            fail("uid-collisions expects check|preserve and a full SHA")
        argv = [sys.executable, str(code / "fm-playbot-uid-collisions.py"), *args]
    elif op == "ensure-agents":
        if args:
            fail("ensure-agents takes no arguments")
        argv = [str(code / "fm-ensure-agents-md.sh"), "."]
    elif op == "test-service":
        if len(args) < 2 or args[0] not in {"submit", "lookup"} or not re.fullmatch(r"[A-Za-z0-9_-]+", args[1]):
            fail("test-service supports submit and lookup")
        if args[0] == "lookup":
            if len(args) != 3 or not re.fullmatch(r"[a-f0-9]{40}", args[2]):
                fail("test-service lookup expects project and full SHA")
            # Lookup shows every harness for this task and SHA, including a late submit.
            rows = [row for row in farm_requests(code, env, root) if isinstance(row, dict)
                    and row.get("project") == args[1] and row.get("task") == task
                    and row.get("original_sha", row.get("sha")) == args[2]]
            return {"code": 0, "output": json.dumps([{"id": row.get("id"), "state": row.get("state"),
                                                       "harnesses": (row.get("options") or {}).get("harnesses", [])}
                                                      for row in rows]) + "\n"}
        options = args[2:]
        if any(value in {"--task", "--project"} or value.startswith(("--task=", "--project=", "--receipt=")) for value in options):
            fail("test-service request override or compact receipt option is refused")
        receipt_count = options.count("--receipt")
        if receipt_count > 1 or ("--suite" in options and receipt_count != 1):
            fail("test-service request needs one workspace receipt")
        if receipt_count:
            position = options.index("--receipt")
            if position + 1 >= len(options):
                fail("test-service receipt path is missing")
            options[position + 1] = inside_exchange(root, task, options[position + 1])
        started = time.monotonic()
        deadline = started + SUBMIT_ACK_LIMIT
        if not math.isfinite(SUBMIT_ACK_LIMIT) or not 0 < SUBMIT_ACK_LIMIT <= 300:
            fail("invalid test-service acknowledgement limit (must be 0 < seconds <= 300)")
        sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True,
                             timeout=max(0.001, deadline - time.monotonic())).stdout.strip()
        harnesses = [options[index + 1] for index, value in enumerate(options[:-1]) if value == "--harness"]
        record_path = submission_path(home, task, args[1], sha, harnesses)
        prior = submission_record(record_path)
        if prior and prior["state"] in {"pending", "unknown"}:
            return reconcile_submission(code, env, root, home, task, record_path, prior, deadline)
        if prior and prior["state"] == "accepted":
            if prior.get("bridge_id") == bridge_id:
                return {"code": 0, "output": prior["farm_id"] + "\n"}
            return {"code": 1, "output": f"duplicate test-service submit refused: existing request {prior['farm_id']} was accepted\n"}
        try:
            rows = farm_requests(code, env, root, timeout=max(0.001, deadline - time.monotonic()))
        except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
            return {"code": 1, "output": f"refused: test-service submit not started; status preflight failed: {exc}\n"}
        existing = matching_requests(rows, args[1], task, sha, harnesses)
        if existing:
            return {"code": 1, "output": f"duplicate test-service submit refused: existing request {existing[-1].get('id')} is {existing[-1].get('state')}\n"}
        record = {"state": "pending", "project": args[1], "sha": sha, "harnesses": harnesses,
                  "bridge_id": bridge_id or "unavailable", "farm_id": None, "woke": False}
        save_submission(record_path, record)
        argv = [sys.executable, str(code / "fm-test-service.py"), "submit", args[1], str(root), sha, "--task", task, *options]
        try:
            farm_id, error = submit_acknowledgement(argv, root, env, deadline, record_path.with_suffix(".output"))
        except OSError as exc:
            record.update(state="refused", reason=str(exc))
            save_submission(record_path, record)
            return {"code": 1, "output": f"refused: farm client did not start: {exc}\n"}
        if farm_id:
            elapsed = round(time.monotonic() - started, 3)
            record.update(state="accepted", farm_id=farm_id, ack_seconds=elapsed)
            metric = {"at": datetime.now(timezone.utc).isoformat(), "project": args[1], "task": task,
                      "sha": sha, "harnesses": harnesses, "bridge_request_id": record["bridge_id"],
                      "farm_request_id": farm_id, "acknowledgement_seconds": elapsed}
            atomic(record_path.with_suffix(".ack.log"), (json.dumps(metric, sort_keys=True) + "\n").encode())
            save_submission(record_path, record)
            return {"code": 0, "output": farm_id + "\n"}
        # These messages are emitted by fm-test-service.py before it execs the
        # farm client. No remote submission could have started.
        if error and any(marker in error.lower() for marker in ("error: cannot bind submitting worker:",
                                                               "error: testfarm is not installed;",
                                                               "refused:", "rejected:", "phone gate needs")):
            record.update(state="refused", reason=error)
            save_submission(record_path, record)
            return {"code": 1, "output": f"refused: test-service submit: {error}\n"}
        if error:
            record["client_error"] = error
            save_submission(record_path, record)
        return reconcile_submission(code, env, root, home, task, record_path, record, deadline)
    elif op == "landing-queue":
        if not args or args[0] not in {"status", "ready", "receipt", "gate", "fail"}:
            fail("unsupported landing-queue action")
        if any(value in {"--project", "--task"} or value.startswith(("--project=", "--task=", "--receipt=", "--gate-receipt=")) for value in args):
            fail("landing-queue request override or compact receipt option is refused")
        for position, value in enumerate(args):
            if value in {"--receipt", "--gate-receipt"}:
                if position + 1 >= len(args):
                    fail("landing-queue receipt path is missing")
                if value == "--receipt":
                    args[position + 1] = inside_exchange(root, task, args[position + 1])
                else:
                    name, separator, receipt = args[position + 1].partition("=")
                    if not separator or not re.fullmatch(r"[A-Za-z0-9_-]+", name):
                        fail("invalid landing gate receipt")
                    args[position + 1] = name + "=" + inside_exchange(root, task, receipt)
        argv = [str(code / "fm-landing-queue.sh"), args[0], task, "--project", str(root), *args[1:]]
    else:
        fail("unsupported lane request")
    run = subprocess.run(argv, cwd=root, env=env, capture_output=True, text=True,
                         timeout=None if op in {"test-service", "addon-guard"} else COMMAND_TIMEOUT)
    output = (run.stdout + run.stderr)[:100_000]
    if op == "addon-guard" and args[0] in {"lane-rebase", "reset"}:
        branch = subprocess.run(["git", "branch", "--show-current"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=root, capture_output=True, text=True, check=True).stdout.strip()
        output += f"branch={branch} head={head}\n"
    return {"code": run.returncode, "output": output}


def task_lock(home, task):
    home = Path(home).resolve(strict=True)
    if not TASK.fullmatch(task):
        fail("invalid lane task id")
    return home, home / "state" / f".{task}.lane-output.lock"


def collect(home, task, root, answer=True):
    home, lock = task_lock(home, task)
    with lock.open("a+b") as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX if answer else fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"busy": True}
        return _collect(home, task, root, answer)


def serve(home, task, root):
    home, lock = task_lock(home, task)
    try:
        os.setsid()
    except OSError:
        pass
    with lock.open("a+b") as stream:
        try:
            fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"busy": True}
        root, box = exchange(root, task)
        plain_dir(box.parent)
        plain_dir(box)
        return {"answered": answer_requests(home, task, root, box)}


def _collect(home, task, root, answer):
    home = Path(home).resolve(strict=True)
    root, box = exchange(root, task)
    plain_dir(box.parent)
    plain_dir(box)
    state = home / "state"
    data = home / "data" / task
    plain_dir(state)
    data.mkdir(exist_ok=True)
    plain_dir(data)
    cursor_file = state / f"{task}.lane-output-cursor"
    if cursor_file.exists() or cursor_file.is_symlink():
        plain_file(cursor_file)
    cursor = json.loads(cursor_file.read_text()) if cursor_file.exists() else {"offset": 0, "files": {}}
    if not isinstance(cursor, dict) or not isinstance(cursor.get("offset"), int) or cursor["offset"] < 0 or not isinstance(cursor.get("files"), dict):
        fail("lane output cursor is malformed")
    for area in ("receipts", "captures"):
        source = box / area
        plain_dir(source)
        for file in source.rglob("*"):
            if file.is_dir():
                plain_dir(file)
                continue
            plain_file(file)
            relative = file.relative_to(box).as_posix()
            digest = hashlib.sha256(file.read_bytes()).hexdigest()
            if cursor["files"].get(relative) != digest:
                atomic(safe_destination(data, relative), file.read_bytes())
                if relative == "receipts/suite.receipt":
                    atomic(safe_destination(data, "suite.receipt"), file.read_bytes())
                cursor["files"][relative] = digest
    handoff = box / "phase-handoff.md"
    if handoff.exists():
        plain_file(handoff)
        digest = hashlib.sha256(handoff.read_bytes()).hexdigest()
        if cursor["files"].get(handoff.name) != digest:
            atomic(safe_destination(data, handoff.name), handoff.read_bytes())
            cursor["files"][handoff.name] = digest
    status = box / "status.log"
    if status.exists():
        plain_file(status)
        raw = status.read_bytes()
        offset = cursor["offset"]
        if len(raw) < offset:
            fail("lane status log shrank; refusing to lose or replay lines")
        end = raw.rfind(b"\n") + 1
        if end > offset:
            chunk = raw[offset:end]
            if b"\0" in chunk or any(len(line) > 8_192 for line in chunk.splitlines()):
                fail("lane status log contains an invalid line")
            status_target = state / f"{task}.status"
            if status_target.exists() or status_target.is_symlink():
                plain_file(status_target)
            with status_target.open("ab") as stream:
                stream.write(chunk)
            cursor["offset"] = end
    atomic(cursor_file, (json.dumps(cursor, sort_keys=True) + "\n").encode())
    if answer:
        answer_requests(home, task, root, box)
    return {"status_bytes": cursor["offset"], "files": len(cursor["files"]), "requests": len(list((box / "requests").glob("*.json")))}


def answer_requests(home, task, root, box):
    requests = box / "requests"
    responses = box / "responses"
    plain_dir(requests)
    plain_dir(responses)
    answered = 0
    for file in sorted(requests.glob("*.json")):
        plain_file(file)
        response = responses / file.name
        if response.exists():
            continue
        try:
            payload = json.loads(file.read_text())
            if not isinstance(payload, dict) or not isinstance(payload.get("op"), str) or not isinstance(payload.get("args"), list) or any(not isinstance(arg, str) for arg in payload["args"]):
                fail("invalid lane request")
            result = command(home, task, root, payload.get("op"), payload["args"], file.stem)
        except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
            result = {"code": 1, "output": f"lane request failed: {exc}\n"}
        atomic(response, (json.dumps(result) + "\n").encode())
        answered += 1
    return answered


def main():
    if len(sys.argv) < 2:
        fail(__doc__)
    verb = sys.argv[1]
    if Path(__file__).resolve().parent.parent.name == ".firstmate" and verb not in {"request", "lookup"}:
        fail("workspace copy supports request and lookup only")
    if verb == "lookup":
        if len(sys.argv) != 3:
            fail("lookup requires one request id")
        return lookup(Path(__file__).resolve().parent, sys.argv[2])
    if verb == "request":
        if len(sys.argv) < 3:
            fail("request requires an operation")
        return request(Path(__file__).resolve().parent, sys.argv[2], sys.argv[3:])
    if len(sys.argv) != 5 or verb not in {"prepare", "collect", "collect-only", "serve"}:
        fail(__doc__)
    home, task, root = sys.argv[2:]
    result = {"prepare": prepare, "collect": collect, "collect-only": lambda h, t, r: collect(h, t, r, False), "serve": serve}[verb](home, task, root)
    print(str(result) if isinstance(result, Path) else json.dumps(result))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"error: {error}", file=sys.stderr)
        sys.exit(1)
