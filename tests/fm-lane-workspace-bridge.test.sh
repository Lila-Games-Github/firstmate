#!/usr/bin/env bash
# Dispatch-shaped workspace exchange and lane brief behavior.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-lane-workspace-bridge)
repo="$tmp/repo"
worker="$tmp/worker"
home="$tmp/home"
mkdir -p "$repo" "$home/state" "$home/data"
git -C "$repo" init -q
git -C "$repo" config user.name Fixture
git -C "$repo" config user.email fixture@example.test
printf 'tracked\n' > "$repo/tracked.txt"
git -C "$repo" add tracked.txt
git -C "$repo" commit -qm base
landing=$(git -C "$repo" symbolic-ref --short HEAD)
target=$(git -C "$repo" rev-parse HEAD)
git -C "$repo" worktree add -qb lane "$worker"

bridge="$ROOT/bin/fm-lane-workspace-bridge.py"
python3 "$bridge" prepare "$home" sample "$worker" > "$tmp/prepared.json"
box="$worker/.firstmate/sample"
[ -f "$box/fm-lane-workspace-bridge.py" ] || fail "dispatch did not install the workspace request endpoint"
git -C "$worker" check-ignore -q "$box/fm-lane-workspace-bridge.py" || fail "exchange is not Git ignored"

printf 'phase: building - source\nworking: source arrived\n' > "$box/status.log"
printf 'handoff\n' > "$box/phase-handoff.md"
printf 'schema=fm-full-suite.v1\nsha=abc\nfailures=0\n' > "$box/receipts/suite.receipt"
printf 'capture\n' > "$box/captures/godot-after.png"
printf '%s\n' '{"op":"uid-collisions","args":["check","bad"]}' > "$box/requests/bad.json"
python3 "$bridge" collect "$home" sample "$worker" > "$tmp/collected.json"
cmp -s "$box/status.log" "$home/state/sample.status" || fail "status lines did not reach firstmate state"
cmp -s "$box/phase-handoff.md" "$home/data/sample/phase-handoff.md" || fail "handoff did not reach firstmate data"
cmp -s "$box/receipts/suite.receipt" "$home/data/sample/receipts/suite.receipt" || fail "receipt did not reach firstmate data"
cmp -s "$box/receipts/suite.receipt" "$home/data/sample/suite.receipt" || fail "suite receipt did not reach its canonical firstmate path"
cmp -s "$box/captures/godot-after.png" "$home/data/sample/captures/godot-after.png" || fail "capture did not reach firstmate data"
python3 - "$tmp/collected.json" "$box/requests/bad.json" "$box/responses/bad.json" <<'PY'
import json
import sys
result = json.load(open(sys.argv[1]))
assert result == {"status_bytes": 49, "files": 3, "requests": 1}, result
assert json.load(open(sys.argv[3]))["code"] == 1
assert json.load(open(sys.argv[2]))["args"] == ["check", "bad"]
PY
printf '%s\n' '{"op":"test-service","args":["submit","fixture-suite","--receipt","/etc/passwd"]}' > "$box/requests/outside.json"
python3 "$bridge" collect "$home" sample "$worker" > /dev/null
python3 - "$box/responses/outside.json" <<'PY'
import json
import sys
result = json.load(open(sys.argv[1]))
assert result["code"] == 1 and "outside its workspace exchange" in result["output"], result
PY
python3 "$bridge" collect "$home" sample "$worker" > /dev/null
[ "$(wc -l < "$home/state/sample.status")" -eq 2 ] || fail "collector replayed status lines"

(cd "$worker" && python3 .firstmate/sample/fm-lane-workspace-bridge.py request base-check "$landing" > "$tmp/base-check.out" 2>&1) &
request_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  # Earlier rejected requests remain in this fixture; wait for the new request.
  [ "$(find "$box/requests" -maxdepth 1 -name '[a-f0-9]*.json' | wc -l)" -ge 1 ] && break
  sleep 1
done
python3 "$bridge" collect "$home" sample "$worker" > /dev/null
wait "$request_pid" || fail "workspace helper base check failed: $(cat "$tmp/base-check.out")"
grep -q 'current:' "$tmp/base-check.out" || fail "workspace helper did not return the base verdict"
(cd "$worker" && python3 .firstmate/sample/fm-lane-workspace-bridge.py request uid-collisions check "$target" > "$tmp/uid.out" 2>&1) &
request_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(find "$box/requests" -maxdepth 1 -name '[a-f0-9]*.json' | wc -l)" -ge 2 ] && break
  sleep 1
