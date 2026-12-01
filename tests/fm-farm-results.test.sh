#!/usr/bin/env bash
# tests/fm-farm-results.test.sh - firstmate pulls finished farm results itself.
#
# Drives the real bin/fm-farm-results.py sweep against a stand-in `testfarm
# status --json` and the real bin/fm-send.sh (shell inbox and Playbot lane
# planes), and pins:
#   1. A result with no delivery hook reaches its task once, with the farm's
#      exact completion body, and a repeat sweep sends nothing more.
#   2. De-duplication against the hook: a result the hook already delivered,
#      with the same body or a differing one, is never sent again, and a hooked
#      result waits out the grace before the sweep delivers it.
#   3. A result the task has moved past (it already holds the result of a request
#      submitted after this one finished) is never delivered late, while
#      requests that ran side by side are both delivered; a lane task receives
#      its result through the lane chat exactly once.
#   4. Known-bad requests are never delivered: another home's request, a task
#      with no record here, a malformed task label, and history finished before
#      the home's first sweep.
#   5. Open requests for this home's tasks are written to the open-request file,
#      an unreadable farm leaves it untouched, and a failed send is reported
#      once and retried silently.
#   6. bin/fm-test-service.py submit refuses a request with no task label (or a
#      malformed one) before the farm sees it, and passes labeled submits and
#      other commands through unchanged.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_test_require_node "fm-farm-results"

SWEEP="$ROOT/bin/fm-farm-results.py"
SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-farm-results)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

FAKE_TOOL="$TMP_ROOT/fake-lanes.mjs"
cat >"$FAKE_TOOL" <<'JS'
import fs from "node:fs";
const input = fs.readFileSync(0, "utf8");
fs.appendFileSync(process.env.FAKE_LANES_LOG, JSON.stringify(JSON.parse(input)) + "\n");
if (process.env.FAKE_LANES_DELAY) await new Promise(resolve => setTimeout(resolve, Number(process.env.FAKE_LANES_DELAY)));
const value = { thread: {}, delivery: { state: process.env.FAKE_LANES_VERDICT || "delivered" } };
console.log(JSON.stringify({ content: [{ type: "text", text: JSON.stringify(value) }], structuredContent: value }));
JS

setup_case() { # <name> -> case dir with shell task t1, lane task lane1, a fake farm, and an old baseline
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/fakebin" "$dir/farm-state"
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  fm_write_meta "$dir/home/state/lane1.meta" "kind=lane" "playbot_project=project_abc" \
    "playbot_workspace=ws_123" "playbot_thread=chat-lane-1" "mode=local-only"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/fakebin/tmux"
  cat >"$dir/fakebin/testfarm" <<'SH'
#!/usr/bin/env bash
[ -z "${FAKE_FARM_EXIT:-}" ] || exit "$FAKE_FARM_EXIT"
cat "$FAKE_FARM_JSON"
SH
  chmod +x "$dir/fakebin/tmux" "$dir/fakebin/testfarm"
  # Under the minimum-runtime consumer, every bash shebang resolves to stock Bash.
  [ -z "${FM_STOCK_BASH_BIN:-}" ] || ln -s "$FM_STOCK_BASH_BIN" "$dir/fakebin/bash"
  printf '%s\n' "$(( $(date +%s) - 86000 ))" >"$dir/home/state/.farm-results-baseline"
  : >"$dir/lanes.log"
  printf '%s\n' "$dir"
}

# farm <case-dir> <row-spec>... : writes the fake status JSON. A row spec is
# id:task:state:finished-seconds-ago:hook(0|1)[:home[:submitted-seconds-ago]]; finished
# "-" means not finished, an empty home means this case's home, and submitted defaults to 4000.
farm() {
  local dir=$1
  shift
  python3 -I - "$dir" "$@" >"$dir/farm.json" <<'PY'
import json, sys, time
dir, specs = sys.argv[1], sys.argv[2:]
now = time.time()
rows = []
for spec in specs:
    rid, task, state, ago, hook, *rest = spec.split(":")
    opts = {"task": task}
    if hook == "1":
        opts["home"] = rest[0] if rest and rest[0] else dir + "/home"
        opts["notify"] = {"command": ["/bin/true"], "env": {}}
    rows.append({"id": rid, "task": task, "state": state, "sha": "a" * 40, "original_sha": "a" * 40,
                 "error": "suite: 2 failed\nmore" if state == "failed" else None,
                 "submitted": now - int(rest[1] if len(rest) > 1 else 4000), "finished": None if ago == "-" else now - int(ago), "options": opts})
print(json.dumps({"schema": "fm-test-service.v1", "requests": rows}))
PY
}

