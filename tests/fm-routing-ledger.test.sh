#!/usr/bin/env bash
# Behavioral usage fixtures for Pi, Codex, Claude, missing usage, outcome
# producers (learning candidates and no-mistakes run records), and summary.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LAB=$(fm_test_tmproot fm-routing-ledger)
trap 'rm -rf "$LAB"' EXIT
TOOL="$ROOT/bin/fm-routing-ledger.py"
mkdir -p "$LAB/state" "$LAB/data" "$LAB/wt" "$LAB/project" "$LAB/nm"
STAMP=$(date +%s)
export NM_HOME="$LAB/nm"

iso_at() {
  python3 -c 'import datetime, sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' "$1"
}

make_meta() {
  local task=$1 harness=$2 usage=$3 model=$4
  cat > "$LAB/state/$task.meta" <<EOF
project=$LAB/project
worktree=$LAB/wt
kind=ship
mode=no-mistakes
harness=$harness
model=$model
effort=high
routing_rule=rule_1
routing_provider=codex
routing_harness=$harness
routing_model=$model
routing_effort=high
routing_started_at=$STAMP
routing_relaunches=0
usage_session_paths=$usage
EOF
}

record() {
  python3 "$TOOL" record --meta "$LAB/state/$1.meta" --state "$LAB/state" \
    --data "$LAB/data" --id "$1" --outcome landed --method pr-merge
}

cat > "$LAB/pi.jsonl" <<EOF
{"type":"session","cwd":"$LAB/wt"}
{"type":"message","id":"m1","message":{"role":"assistant","model":"deepseek-chat","usage":{"input":100,"output":20,"cost":{"total":0.004}}}}
{"type":"message","id":"m2","message":{"role":"assistant","model":"deepseek-chat","usage":{"input":50,"output":10,"cost":{"total":0.002}}}}
EOF
make_meta pi-task pi "$LAB/pi.jsonl" deepseek-chat
cat > "$LAB/state/pi-task.status" <<'EOF'
phase: validating - reviewing results
working: validation round 1 failed tests
needs-decision: clarify outcome
blocked: waiting for tool
blocked: phase handoff ready /tmp/fm/data/pi-task/phase-handoff.md
resolved: relaunched from phase handoff
working: stale wake recovered
working: captain correction recorded
EOF
mkdir -p "$LAB/state/learning-candidates"
printf '{"id":"lc-example","captured_at":"%s","incident":{"origin_task":"pi-task","signal_type":"captain-correction"}}\n' \
  "$(iso_at $((STAMP + 1)))" > "$LAB/state/learning-candidates/lc-example.unresolved.json"
python3 - "$LAB/nm/state.sqlite" "$LAB/project" "$STAMP" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
project, stamp = sys.argv[2], int(sys.argv[3])
db.executescript("""
CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE runs (id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, created_at INTEGER);
CREATE TABLE step_results (id TEXT PRIMARY KEY, run_id TEXT, step_name TEXT, status TEXT);
CREATE TABLE step_rounds (id TEXT PRIMARY KEY, step_result_id TEXT, round INTEGER, trigger_type TEXT);
""")
db.execute("INSERT INTO repos VALUES ('repo', ?)", (project,))
db.executemany("INSERT INTO runs VALUES (?, 'repo', ?, ?)", [
    ("old", "fm/pi-task", stamp - 100), ("r1", "fm/pi-task", stamp + 1),
    ("r2", "fm/pi-task", stamp + 2), ("other", "fm/codex-task", stamp + 1)])
db.executemany("INSERT INTO step_results VALUES (?, ?, ?, ?)", [
    ("s-old", "old", "review", "failed"), ("s1", "r1", "review", "completed"),
    ("s2", "r1", "test", "failed"), ("s3", "r2", "review", "completed"),
    ("s4", "other", "test", "failed")])
db.executemany("INSERT INTO step_rounds VALUES (?, ?, ?, ?)", [
    ("o1", "s-old", 2, "auto_fix"), ("x1", "s1", 1, "initial"), ("x2", "s1", 2, "auto_fix"),
    ("x3", "s1", 3, "auto_fix"), ("x4", "s3", 1, "initial"), ("x5", "s4", 2, "auto_fix")])