done
python3 "$bridge" collect "$home" sample "$worker" > /dev/null
wait "$request_pid" || fail "workspace UID check failed: $(cat "$tmp/uid.out")"
python3 - "$tmp/uid.out" <<'PY'
import json
import sys
result = json.load(open(sys.argv[1]))
assert result["source_untracked_count"] == 0, result
assert result["source_target_tracked_count"] == 1, result
assert result["collision_count"] == 0, result
PY

ln -s "$tmp" "$box/captures/escape"
if python3 "$bridge" collect "$home" sample "$worker" > "$tmp/unsafe.out" 2>&1; then
  fail "collector accepted a symlinked capture"
fi
rm "$box/captures/escape"

# A live watcher answers a lane request on its next cycle, long before the slow
# check sweep that runs the lane poll's collect (pinned far away here).
watch_home="$tmp/watch-home"
mkdir -p "$watch_home/state" "$watch_home/data" "$watch_home/config"
python3 "$bridge" prepare "$watch_home" watched "$worker" > /dev/null
watched_box="$worker/.firstmate/watched"
printf 'kind=lane\nworktree=%s\nlanding_branch=%s\n' "$worker" "$landing" > "$watch_home/state/watched.meta"
(cd "$worker" && timeout 25 python3 .firstmate/watched/fm-lane-workspace-bridge.py request base-check "$landing" > "$tmp/watched.out" 2>&1) &
request_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(find "$watched_box/requests" -maxdepth 1 -name '*.json' | wc -l)" -ge 1 ] && break
  sleep 1
done
FM_HOME="$watch_home" FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  "$ROOT/bin/fm-watch-checkpoint.sh" --seconds 8 > "$tmp/watch.out" 2> "$tmp/watch.err" || true
wait "$request_pid" || fail "watcher left the lane request unanswered until the check sweep: $(cat "$tmp/watched.out")"
grep -q 'current:' "$tmp/watched.out" || fail "watcher-served request did not return the base verdict: $(cat "$tmp/watched.out")"
[ "$(find "$watched_box/requests" "$watched_box/responses" -maxdepth 1 -name '*.json' | wc -l)" -eq 0 ] \
  || fail "watcher-served request left exchange files behind"
if python3 "$bridge" serve "$watch_home" '../escape' "$worker" > "$tmp/serve-bad.out" 2>&1; then
  fail "serve accepted an invalid lane task id"
fi
grep -q 'invalid lane task id' "$tmp/serve-bad.out" || fail "serve refusal omitted its reason"

# The controller uses real bridge entry points while a delayed local farm
# client models the late answer; the request endpoint runs from a Git worktree.
late_code="$tmp/late-code"
mkdir -p "$late_code"
cp "$bridge" "$late_code/fm-lane-workspace-bridge.py"
cat > "$late_code/fm-test-service.py" <<'PY'
import json
import os
import sys
import time
from pathlib import Path

status = Path(os.environ["FAKE_FARM_STATUS"])
if sys.argv[1] == "status":
    if "--no-probe" in sys.argv:
        print("abc queued")
    elif sys.argv[2:] == ["--json"]:
        print(status.read_text())
    else:
        sys.exit(2)
elif sys.argv[1] == "submit":
    project, root, sha = sys.argv[2:5]
    task = sys.argv[sys.argv.index("--task") + 1]
    harnesses = [sys.argv[i + 1] for i, value in enumerate(sys.argv[:-1]) if value == "--harness"]
    status.write_text(json.dumps({"requests": [{"id": "farm-late-1", "project": project,
        "task": task, "original_sha": sha, "state": "running", "options": {"harnesses": harnesses}}]}))
    time.sleep(20)
    print("farm-late-1")
else:
    sys.exit(2)
PY
cat > "$late_code/fm-playbot-lanes.mjs" <<'JS'
import { execFileSync } from 'node:child_process';
await new Promise((resolve) => setTimeout(resolve, 3000));
execFileSync('git', ['rebase', process.argv.at(-1)]);
console.log('lane-rebase completed');
JS
late_home="$tmp/late-home"
mkdir -p "$late_home/state" "$late_home/data"
late_status="$tmp/late-status.json"
printf '%s\n' '{"requests":[]}' > "$late_status"
export FAKE_FARM_STATUS="$late_status"
python3 "$late_code/fm-test-service.py" status --json --no-probe > "$tmp/text-status.out"
python3 "$late_code/fm-test-service.py" status --json > "$tmp/json-status.out"
python3 - "$tmp/text-status.out" "$tmp/json-status.out" <<'PY'
import json
import sys
from pathlib import Path