run_sweep() { # <case-dir> [env...]
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    FM_TEST_SERVICE_STATE="$dir/farm-state" FAKE_FARM_JSON="$dir/farm.json" \
    FM_PLAYBOT_LANES_TOOL="$FAKE_TOOL" FAKE_LANES_LOG="$dir/lanes.log" FM_SEND_SETTLE=0 FM_SEND_PROOF_WAIT_SECS=0 \
    "$@" python3 "$SWEEP" sweep --force >"$dir/out" 2>"$dir/err"
}

hook_send() { # <case-dir> <task> <text>: the farm hook's own fm-send call
  local rc=0
  env PATH="$1/fakebin:$PATH" FM_HOME="$1/home" FM_STATE_OVERRIDE="$1/home/state" FM_SEND_SETTLE=0 FM_SEND_PROOF_WAIT_SECS=0 \
    FM_SEND_IDEMPOTENT=1 FM_PLAYBOT_LANES_TOOL="$FAKE_TOOL" FAKE_LANES_LOG="$1/lanes.log" \
    "$SEND" "$2" "$3" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]
}

records() { # <case-dir> <task>: count of inbox records, pending and handled
  find "$1/home/state/$2.inbox" -name '*.msg' -type f 2>/dev/null | wc -l | tr -d ' '
}

expected_body() { # <request-id> <state> <receipt> <first-failure>
  printf 'Test service completion: request=%s state=%s sha=%s receipt=%s\nfirst_failure=%s\nResume this request'"'"'s work using this result; do not resubmit or poll it.' \
    "$1" "$2" "$(printf 'a%.0s' $(seq 40))" "$3" "$4"
}

test_unhooked_result_delivered_once() {
  local dir rc body
  dir=$(setup_case unhooked)
  farm "$dir" "r1:t1:failed:30:0"
  run_sweep "$dir"
  rc=$?
  expect_code 0 "$rc" "sweep should succeed: $(cat "$dir/err")"
  [ "$(records "$dir" t1)" = 1 ] || fail "an unhooked result should land in its task inbox once, got $(records "$dir" t1)"
  # A child shell, so the sourced library's own variables never shadow this test's.
  body=$(bash -c '. "$1" && fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$dir/home/state/t1.inbox/001.msg")
  assert_equals "$(expected_body r1 failed - 'suite: 2 failed')" "$body" "the sweep must send the farm's exact completion body"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "a repeat sweep must not deliver the same result twice"
  mkdir -p "$dir/home/state/t1.inbox/handled"
  mv "$dir/home/state/t1.inbox/001.msg" "$dir/home/state/t1.inbox/handled/"
  rm -f "$dir/home/state/.farm-results-delivered"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "an acknowledged result must not be redelivered even without the sweep ledger"
  [ ! -s "$dir/out" ] || fail "a delivered result should print nothing: $(cat "$dir/out")"
  pass "fm-farm-results: an unhooked result reaches its task once with the farm's exact body"
}

test_dedup_against_hook() {
  local dir
  dir=$(setup_case dedup-same)
  farm "$dir" "r2:t1:passed:300:1"
  hook_send "$dir" t1 "$(expected_body r2 passed - -)" || fail "the hook's own send should succeed"
  rm -f "$dir/home/state/.farm-results-delivered"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "a result the hook delivered must not be sent again, got $(records "$dir" t1)"

  dir=$(setup_case dedup-differs)
  farm "$dir" "r3:t1:passed:300:1"
  hook_send "$dir" t1 "Test service completion: request=r3 state=passed sha=x receipt=/moved/elsewhere" ||
    fail "the hook's own send should succeed"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "a hook delivery with a differing body must still block a second delivery"

  dir=$(setup_case grace)
  farm "$dir" "r4:t1:passed:10:1"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 0 ] || fail "a hooked result inside its grace must be left to the hook"
  run_sweep "$dir" FM_FARM_RESULTS_GRACE=0
  [ "$(records "$dir" t1)" = 1 ] || fail "a hooked result past its grace that the hook never delivered must be delivered"
  hook_send "$dir" t1 "$(expected_body r4 passed - -)"
  [ "$(records "$dir" t1)" = 1 ] || fail "a late hook delivery of the same result must collapse into the sweep's record"
  pass "fm-farm-results: hook deliveries are never duplicated, and a missed hook is covered after its grace"
}