db.commit()
PY
record pi-task
jq -e '.cost.usd_estimate == 0.006 and .cost.sessions[0].raw.dollars == 0.006
  and .needs_decision_count == 1
  and .blocked_count == 1 and .stale_wake_count == 1
  and .wall_seconds >= 0
  and .outcome.captain_corrected == true and .learning_candidates == ["lc-example"]' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "Pi runtime dollars missing"
jq -e '.outcome.captain_rejected == null and .outcome.captain_rejected_reason != null' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "an uncaptured review rejection was recorded as known"
jq -e '.validation_runs == 2 and .validation_rounds == 2 and .failed_rounds == 1
  and .pipeline.run_ids == ["r1","r2"] and .pipeline.reason == null' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "pipeline run records were not counted for the task incarnation"
pass "Pi dollar usage, captured corrections, and pipeline rounds survive in ledger"

cat > "$LAB/codex.jsonl" <<EOF
{"type":"session_meta","payload":{"cwd":"$LAB/wt"}}
{"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":100,"output_tokens":100}}}}
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000,"cached_input_tokens":200,"output_tokens":300}}}}
EOF
make_meta codex-task codex "$LAB/codex.jsonl" gpt-6.1-sol
record codex-task
jq -e 'select(.task_id == "codex-task") | .cost.sessions[0].raw.input_tokens == 2000 and .cost.usd_estimate == 0.00662' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "Codex cumulative usage was miscounted"
pass "Codex cumulative tokens use the final total and price table"

sed 's/gpt-6.1-sol/gpt-6-sol/' "$LAB/codex.jsonl" > "$LAB/codex-sol.jsonl"
make_meta codex-sol codex "$LAB/codex-sol.jsonl" gpt-6-sol
record codex-sol
jq -e 'select(.task_id == "codex-sol") | .cost.usd_estimate == 0.00664' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "GPT-6 Sol cached input price was not applied"
pass "GPT-6 Sol cached input uses the published model price"

mkdir -p "$LAB/codex-home/sessions/2026/10/25"
cp "$LAB/codex.jsonl" "$LAB/codex-home/sessions/2026/10/25/discovered.jsonl"
make_meta discovered-task codex '' gpt-6.1-sol
CODEX_HOME="$LAB/codex-home" record discovered-task
jq -e 'select(.task_id == "discovered-task") | .cost.usd_estimate == 0.00662' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "Codex session discovery missed task usage"
pass "Codex session discovery binds usage by worktree"