try:
    json.loads(Path(sys.argv[1]).read_text())
except json.JSONDecodeError:
    pass
else:
    raise AssertionError("plain status unexpectedly parsed as JSON")
assert json.loads(Path(sys.argv[2]).read_text()) == {"requests": []}
PY
python3 "$late_code/fm-lane-workspace-bridge.py" prepare "$late_home" late "$worker" > /dev/null
late_box="$worker/.firstmate/late"
export FAKE_FARM_STATUS="$late_status" FM_LANE_REQUEST_WAIT=1
(cd "$worker" && python3 .firstmate/late/fm-lane-workspace-bridge.py request test-service submit fixture-suite --harness trace.sh --receipt .firstmate/late/receipts/suite.receipt > "$tmp/late-submit.out") &
submit_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(find "$late_box/requests" -maxdepth 1 -name '*.json' | wc -l)" -ge 1 ] && break
  sleep 1
done
python3 "$late_code/fm-lane-workspace-bridge.py" serve "$late_home" late "$worker" > "$tmp/late-serve.out" &
serve_pid=$!
# A poll collection must return while the farm client holds the task lock.
printf 'working: farm submit pending\n' > "$late_box/status.log"
for _ in $(seq 1 150); do
  grep -q 'farm-late-1' "$late_status" && break
  sleep 0.1
done
[ "$(grep -c 'farm-late-1' "$late_status")" -eq 1 ] || fail 'farm submit did not reach the delayed client'
timeout 3 python3 "$late_code/fm-lane-workspace-bridge.py" collect-only "$late_home" late "$worker" > "$tmp/collect-busy.out" \
  || fail 'poll collection blocked behind a farm submit'
grep -q '"busy": true' "$tmp/collect-busy.out" || fail 'poll collection did not report the held lock'
[ "$(find "$late_box/requests" -maxdepth 1 -name '*.json' | wc -l)" -ge 1 ] || fail 'busy poll lost the pending farm request'
# A serving lane keeps its own task lock while the farm submission waits.
# The real watcher must still answer another lane and refresh its beacon.
mkdir -p "$late_home/config"
python3 "$bridge" prepare "$late_home" other "$worker" > /dev/null
printf 'kind=lane\nworktree=%s\n' "$worker" > "$late_home/state/late.meta"
printf 'kind=lane\nworktree=%s\nlanding_branch=%s\n' "$worker" "$landing" > "$late_home/state/other.meta"
FM_HOME="$late_home" FM_POLL=0 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  "$ROOT/bin/fm-watch.sh" > "$tmp/late-watch.out" 2>&1 &
lane_watch_pid=$!
cleanup_lane_watch() {
  kill -TERM "$lane_watch_pid" 2>/dev/null || true
  wait "$lane_watch_pid" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup_lane_watch EXIT
(cd "$worker" && FM_LANE_REQUEST_WAIT=15 python3 .firstmate/other/fm-lane-workspace-bridge.py request base-check "$landing" > "$tmp/other-lane.out" 2>&1) &
other_pid=$!
wait "$other_pid" || fail "another lane waited behind the held lock: $(cat "$tmp/other-lane.out")"
grep -q 'current:' "$tmp/other-lane.out" || fail "another lane received no base verdict: $(cat "$tmp/other-lane.out")"
first_beat=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$late_home/state/.last-watcher-beat")
for _ in 1 2 3 4 5 6 7 8 9 10; do
  sleep 1
  last_beat=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$late_home/state/.last-watcher-beat")
  [ "$last_beat" -gt "$first_beat" ] && break
done
[ "$last_beat" -gt "$first_beat" ] || fail 'held lane stopped the watcher beacon'
kill -0 "$serve_pid" 2>/dev/null || fail 'held lane finished before the independent lane and beacon checks'
kill -TERM "$lane_watch_pid" 2>/dev/null || true
wait "$lane_watch_pid" 2>/dev/null || true
if wait "$submit_pid"; then
  fail "late submit claimed admission before its response"
fi
grep -q '^error: timed out waiting for lane test-service submit .*outcome unknown' "$tmp/late-submit.out" || fail "late submit lacked an explicit unknown-outcome timeout"
late_id=$(basename "$(find "$late_box/requests" -maxdepth 1 -name '*.json' | head -1)" .json)
wait "$serve_pid" || fail "late submit controller failed"
(cd "$worker" && python3 .firstmate/late/fm-lane-workspace-bridge.py lookup "$late_id") > "$tmp/late-result.out"
grep -q 'farm-late-1' "$tmp/late-result.out" || fail "late submit lookup lost the farm id"
sha=$(git -C "$worker" rev-parse HEAD)
export FM_LANE_REQUEST_WAIT=3
(cd "$worker" && python3 .firstmate/late/fm-lane-workspace-bridge.py request test-service lookup fixture-suite "$sha" > "$tmp/farm-lookup.out") &
lookup_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(find "$late_box/requests" -maxdepth 1 -name '*.json' | wc -l)" -ge 1 ] && break
  sleep 1
done
python3 "$late_code/fm-lane-workspace-bridge.py" serve "$late_home" late "$worker" > /dev/null
wait "$lookup_pid" || fail "task and SHA lookup failed"
grep -q 'farm-late-1' "$tmp/farm-lookup.out" || fail "task and SHA lookup lost the farm id: $(cat "$tmp/farm-lookup.out")"
(cd "$worker" && python3 .firstmate/late/fm-lane-workspace-bridge.py request test-service submit fixture-suite --harness trace.sh --receipt .firstmate/late/receipts/suite.receipt > "$tmp/duplicate.out") &
duplicate_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(find "$late_box/requests" -maxdepth 1 -name '*.json' | wc -l)" -ge 1 ] && break
  sleep 1
done
python3 "$late_code/fm-lane-workspace-bridge.py" serve "$late_home" late "$worker" > /dev/null
if wait "$duplicate_pid"; then
  fail "duplicate submit succeeded"
fi
grep -q 'existing request farm-late-1' "$tmp/duplicate.out" || fail "duplicate submit was not refused with farm id"
export FM_LANE_REQUEST_WAIT=1
(cd "$worker" && python3 .firstmate/late/fm-lane-workspace-bridge.py request addon-guard lane-rebase "$landing" > "$tmp/late-rebase.out") &
rebase_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ "$(find "$late_box/requests" -maxdepth 1 -name '*.json' | wc -l)" -ge 1 ] && break
  sleep 1