test_superseded_result_not_delivered() {
  local dir
  dir=$(setup_case superseded)
  # s-old finished 3000s ago; the task already holds s-new, submitted 2000s ago.
  farm "$dir" "s-old:t1:failed:3000:0::3500" "s-new:t1:passed:1000:1::2000"
  hook_send "$dir" t1 "$(expected_body s-new passed - -)" || fail "the hook's own send should succeed"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "a result the task has moved past must not be delivered late"

  dir=$(setup_case side-by-side)
  # p-a and p-b ran together: p-b (submitted later) is already held, p-a finished after p-b was submitted.
  farm "$dir" "p-a:t1:passed:100:0::3000" "p-b:t1:passed:1000:1::2000"
  hook_send "$dir" t1 "$(expected_body p-b passed - -)" || fail "the hook's own send should succeed"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 2 ] || fail "requests that ran side by side must both be delivered"

  dir=$(setup_case two-unheld)
  # Neither is held: the newer is delivered and settles the older it supersedes.
  farm "$dir" "u-old:t1:failed:3000:0::3500" "u-new:t1:passed:100:0::2000"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "only the newer of two sequential unheld results should be delivered"
  assert_contains "$(cat "$dir"/home/state/t1.inbox/*.msg)" "request=u-new " "the newer result should be the one delivered"
  pass "fm-farm-results: a result the task has moved past is settled unsent, side-by-side results both arrive"
}

test_lane_result_delivered_once() {
  local dir
  dir=$(setup_case lane)
  farm "$dir" "r5:lane1:passed:30:0"
  run_sweep "$dir" || fail "sweep should succeed: $(cat "$dir/err")"
  [ "$(wc -l <"$dir/lanes.log" | tr -d ' ')" = 1 ] || fail "a lane result should reach its chat once"
  assert_contains "$(cat "$dir/lanes.log")" '"thread":"chat-lane-1"' "the lane's recorded thread should be addressed"
  rm -f "$dir/home/state/.farm-results-delivered"
  run_sweep "$dir"
  [ "$(wc -l <"$dir/lanes.log" | tr -d ' ')" = 1 ] || fail "a lane result already in the lane chat must not be resent"
  pass "fm-farm-results: a lane result reaches the lane chat exactly once"
}

test_known_bad_requests_rejected() {
  local dir
  dir=$(setup_case known-bad)
  farm "$dir" "r6:t1:passed:300:1:/some/other/home" "r7:gone:passed:30:0" "r8:../t1:passed:30:0" "r9:t1:passed:90000:0"
  run_sweep "$dir" || fail "sweep should succeed: $(cat "$dir/err")"
  [ "$(records "$dir" t1)" = 0 ] || fail "another home's request, a malformed label, or pre-baseline history must not be delivered"
  [ ! -e "$dir/home/state/gone.inbox" ] || fail "a task with no record in this home must not receive a result"

  dir=$(setup_case first-sweep)
  rm -f "$dir/home/state/.farm-results-baseline"
  farm "$dir" "r10:t1:passed:60:0"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 0 ] || fail "the first sweep must record a baseline and never replay finished history"
  [ -s "$dir/home/state/.farm-results-baseline" ] || fail "the first sweep should record its baseline"
  pass "fm-farm-results: other homes, unknown tasks, malformed labels, and history are never delivered"
}