cat > "$LAB/claude.jsonl" <<EOF
{"type":"user","cwd":"$LAB/wt"}
{"type":"assistant","message":{"id":"a1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"cache_read_input_tokens":100,"cache_creation_input_tokens":50,"cache_creation":{"ephemeral_1h_input_tokens":10},"output_tokens":20}}}
{"type":"assistant","message":{"id":"a1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":1000,"cache_read_input_tokens":100,"cache_creation_input_tokens":50,"cache_creation":{"ephemeral_1h_input_tokens":10},"output_tokens":100}}}
EOF
make_meta claude-task claude "$LAB/claude.jsonl" claude-sonnet-4-5-20250929
record claude-task
jq -e 'select(.task_id == "claude-task") | .cost.sessions[0].raw.input_tokens == 1000
  and .cost.sessions[0].raw.cache_write_1h_tokens == 10 and .cost.usd_estimate == 0.00474' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "Claude usage or cache pricing was miscounted"
pass "Claude message ids prevent duplicate token charges"

make_meta mixed-task codex "$LAB/codex.jsonl:$LAB/pi.jsonl" gpt-6.1-sol
printf '%s\n' 'routing_harness_history=pi,codex' 'routing_relaunches=1' >> "$LAB/state/mixed-task.meta"
record mixed-task
jq -e 'select(.task_id == "mixed-task") |
  .cost.sessions | length == 2' "$LAB/data/routing-ledger.jsonl" >/dev/null \
  || fail "a later harness omitted a previously inspected session path"
jq -e 'select(.task_id == "mixed-task") |
  .cost.usd_estimate == 0.01262' "$LAB/data/routing-ledger.jsonl" >/dev/null \
  || fail "mixed runtime price conversion used the wrong harness"
pass "Relaunch across Pi and Codex includes both runtime records and pricing"

make_meta missing-task codex "$LAB/absent.jsonl" gpt-6.1-sol
printf '%s\n' 'routing_instance_id=first' >> "$LAB/state/missing-task.meta"
record missing-task
record missing-task
jq -es 'map(select(.task_id == "missing-task")) | length == 1 and .[0].cost.usd_estimate == null and .[0].cost.reason != null' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "unreadable usage was omitted or duplicated"
jq -es 'map(select(.task_id == "missing-task")) | .[0] |
  .outcome.captain_corrected == null and .outcome.captain_rejected == null
  and .outcome.captain_corrected_reason != null and .learning_candidates == []
  and .validation_rounds == null and .failed_rounds == null and .validation_runs == null
  and .pipeline.reason == "no no-mistakes run recorded for the task branch"' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "absent outcome producers were recorded as a guessed value"
NM_HOME="$LAB/no-nm" python3 "$TOOL" record --meta "$LAB/state/missing-task.meta" --state "$LAB/no-state" \
  --data "$LAB/data-absent" --id missing-task --outcome not-landed --method unknown
jq -e '.outcome.captain_corrected == null
  and .outcome.captain_corrected_reason == "learning-candidate store absent"
  and .validation_rounds == null and .pipeline.reason == "no-mistakes run records absent"' \
  "$LAB/data-absent/routing-ledger.jsonl" >/dev/null || fail "unreadable outcome producers lacked a null reason"
printf '%s\n' 'routing_instance_id=second' >> "$LAB/state/missing-task.meta"
record missing-task
jq -es 'map(select(.task_id == "missing-task")) | length == 2' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "a later task incarnation was deduplicated"
pass "Unreadable usage remains a null-cost row for each task incarnation"

make_meta rerun-task codex "$LAB/codex.jsonl" gpt-6.1-sol
printf '%s\n' 'routing_relaunches=1' >> "$LAB/state/rerun-task.meta"
record rerun-task
jq -e 'select(.task_id == "rerun-task") |
  .cost.usd_estimate == null and .cost.reason == "fewer readable sessions than launches"' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "missing rerun usage was silently omitted"
pass "Missing relaunch usage prevents a complete cost estimate"

out=$(python3 "$TOOL" summary --data "$LAB/data" --from 2026-01-01 --to 2027-01-01)
assert_contains "$out" "# routing_coverage source_rows=$(wc -l < "$LAB/data/routing-ledger.jsonl") selected_rows=" "summary omitted its source and observed coverage counts"
assert_contains "$out" 'clear_adhered=0 authorized_overrides=0 recorded_fallbacks=0 unexplained_mismatches=0' "legacy rows were misclassified as routed outcomes"
printf '%s\n' "$out" | grep -F $'rule_1\t9\t1.000\t1.5\t1\t6/9\t0.00662\tnull' >/dev/null \
  || fail "summary treated missing usage as zero cost: $out"
pass "Summary groups by rule and preserves incomplete cost"

printf '{"id":"lc-later","captured_at":"%s","incident":{"origin_task":"codex-task","signal_type":"review-rejection"}}\n' \
  "$(iso_at $((STAMP + 5)))" > "$LAB/state/learning-candidates/lc-later.dismissed.json"
out=$(python3 "$TOOL" summary --data "$LAB/data" --state "$LAB/state" --from 2026-01-01 --to 2027-01-01)
printf '%s\n' "$out" | grep -F $'rule_1\t9\t1.000\t1.5\t2\t6/9\t0.00662\tnull' >/dev/null \
  || fail "summary did not join a correction captured after teardown: $out"
jq -es 'map(select(.task_id == "codex-task")) | .[0].outcome.captain_rejected == null' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "summary rewrote the teardown snapshot"
pass "Summary joins later learning candidates by task id without rewriting the ledger"

reuse_record() {
  make_meta reuse-task codex "$LAB/absent.jsonl" gpt-6.1-sol
  printf '%s\n' "routing_rule=rule_reuse" "routing_started_at=$1" "routing_instance_id=$2" >> "$LAB/state/reuse-task.meta"
  python3 "$TOOL" record --meta "$LAB/state/reuse-task.meta" --state "$LAB/state" \
    --data "$LAB/data-reuse" --id reuse-task --outcome landed --method pr-merge
}
printf '{"id":"lc-first","captured_at":"%s","incident":{"origin_task":"reuse-task","signal_type":"captain-correction"}}\n' \
  "$(iso_at $((STAMP - 900)))" > "$LAB/state/learning-candidates/lc-first.unresolved.json"
reuse_record $((STAMP - 1000)) first
reuse_record $((STAMP - 500)) second
jq -es '.[0].outcome.captain_corrected == true and .[0].learning_candidates == ["lc-first"]
  and .[1].outcome.captain_corrected == null and .[1].learning_candidates == []' \
  "$LAB/data-reuse/routing-ledger.jsonl" >/dev/null \
  || fail "a reused task id carried an earlier incarnation's correction into a later row"
out=$(python3 "$TOOL" summary --data "$LAB/data-reuse" --state "$LAB/state" --from 2026-01-01 --to 2027-01-01)
printf '%s\n' "$out" | grep -F $'rule_reuse\t2\t1.000\tnull\t1\t' >/dev/null \
  || fail "summary joined an earlier incarnation's candidate to a later incarnation: $out"
printf '{"id":"lc-second","captured_at":"%s","incident":{"origin_task":"reuse-task","signal_type":"review-rejection"}}\n' \
  "$(iso_at $((STAMP - 400)))" > "$LAB/state/learning-candidates/lc-second.unresolved.json"
out=$(python3 "$TOOL" summary --data "$LAB/data-reuse" --state "$LAB/state" --from 2026-01-01 --to 2027-01-01)
printf '%s\n' "$out" | grep -F $'rule_reuse\t2\t1.000\tnull\t2\t' >/dev/null \
  || fail "summary missed a later candidate captured during the second incarnation: $out"
pass "Learning candidates bind only to the task incarnation that captured them"

make_meta live-task codex "$LAB/absent.jsonl" gpt-6.1-sol
printf '%s\n' "routing_rule=rule_live" "routing_started_at=$((STAMP - 1000))" "routing_instance_id=first" >> "$LAB/state/live-task.meta"
python3 "$TOOL" record --meta "$LAB/state/live-task.meta" --state "$LAB/state" \
  --data "$LAB/data-live" --id live-task --outcome landed --method pr-merge
printf '%s\n' "routing_started_at=$((STAMP - 500))" "routing_instance_id=second" >> "$LAB/state/live-task.meta"
printf '{"id":"lc-live","captured_at":"%s","incident":{"origin_task":"live-task","signal_type":"captain-correction"}}\n' \
  "$(iso_at $((STAMP - 400)))" > "$LAB/state/learning-candidates/lc-live.unresolved.json"
out=$(python3 "$TOOL" summary --data "$LAB/data-live" --state "$LAB/state" --from 2026-01-01 --to 2027-01-01)
printf '%s\n' "$out" | grep -F $'rule_live\t1\t1.000\tnull\t0\t' >/dev/null \
  || fail "summary bound a running incarnation's candidate to the earlier ledger row: $out"
pass "A running incarnation bounds the earlier row's learning-candidate join"

# A lane and an ad-hoc chat share the same read-only Playbot stores.
mkdir -p "$LAB/playbot-desktop" "$LAB/playbot-harness/sessions/2026/12/01"
PLAYBOT_DESKTOP_DIR="$LAB/playbot-desktop" PLAYBOT_HARNESS_HOME="$LAB/playbot-harness" python3 - "$LAB" <<'PY'
import json, os, pathlib, sqlite3, sys
root = pathlib.Path(sys.argv[1])
desktop = pathlib.Path(os.environ['PLAYBOT_DESKTOP_DIR'])
harness = pathlib.Path(os.environ['PLAYBOT_HARNESS_HOME'])
with sqlite3.connect(desktop / 'playbot.db') as db:
    db.executescript('CREATE TABLE projects (id TEXT, name TEXT); CREATE TABLE workspaces (id TEXT, project_id TEXT); CREATE TABLE workspace_threads (id TEXT, workspace_id TEXT, session_id TEXT, execution_model TEXT, execution_reasoning_level TEXT, created_at TEXT, updated_at TEXT);')
    db.execute("INSERT INTO projects VALUES ('p','example')")
    db.execute("INSERT INTO workspaces VALUES ('w','p')")
    db.executemany('INSERT INTO workspace_threads VALUES (?,?,?,?,?,?,?)', [('lane-thread','w','lane-session','gpt-6.2-sol','medium','2026-12-01T00:00:00Z','2026-12-01T00:10:00Z'), ('adhoc-thread','w','adhoc-session','gpt-6.1-terra','high','2026-12-01T01:00:00Z','2026-12-01T01:10:00Z')])
with sqlite3.connect(harness / 'state_5.sqlite') as db:
    db.execute('CREATE TABLE threads (id TEXT, rollout_path TEXT, tokens_used INTEGER)')
    for ident in ('lane-session','adhoc-session'):
        rollout = harness / 'sessions/2026/12/01' / ('rollout-2026-12-01T00-00-00-' + ident + '.jsonl')
        rollout.write_text(json.dumps({'type':'event_msg','payload':{'type':'token_count','info':{'total_token_usage':{'input_tokens':1000,'cached_input_tokens':200,'cache_write_input_tokens':300,'output_tokens':100,'reasoning_output_tokens':20}}}})+'\n')
        db.execute('INSERT INTO threads VALUES (?,?,?)',(ident,str(rollout),1100))
PY
cat > "$LAB/state/playbot-lane.meta" <<EOF
kind=lane
project=$LAB/project
worktree=$LAB/wt
mode=direct-PR
routing_rule=rule_playbot
routing_reason=fixture
routing_provider=playbot
routing_harness=playbot
routing_model=gpt-6.2-sol
routing_effort=medium
routing_started_at=1796083200
routing_instance_id=lane-session
playbot_thread=lane-thread
playbot_desktop=$LAB/playbot-desktop
playbot_harness_home=$LAB/playbot-harness
EOF
PLAYBOT_DESKTOP_DIR="$LAB/playbot-desktop" PLAYBOT_HARNESS_HOME="$LAB/playbot-harness" record playbot-lane
jq -e 'select(.task_id == "playbot-lane") | .cost.sessions[0].raw.tokens_used == 1100 and .cost.sessions[0].raw.cache_write_input_tokens == 300 and .cost.usd_estimate == 0.00277' "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "lane cost did not use bound Playbot tokens and split"
summary=$(PLAYBOT_DESKTOP_DIR="$LAB/playbot-desktop" PLAYBOT_HARNESS_HOME="$LAB/playbot-harness" python3 "$TOOL" summary --data "$LAB/data" --state "$LAB/state" --from 2026-12-01 --to 2026-12-01 --include-playbot)
printf '%s\n' "$summary" | grep -F 'Playbot chats scanned=2 untracked_in_window=1 priced=1' >/dev/null || fail "ad-hoc chat was missing or lane duplicated: $summary"
# Missing persisted row is a required refusal, never a guessed cost.
sed 's/playbot_thread=lane-thread/playbot_thread=missing-thread/' "$LAB/state/playbot-lane.meta" > "$LAB/state/playbot-bad.meta"
PLAYBOT_DESKTOP_DIR="$LAB/playbot-desktop" PLAYBOT_HARNESS_HOME="$LAB/playbot-harness" record playbot-bad
jq -e 'select(.task_id == "playbot-bad") | .cost.usd_estimate == null and (.cost.reason | contains("thread row is missing"))' "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "missing Playbot thread row was priced"
pass "Playbot lane cost and ad-hoc inventory bind real reader entry points to exact rows"
if PLAYBOT_DESKTOP_DIR="$LAB/missing-playbot-desktop" PLAYBOT_HARNESS_HOME="$LAB/playbot-harness" \
    python3 "$TOOL" summary --data "$LAB/data" --state "$LAB/state" --from 2026-12-01 --to 2026-12-01 --include-playbot \
    > "$LAB/unreadable-playbot.out" 2>&1; then
  fail "unreadable Playbot database was accepted by ad-hoc inventory"
fi
grep -F 'Playbot database is unreadable' "$LAB/unreadable-playbot.out" >/dev/null || fail "unreadable Playbot DB refusal lacked its cause"
pass "Ad-hoc inventory refuses an unreadable Playbot database"

# A farm receipt fixture uses the same on-disk binding and receipt wire formats
# as fm-farm-deliver.py; all assertions run through the ledger CLI.
make_meta farm-task codex "$LAB/absent.jsonl" gpt-6.1-sol
cat >> "$LAB/state/farm-task.meta" <<'EOF'
routing_instance_id=gen-first
routing_spawn_gens=gen-first,gen-second
spawn_gen=gen-second
routing_relaunches=1
EOF
python3 - "$LAB" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
state = root / 'state'
for generation, requests in [('gen-first', ['request-a', 'request-b']),
                             ('gen-second', ['request-b', 'request-c', 'broken'])]:
    identity = {'kind': 'ship', 'spawn_gen': generation}
    binding = {'schema': 'fm-farm-worker.v1', 'home': str(root), 'state': str(state),
               'task': 'farm-task', 'identity': identity}
    owner = hashlib.sha256(json.dumps(binding, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    bindings = state / 'farm-bindings'
    directory = state / 'farm-delivery' / owner
    bindings.mkdir(exist_ok=True)
    directory.mkdir(parents=True)
    (bindings / (owner + '.json')).write_text(json.dumps(binding))
    for request in requests:
        receipt = {'schema': 'fm-farm-delivery.v1', 'owner': owner, 'request': request,
                   'task': 'farm-task', 'identity': identity, 'state': 'unknown'}
        (directory / (request + '.json')).write_text(json.dumps(receipt))
    if generation == 'gen-second':
        (directory / 'broken.json').write_text('{bad json')
        (directory / 'linked.json').symlink_to(directory / 'request-c.json')
PY
record farm-task
jq -e 'select(.task_id == "farm-task") | .farm_requests.count == 3
  and .farm_requests.generations["gen-first"] == ["request-a", "request-b"]
  and .farm_requests.generations["gen-second"] == ["request-b", "request-c"]
  and .farm_requests.complete == false
  and (.farm_requests.reason | contains("broken") and contains("linked"))
  and .farm_requests.snapshot == "recording time"' "$LAB/data/routing-ledger.jsonl" >/dev/null \
  || fail "farm requests were not bound, deduplicated, or diagnosed"
make_meta empty-farm-task codex "$LAB/absent.jsonl" gpt-6.1-sol
printf '%s\n' 'routing_instance_id=empty-gen' 'routing_spawn_gens=empty-gen' 'spawn_gen=empty-gen' >> "$LAB/state/empty-farm-task.meta"
record empty-farm-task
jq -e 'select(.task_id == "empty-farm-task") | .farm_requests.count == null
  and .farm_requests.complete == false and .farm_requests.reason == "no observed receipts"' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "missing receipts were counted as zero"
printf '%s\n' 'routing_instance_id=gen-third' 'routing_spawn_gens=gen-third' \
  'spawn_gen=gen-third' 'routing_relaunches=0' >> "$LAB/state/farm-task.meta"
record farm-task
jq -e 'select(.task_id == "farm-task" and .instance_id == "gen-third") |
  .farm_requests.count == null and .farm_requests.generations == {"gen-third": []}' \
  "$LAB/data/routing-ledger.jsonl" >/dev/null || fail "reused task id inherited another routing instance's farm receipts"
pass "Farm requests retain generation attribution, distinct counts, and explicit coverage gaps"