done
python3 "$late_code/fm-lane-workspace-bridge.py" serve "$late_home" late "$worker" > "$tmp/rebase-serve.out" &
serve_pid=$!
wait "$rebase_pid" || fail "late rebase reported failure"
grep -q '^pending: lane request ' "$tmp/late-rebase.out" || fail "late rebase lacked pending lookup"
rebase_id=$(basename "$(find "$late_box/requests" -maxdepth 1 -name '[a-f0-9]*.json' | head -1)" .json)
wait "$serve_pid" || fail "late rebase controller failed"
(cd "$worker" && python3 .firstmate/late/fm-lane-workspace-bridge.py lookup "$rebase_id") > "$tmp/rebase-result.out"
grep -q "branch=lane head=$sha" "$tmp/rebase-result.out" || fail "late rebase lookup omitted final branch and head"
unset FAKE_FARM_STATUS FM_LANE_REQUEST_WAIT

# Submit shapes go through the real controller with an offline farm client.
shape_code="$tmp/shape-code"
mkdir -p "$shape_code"
cp "$bridge" "$shape_code/fm-lane-workspace-bridge.py"
cat > "$shape_code/fm-test-service.py" <<'PY'
import json
import os
import sys
import time
from pathlib import Path

if sys.argv[1:] == ["status", "--json"]:
    print('{"requests": []}')
elif sys.argv[1] == "submit":
    if os.environ.get("FAKE_FARM_REFUSE"):
        print("refused: phone gate needs a passed full suite on the exact commit", file=sys.stderr)
        sys.exit(1)
    time.sleep(float(os.environ.get("FAKE_FARM_DELAY", "0")))
    with Path(os.environ["FAKE_FARM_LOG"]).open("a") as output:
        output.write(json.dumps(sys.argv[2:]) + "\n")
    print("offline-request")
else:
    sys.exit(2)
PY
shape_home="$tmp/shape-home"
mkdir -p "$shape_home/state" "$shape_home/data"
python3 "$shape_code/fm-lane-workspace-bridge.py" prepare "$shape_home" shape "$worker" > /dev/null
shape_box="$worker/.firstmate/shape"
printf 'suite receipt\n' > "$shape_box/receipts/suite.receipt"
export FAKE_FARM_LOG="$tmp/shape-submits.jsonl"
python3 - "$shape_code/fm-lane-workspace-bridge.py" "$shape_home" "$worker" "$shape_box" "$FAKE_FARM_LOG" <<'PY'
import json
import shutil
import subprocess
import sys
from pathlib import Path

