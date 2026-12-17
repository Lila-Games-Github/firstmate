#!/usr/bin/env bash
# End-to-end bridge acknowledgement against an isolated, controlled farm client.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-lane-farm-ack)
mkdir -p "$tmp/code" "$tmp/home/state" "$tmp/home/data" "$tmp/repo"
cp "$ROOT/bin/fm-lane-workspace-bridge.py" "$tmp/code/fm-lane-workspace-bridge.py"
ln -s "$ROOT/bin/fm-wake-lib.sh" "$tmp/code/fm-wake-lib.sh"
cat > "$tmp/code/fm-test-service.py" <<'PY'
import json
import os
import signal
import sys
import time
from pathlib import Path

rows = Path(os.environ["FAKE_ROWS"])
calls = Path(os.environ["FAKE_CALLS"])
mode = os.environ["FAKE_MODE"]
if sys.argv[1:] == ["status", "--json"]:
    if mode == "unavailable":
        sys.exit("farm status unavailable")
    if mode == "slow_status":
        time.sleep(3)
    print(json.dumps({"requests": json.loads(rows.read_text())}))
elif sys.argv[1] == "submit":
    if mode == "nonadmit":
        sys.exit("error: cannot bind submitting worker: fixture unavailable")
    with calls.open("a") as output:
        output.write("submit\n")
    project, root, sha = sys.argv[2:5]
    task = sys.argv[sys.argv.index("--task") + 1]
    harnesses = [sys.argv[i + 1] for i, flag in enumerate(sys.argv[:-1]) if flag == "--harness"]
    row = {"id": "farm-accepted", "project": project, "task": task,
           "original_sha": sha, "state": "running", "options": {"harnesses": harnesses}}
    if mode in ("lost", "ack_receipt", "delayed"):
        if mode != "delayed":
            rows.write_text(json.dumps([row]))
        if mode == "lost":
            time.sleep(30)
        else:
            print("farm-accepted", flush=True)
            if mode == "ack_receipt":
                time.sleep(2)
                Path(os.environ["FAKE_RECEIPT"]).write_text("receipt complete\n")
    elif mode == "never":
        time.sleep(30)
    else:
        print("farm-accepted", flush=True)
else:
    sys.exit(2)
PY
git -C "$tmp/repo" init -q
git -C "$tmp/repo" config user.name Fixture
git -C "$tmp/repo" config user.email fixture@example.test
printf 'base\n' > "$tmp/repo/file"
git -C "$tmp/repo" add file
git -C "$tmp/repo" commit -qm base

python3 - "$tmp" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import time

base = Path(sys.argv[1])
code = base / "code" / "fm-lane-workspace-bridge.py"
home = base / "home"
root = base / "repo"
sha = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()
rows = base / "rows.json"
calls = base / "calls.log"
wakes = home / "state" / ".wake-queue"
rows.write_text("[]")
calls.write_text("")
wakes.write_text("")
env = dict(os.environ, FAKE_ROWS=str(rows), FAKE_CALLS=str(calls),
           FM_LANE_SUBMIT_ACK_LIMIT="0.8", FM_LANE_REQUEST_WAIT="3", FAKE_RECEIPT=str(base / "receipt"))

def box(task):
    subprocess.run([sys.executable, code, "prepare", home, task, root], check=True, capture_output=True, env=env)
    return root / ".firstmate" / task

def serve(task, ident, mode, args=None):
    env["FAKE_MODE"] = mode
    exchange = root / ".firstmate" / task
    (exchange / "requests" / (ident + ".json")).write_text(json.dumps({"op": "test-service", "args": args or ["submit", "fixture", "--harness", "trace.sh"]}))
    started = time.monotonic()
    result = subprocess.run([sys.executable, code, "serve", home, task, root], env=env, capture_output=True, text=True, timeout=4)
    assert result.returncode == 0, result.stderr
    answer = json.loads((exchange / "responses" / (ident + ".json")).read_text())
    return answer, time.monotonic() - started

def submit_count():
    return len(calls.read_text().splitlines())