test_open_requests_and_failures() {
  local dir open
  dir=$(setup_case open)
  farm "$dir" "o1:t1:queued:-:1" "o2:lane1:running:-:0" "o3:gone:running:-:0" "o4:t1:passed:30:0"
  run_sweep "$dir" || fail "sweep should succeed: $(cat "$dir/err")"
  open=$(cat "$dir/home/state/.farm-open-requests")
  assert_equals "fm-farm-open.v1
t1 o1 queued
lane1 o2 running" "$open" "only this home's open requests should be listed"
  FAKE_FARM_EXIT=1 run_sweep "$dir"
  [ ! -s "$dir/out" ] || fail "an unreadable farm should print nothing"
  assert_equals "$open" "$(cat "$dir/home/state/.farm-open-requests")" "an unreadable farm must leave the last open-request file to age out"

  dir=$(setup_case send-fails)
  fm_write_meta "$dir/home/state/t1.meta" "kind=ship" "harness=claude"
  farm "$dir" "f1:t1:failed:30:0"
  run_sweep "$dir"
  assert_contains "$(cat "$dir/out")" "farm-result undelivered task=t1 request=f1:" "a failed send should be reported"
  run_sweep "$dir"
  [ ! -s "$dir/out" ] || fail "a failed send is reported once, then retried silently"
  fm_write_meta "$dir/home/state/t1.meta" "kind=ship" "harness=claude" "window=sess:fm-t1"
  farm "$dir" "f1:t1:failed:90000:0"
  run_sweep "$dir"
  [ "$(records "$dir" t1)" = 1 ] || fail "an already failed send must retry beyond the history age limit"
  pass "fm-farm-results: outages preserve state and failed sends remain retryable beyond the history limit"
}

run_submit() { # <case-dir> <args...>: the shim against a stand-in farm checkout
  local dir=$1
  shift
  env TESTFARM_CHECKOUT="$dir/farm" FM_HOME="$dir" python3 "$ROOT/bin/fm-test-service.py" "$@" 2>"$dir/err"
}

test_submit_requires_task_label() {
  local dir="$TMP_ROOT/submit"
  mkdir -p "$dir/farm/compat" "$dir/state"
  fm_write_meta "$dir/state/t1.meta" "kind=ship" "spawn_gen=g1" "window=sess:fm-t1"
  printf '%s\n' 'import sys' \
    'with open(sys.argv[0] + ".log", "a") as log:' \
    '    log.write(" ".join(sys.argv[1:]) + "\n")' >"$dir/farm/compat/fm-test-service.py"
  run_submit "$dir" submit frogpile /w abc --suite && fail "a submit with no task label must be refused"
  assert_contains "$(cat "$dir/err")" "submit requires --task" "the refusal should name the missing label"
  run_submit "$dir" submit frogpile /w abc --task "" --suite && fail "an empty task label must be refused"
  run_submit "$dir" submit frogpile /w abc --task --suite && fail "a task flag swallowing the next option must be refused"
  run_submit "$dir" submit frogpile /w abc --task=../x && fail "a malformed task label must be refused"
  [ ! -e "$dir/farm/compat/fm-test-service.py.log" ] || fail "a refused submit must never reach the farm"
  run_submit "$dir" submit frogpile /w abc --task t1 --suite || fail "a labeled submit should pass through: $(cat "$dir/err")"
  run_submit "$dir" status --json || fail "other commands need no label"
  fm_write_meta "$dir/state/old.meta" "kind=ship" "window=sess:old"
  run_submit "$dir" submit frogpile /w abc --task old && fail "an ordinary worker without a generation cannot be bound safely"
  assert_contains "$(cat "$dir/err")" "no spawn_gen" "missing incarnation must be explicit"
  assert_equals "submit frogpile /w abc --task t1 --suite --require-notification-delivery
status --json" "$(cat "$dir/farm/compat/fm-test-service.py.log")" "labeled submits and other commands should reach the farm unchanged"
  pass "fm-test-service: submit refuses a missing or malformed task label before the farm sees it"
}