bridge, home, worker, box, log = sys.argv[1:]
box, log = Path(box), Path(log)
receipt = ".firstmate/shape/receipts/suite.receipt"
cases = [
    ("no_options", ["submit", "fixture-suite"], True, None),
    ("harness_only", ["submit", "fixture-suite", "--harness", "trace.sh"], True, None),
    ("phone_only", ["submit", "fixture-suite", "--device-gate", "any"], True, None),
    ("optional_receipt", ["submit", "fixture-suite", "--harness", "trace.sh", "--receipt", receipt], True, None),
    ("suite_receipt", ["submit", "fixture-suite", "--suite", "--receipt", receipt], True, None),
    ("suite_missing", ["submit", "fixture-suite", "--suite"], False, "one workspace receipt"),
    ("receipt_duplicate", ["submit", "fixture-suite", "--suite", "--receipt", receipt, "--receipt", receipt], False, "one workspace receipt"),
    ("receipt_missing_path", ["submit", "fixture-suite", "--suite", "--receipt"], False, "receipt path is missing"),
    ("receipt_compact", ["submit", "fixture-suite", "--suite", "--receipt=" + receipt], False, "compact receipt option is refused"),
    ("receipt_escape", ["submit", "fixture-suite", "--suite", "--receipt", "/etc/passwd"], False, "outside its workspace exchange"),
    ("task_override", ["submit", "fixture-suite", "--harness", "trace.sh", "--task", "other"], False, "request override"),
    ("project_override", ["submit", "fixture-suite", "--harness", "trace.sh", "--project=other"], False, "request override"),
]
accepted = 0
refused = 0
for name, args, valid, reason in cases:
    # Each shape is an independent submission, rather than a retry of the
    # previous shape for the same task and exact commit.
    shutil.rmtree(Path(home) / "state" / "lane-submissions", ignore_errors=True)
    (box / "requests" / f"{name}.json").write_text(json.dumps({"op": "test-service", "args": args}))
    subprocess.run([sys.executable, bridge, "serve", home, "shape", worker], check=True, capture_output=True, text=True)
    response = json.loads((box / "responses" / f"{name}.json").read_text())
    if valid:
        assert response == {"code": 0, "output": "offline-request\n"}, (name, response)
        accepted += 1
    else:
        assert response["code"] == 1 and reason in response["output"], (name, response)
        refused += 1
forwards = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
assert len(forwards) == accepted == 5, forwards
assert refused == 7, refused
assert all("--receipt" not in forwarded for forwarded in forwards[:3]), forwards
assert all(forwarded[-2:] == ["--receipt", str(box / "receipts/suite.receipt")] for forwarded in forwards[3:]), forwards
assert accepted + refused == len(cases) == 12
print(f"offline submit shapes: source={len(cases)}, observed={accepted + refused}, accepted={accepted}, refused={refused}; suite_missing rejected")
PY
python3 - "$shape_code/fm-lane-workspace-bridge.py" "$shape_home" "$worker" "$shape_box" "$FAKE_FARM_LOG" <<'PY'
import os
import subprocess
import sys
import time
from pathlib import Path

bridge, home, worker, box, log = sys.argv[1:]
box, log = Path(box), Path(log)
endpoint = box / "fm-lane-workspace-bridge.py"