# No farm answer: controller and lock return before the caller deadline.
box("never")
answer, elapsed = serve("never", "a" * 32, "never")
assert answer["code"] == 1 and "unknown" in answer["output"] and elapsed < 2, (answer, elapsed)
assert len(wakes.read_text().splitlines()) == 1
answer, _ = serve("never", "b" * 32, "never")
assert answer["code"] == 1 and submit_count() == 1 and len(wakes.read_text().splitlines()) == 1

# The copied worker endpoint receives the controller's unknown answer inside
# its original local wait, including the bridge ID and farm lookup evidence.
exchange = box("worker")
env["FAKE_MODE"] = "never"
worker_request = subprocess.Popen([sys.executable, exchange / "fm-lane-workspace-bridge.py", "request",
                                   "test-service", "submit", "fixture", "--harness", "trace.sh"],
                                  cwd=root, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
deadline = time.monotonic() + 2
while time.monotonic() < deadline and not list((exchange / "requests").glob("*.json")):
    time.sleep(0.02)
assert len(list((exchange / "requests").glob("*.json"))) == 1
started = time.monotonic()
controller = subprocess.run([sys.executable, code, "serve", home, "worker", root], env=env,
                            capture_output=True, text=True, timeout=3)
worker_output, worker_error = worker_request.communicate(timeout=3)
assert controller.returncode == 0 and worker_request.returncode == 1, (controller.stderr, worker_error)
assert "unknown:" in worker_output and "bridge request" in worker_output and "farm status" in worker_output
assert time.monotonic() - started < 2 and submit_count() == 2

# Accepted with lost acknowledgement: a later status observation adopts its ID.
rows.write_text("[]")
box("lost")
answer, _ = serve("lost", "c" * 32, "lost")
assert answer["code"] == 1 and "unknown" in answer["output"]
assert submit_count() == 3
answer, _ = serve("lost", "d" * 32, "lost")
assert answer == {"code": 0, "output": "farm-accepted\n"} and submit_count() == 3, answer

# An empty or unavailable lookup never authorizes another submit.
rows.write_text("[]")
box("empty")
answer, _ = serve("empty", "e" * 32, "never")
assert answer["code"] == 1
answer, _ = serve("empty", "f" * 32, "unavailable")
assert answer["code"] == 1 and submit_count() == 4

# Preflight is inside the acknowledgement budget and cannot start a submit.
box("slow")
answer, elapsed = serve("slow", "1" * 32, "slow_status")
assert answer["code"] == 1 and elapsed < 2 and submit_count() == 4, (answer, elapsed)
assert "timed out" in answer["output"]
answer, _ = serve("slow", "4" * 32, "normal")
assert answer == {"code": 0, "output": "farm-accepted\n"} and submit_count() == 5

# A local binding refusal is a definitive non-admission from the real shim's
# pre-exec path; correcting it permits a new attempt for the same identity.
rows.write_text("[]")
box("nonadmit")
answer, _ = serve("nonadmit", "a" * 32, "nonadmit")
assert answer["code"] == 1 and "refused" in answer["output"] and submit_count() == 5
answer, _ = serve("nonadmit", "b" * 32, "normal")
assert answer == {"code": 0, "output": "farm-accepted\n"} and submit_count() == 6

# A later visible row reconciles an earlier empty lookup without resubmission.
rows.write_text("[]")
box("delayed")
answer, _ = serve("delayed", "5" * 32, "never")
assert answer["code"] == 1 and submit_count() == 7
rows.write_text(json.dumps([{"id": "farm-delayed", "project": "fixture", "task": "delayed",
    "original_sha": sha, "state": "queued", "options": {"harnesses": ["trace.sh"]}}]))
answer, _ = serve("delayed", "6" * 32, "normal")
assert answer == {"code": 0, "output": "farm-delayed\n"} and submit_count() == 7

# A killed controller leaves a durable intent. A following serve adopts the
# farm's row and never repeats the submit.
rows.write_text("[]")
box("interrupted")
exchange = root / ".firstmate" / "interrupted"
interrupted_id = "7" * 32
(exchange / "requests" / (interrupted_id + ".json")).write_text(json.dumps({"op": "test-service", "args": ["submit", "fixture", "--harness", "trace.sh"]}))
env["FAKE_MODE"] = "lost"
env["FM_LANE_SUBMIT_ACK_LIMIT"] = "5"
controller = subprocess.Popen([sys.executable, code, "serve", home, "interrupted", root], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
deadline = time.monotonic() + 2
while time.monotonic() < deadline and submit_count() < 8:
    time.sleep(0.02)
assert submit_count() == 8
controller.terminate()
controller.communicate(timeout=2)
env["FM_LANE_SUBMIT_ACK_LIMIT"] = "0.8"
answer, _ = serve("interrupted", "8" * 32, "normal")
original = json.loads((exchange / "responses" / (interrupted_id + ".json")).read_text())
assert original == {"code": 0, "output": "farm-accepted\n"}, original
assert answer["code"] == 1 and "farm-accepted" in answer["output"] and submit_count() == 8, answer

# Collect waits for a serving submit under the shared task lock and returns
# without executing a second copy of that request.
rows.write_text("[]")
box("concurrent")
exchange = root / ".firstmate" / "concurrent"
concurrent_id = "9" * 32
(exchange / "requests" / (concurrent_id + ".json")).write_text(json.dumps({"op": "test-service", "args": ["submit", "fixture", "--harness", "trace.sh"]}))
env["FAKE_MODE"] = "never"
controller = subprocess.Popen([sys.executable, code, "serve", home, "concurrent", root], env=env,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)
deadline = time.monotonic() + 2
while time.monotonic() < deadline and submit_count() < 9:
    time.sleep(0.02)
assert submit_count() == 9
collected = subprocess.run([sys.executable, code, "collect", home, "concurrent", root], env=env,
                           capture_output=True, text=True, timeout=3)
controller.communicate(timeout=2)
assert collected.returncode == 0 and submit_count() == 9, collected.stderr
assert json.loads((exchange / "responses" / (concurrent_id + ".json")).read_text())["code"] == 1

# An acknowledged client continues its receipt wait after the bridge exits.
box("receipt")
answer, elapsed = serve("receipt", "2" * 32, "ack_receipt", ["submit", "fixture", "--harness", "trace.sh", "--suite", "--receipt", ".firstmate/receipt/receipts/suite.receipt"])
assert answer == {"code": 0, "output": "farm-accepted\n"} and elapsed < 1, (answer, elapsed)
metrics = list((home / "state" / "lane-submissions").glob("receipt-*.ack.log"))
assert len(metrics) == 1, metrics
metric = json.loads(metrics[0].read_text())
assert metric["bridge_request_id"] == "2" * 32 and metric["farm_request_id"] == "farm-accepted", metric
assert metric["project"] == "fixture" and metric["task"] == "receipt" and metric["sha"] == sha, metric
assert metric["harnesses"] == ["trace.sh"] and 0 < metric["acknowledgement_seconds"] < 1, metric
deadline = time.monotonic() + 4
while time.monotonic() < deadline and not (base / "receipt").exists():
    time.sleep(0.1)
assert (base / "receipt").read_text() == "receipt complete\n"

# A missing response is rebuilt from the accepted record for that bridge ID.
exchange = root / ".firstmate" / "receipt"
(exchange / "responses" / ("2" * 32 + ".json")).unlink()
env["FAKE_MODE"] = "ack_receipt"
subprocess.run([sys.executable, code, "collect", home, "receipt", root], env=env, check=True, capture_output=True)
assert json.loads((exchange / "responses" / ("2" * 32 + ".json")).read_text()) == answer
assert submit_count() == 10

# Malformed answer files are named and retained by the workspace endpoint.
bad = "3" * 32
(exchange / "responses" / (bad + ".json")).write_text('{"code":true,"output":"bad"}')
result = subprocess.run([sys.executable, exchange / "fm-lane-workspace-bridge.py", "lookup", bad],
                        env=env, capture_output=True, text=True)
assert result.returncode == 1 and bad + ".json" in result.stderr and "invalid lane answer file" in result.stderr
assert (exchange / "responses" / (bad + ".json")).exists()

print("fixture: never-answer, worker endpoint response, lost acknowledgement, empty/unavailable lookup, slow preflight, definitive non-admission retry, delayed visibility, interrupted controller, concurrent collect/serve, receipt continuation, lost response, answer validation: 12/12")
print(f"fixture: submit calls={submit_count()}, supervisor wakes={len(wakes.read_text().splitlines())}")
PY