# Exercise submission capture and the farm hook receiver, without a supervisor,
# watcher or timer. The farm integration test covers the remote outbox transport.
calls() { wc -l <"$1/lanes.log" | tr -d ' '; }

freeze_worker() {
  local dir=$1 task=$2
  mkdir -p "$dir/farm/compat"
  cat >"$dir/farm/compat/fm-test-service.py" <<'PYFIXTURE'
import os
from pathlib import Path
Path(os.environ["BINDING_OUT"]).write_text(os.environ["FM_FARM_WORKER_BINDING"])
print("startup-result")
PYFIXTURE
  env FM_HOME="$dir/home" TESTFARM_CHECKOUT="$dir/farm" BINDING_OUT="$dir/binding.json" \
    python3 "$ROOT/bin/fm-test-service.py" submit sample /unused abc --task "$task" >"$dir/submit.out" 2>"$dir/err"
}

receive() {
  local dir=$1 rid=$2 message=$3
  shift 3
  printf '%s' "$message" | env FM_FARM_WORKER_BINDING="$(cat "$dir/binding.json")" \
    TESTFARM_NOTIFY_TASK=lane1 TESTFARM_NOTIFY_REQUEST="$rid" \
    FM_PLAYBOT_LANES_TOOL="$FAKE_TOOL" FAKE_LANES_LOG="$dir/lanes.log" "$@" \
    "$ROOT/bin/fm-farm-deliver.py" deliver >"$dir/receipt.out" 2>"$dir/err"
}

remote_row() {
  local dir=$1 rid=$2 result=$3
  python3 - "$dir" "$rid" "$result" <<'PYFIXTURE'
import hashlib, json, sys, time
from pathlib import Path
root = Path(sys.argv[1])
owner = hashlib.sha256((root / 'binding.json').read_bytes()).hexdigest()
now = time.time()
(root / 'farm.json').write_text(json.dumps({'requests': [{
 'id': sys.argv[2], 'state': sys.argv[3], 'sha': 'a' * 40,
 'finished': now, 'submitted': now - 1,
 'options': {'task': 'lane1', 'notify_owner': owner, 'notify_endpoint': 'e' * 32}}]}))
PYFIXTURE
}

test_bound_startup_and_fallback_race() {
  local dir rid result direct_pid fallback_pid
  for result in passed failed cancelled; do
    dir=$(setup_case "bound-$result")
    # No fallback baseline or listener turn exists when submission starts.
    rm "$dir/home/state/.farm-results-baseline"
    freeze_worker "$dir" lane1 || fail "could not bind submission: $(cat "$dir/err")"
    rid="startup-$result"
    remote_row "$dir" "$rid" "$result"
    receive "$dir" "$rid" "$(expected_body "$rid" "$result" - -)" FAKE_LANES_DELAY=250 &
    direct_pid=$!
    run_sweep "$dir" FM_FARM_RESULTS_GRACE=0 &
    fallback_pid=$!
    wait "$direct_pid" || fail "direct delivery failed: $(cat "$dir/err")"
    wait "$fallback_pid" || fail "fallback failed"
    [ "$(calls "$dir")" = 1 ] || fail "bound result must reach frozen worker once across racing delivery paths"
    # A moved receipt or changed failure detail must not defeat request dedupe.
    receive "$dir" "$rid" "Test service completion: request=$rid state=$result receipt=/moved" || fail "replay failed"
    [ "$(calls "$dir")" = 1 ] || fail "replayed result was duplicated"
    python3 - "$dir" <<'PYFIXTURE' || fail "wrong worker or missing auditable receipt"
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
call = json.loads((root / 'lanes.log').read_text())
assert call['project'] == 'project_abc' and call['workspace'] == 'ws_123' and call['thread'] == 'chat-lane-1', call
receipts = list((root / 'home/state/farm-delivery').glob('*/*.json'))
assert len(receipts) == 1
receipt = json.loads(receipts[0].read_text())
assert receipt['state'] in ('delivered', 'already-held'), receipt
assert receipt['request'].startswith('startup-') and receipt['message_sha256']
PYFIXTURE
  done
  pass "farm delivery: startup passed/failed/cancelled results reach the bound worker once while fallback races"
}