def request(args, wait, delay=None, answer=True):
    env = dict(os.environ, FM_LANE_REQUEST_WAIT=str(wait))
    if delay is not None:
        env["FAKE_FARM_DELAY"] = str(delay)
    prior = {path.name for path in (box / "requests").glob("*.json")}
    process = subprocess.Popen([sys.executable, str(endpoint), "request", "test-service", *args],
                               cwd=worker, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    deadline = time.monotonic() + 3
    new = []
    while time.monotonic() < deadline:
        new = [path for path in (box / "requests").glob("*.json") if path.name not in prior]
        if new:
            break
        time.sleep(0.02)
    assert len(new) == 1, new
    if answer:
        subprocess.run([sys.executable, bridge, "serve", home, "shape", worker],
                       env=env, check=True, capture_output=True, text=True)
    stdout, stderr = process.communicate(timeout=6)
    return process.returncode, stdout, stderr, new[0]

code, output, error, refused_file = request(["submit", "fixture-suite", "--suite"], 3)
assert code == 1 and output == "lane request failed: test-service request needs one workspace receipt\n", (code, output, error)
assert not refused_file.exists(), refused_file
os.environ["FAKE_FARM_REFUSE"] = "1"
code, output, error, farm_refused_file = request(["submit", "fixture-suite", "--device-gate", "phone"], 4)
assert code == 1 and output.startswith("refused:") and "phone gate needs a passed full suite on the exact commit" in output and "unknown" not in output, (code, output, error)
assert not farm_refused_file.exists(), farm_refused_file
os.environ.pop("FAKE_FARM_REFUSE")
code, output, error, accepted_file = request(["submit", "fixture-suite", "--harness", "trace.sh"], 4, delay=1)
assert code == 0 and output == "offline-request\n", (code, output, error)
assert not accepted_file.exists(), accepted_file
before = len(log.read_text().splitlines())
code, output, error, timed_out_file = request(["submit", "fixture-suite", "--device-gate", "any"], 0.2, answer=False)
assert code == 1 and "timed out" in output and "outcome unknown" in output and "pending:" not in output, (code, output, error)
assert timed_out_file.exists(), timed_out_file
assert timed_out_file.stem in output, output
subprocess.run([sys.executable, bridge, "serve", home, "shape", worker], check=True, capture_output=True, text=True)
looked_up = subprocess.run([sys.executable, str(endpoint), "lookup", timed_out_file.stem],
                           cwd=worker, check=True, capture_output=True, text=True)
assert looked_up.stdout == "offline-request\n" and not timed_out_file.exists(), looked_up
assert len(log.read_text().splitlines()) == before + 1, "timeout recovery duplicated farm submit"
print("request command: source=4, observed=4; prompt and farm refusals surfaced, delayed farm ID returned, timeout failed and lookup recovered once")
PY
unset FAKE_FARM_LOG

mkdir -p "$tmp/testfarm/compat"
cat > "$tmp/testfarm/compat/fm-test-service.py" <<'PY'
#!/usr/bin/env python3
import sys
if sys.argv[1:2] == ["project-for-repo"]:
    print("fixture-suite")
else:
    sys.exit(2)
PY
for mode in local-only direct-PR no-mistakes; do
  FM_HOME="$home" TESTFARM_CHECKOUT="$tmp/testfarm" "$ROOT/bin/fm-brief.sh" "brief-$mode" fixture --mode "$mode" --lane --landing-branch main --no-template fixture > /dev/null
  file="$home/data/brief-$mode/brief.md"
  if grep -F "$tmp" "$file" >/dev/null || grep -F "$ROOT" "$file" >/dev/null; then
    fail "$mode lane brief named a path outside its workspace"
  fi
  grep -F 'send its exact ticket IDs and candidate PR URLs to firstmate' "$file" >/dev/null \
    || fail "$mode lane brief omitted the workspace-safe landed-ticket request"
  python3 - "$file" <<'PY' || fail "$mode lane brief contains an absolute filesystem path"
import pathlib
import re
import sys
text = pathlib.Path(sys.argv[1]).read_text()
text = re.sub(r"https?://\S+", "", text)
text = text.replace("$(git rev-parse --show-toplevel)/.firstmate/", ".firstmate/")
absolute = r"(?<![\w/])/(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]*"
assert re.search(absolute, "Read /var/private/reference before dispatch")
assert not re.search(absolute, text)
PY
  grep -q "\.firstmate/brief-$mode/status.log" "$file" || fail "$mode lane brief lacks its workspace status path"
  grep -q 'request test-service submit fixture-suite' "$file" || fail "$mode lane brief omitted its workspace service request"
  if [ "$mode" = direct-PR ]; then
    grep -q 'request test-service lookup <project> <full-sha>' "$file" || fail "lane brief omitted the farm lookup path"
  fi
done
if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-herdr fixture --mode direct-PR --lane --landing-branch main --herdr-lab --no-template fixture > "$tmp/herdr.out" 2>&1; then
  fail "lane brief allowed an outside-workspace Herdr helper"
fi
grep -q 'workspace exchange' "$tmp/herdr.out" || fail "Herdr refusal omitted the workspace reason"

pass "lane workspace exchange: late submit and rebase answers remain discoverable; active duplicate refused with farm id; base, UID, watcher, safety, and lane brief paths pass"