test_bound_identity_and_retry() {
  local dir
  dir=$(setup_case bound-retry)
  freeze_worker "$dir" lane1 || fail "could not bind lane"
  receive "$dir" retry-result "$(expected_body retry-result failed - -)" FAKE_LANES_VERDICT=failed && fail "refused send must retry"
  receive "$dir" retry-result "$(expected_body retry-result failed - -)" || fail "retry failed"
  [ "$(calls "$dir")" = 2 ] || fail "refusal must remain retryable"
  receive "$dir" queued-result "$(expected_body queued-result cancelled - -)" FAKE_LANES_VERDICT=queued || fail "queue failed"
  receive "$dir" queued-result "$(expected_body queued-result cancelled - -)" || fail "queued replay failed"
  [ "$(calls "$dir")" = 3 ] || fail "accepted queue must not be resent"
  receive "$dir" unknown-result "$(expected_body unknown-result passed - -)" FAKE_LANES_VERDICT=unknown || fail "unknown receipt failed"
  receive "$dir" unknown-result "$(expected_body unknown-result passed - -)" || fail "unknown replay failed"
  [ "$(calls "$dir")" = 4 ] || fail "unknown acceptance must not be resent"
  fm_write_meta "$dir/home/state/lane1.meta" "kind=lane" "playbot_project=proj" \
    "playbot_workspace=ws" "playbot_thread=reused-chat"
  receive "$dir" changed-result "$(expected_body changed-result failed - -)"
  expect_code 3 "$?" "reused label must retire the original endpoint"
  remote_row "$dir" changed-result failed
  run_sweep "$dir"
  [ "$(calls "$dir")" = 4 ] || fail "fallback must not reroute to the reused task"
  rm "$dir/home/state/lane1.meta"
  receive "$dir" retired-result "$(expected_body retired-result cancelled - -)"
  expect_code 3 "$?" "removed task must retire the endpoint"
  freeze_worker "$dir" missing && fail "unregistered submit must be refused"
  dir=$(setup_case bound-step-failure)
  freeze_worker "$dir" lane1 || fail "could not bind lane"
  receive "$dir" result-failure-1-suite "Test service step failed: request=result state=failed" || fail "step failure failed"
  receive "$dir" result "$(expected_body result failed - -)" || fail "completion after step failure failed"
  [ "$(calls "$dir")" = 2 ] || fail "a step failure must not suppress the terminal completion"
  dir=$(setup_case bound-shell)
  fm_write_meta "$dir/home/state/t1.meta" "kind=ship" "harness=claude" "window=sess:fm-t1" "spawn_gen=worker-1"
  freeze_worker "$dir" t1 || fail "could not bind shell worker"
  printf '%s' "$(expected_body shell-result passed - -)" | env PATH="$dir/fakebin:$PATH" \
    FM_FARM_WORKER_BINDING="$(cat "$dir/binding.json")" TESTFARM_NOTIFY_TASK=t1 \
    TESTFARM_NOTIFY_REQUEST=shell-result FM_SEND_SETTLE=0 "$ROOT/bin/fm-farm-deliver.py" deliver \
    >"$dir/receipt.out" 2>"$dir/err" || fail "bound shell delivery failed: $(cat "$dir/err")"
  [ "$(records "$dir" t1)" = 1 ] || fail "the bound shell worker must receive its durable inbox record"
  [ "$(calls "$dir")" = 0 ] || fail "shell delivery must not use a Playbot thread"
  pass "farm delivery: refusal retries, accepted queues do not repeat, and frozen identity rejects reused or retired workers"
}

test_unhooked_result_delivered_once
test_dedup_against_hook
test_superseded_result_not_delivered
test_lane_result_delivered_once
test_known_bad_requests_rejected
test_open_requests_and_failures
test_submit_requires_task_label
test_bound_startup_and_fallback_race
test_bound_identity_and_retry
