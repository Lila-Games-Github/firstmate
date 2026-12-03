#!/usr/bin/env bash
# WP1 T1.1-T1.6 through real queue/outcome/drain/watcher entrypoints.
# Authoritative input: tests/fixtures/wake-outcomes.json (six named cases,
# six known-bad controls, 90 invented identical events). No transcript fixtures.
# FM_WP1_TEST_WATCH_SECS bounds expected-action checkpoints (default 10).
# The unchanged-wait checkpoint stays at two seconds.
set -eu
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
TMP_ROOT=$(fm_test_tmproot fm-wake-outcomes)
OUTCOME="$ROOT/bin/fm-wake-outcome.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
SOURCE="$ROOT/tests/fixtures/wake-outcomes.json"
SUBJECT=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["subject"])' "$SOURCE")
FACTS=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["facts"]))' "$SOURCE")
CHANGED=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["changed_facts"]))' "$SOURCE")
REPEATS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["repeat_count"])' "$SOURCE")

emit() { # <dir> <key> <facts> [<subject>]
  # shellcheck disable=SC2016 # Variables expand in the child shell.
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" "$BASH" -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_wake_append check "$2" "check: invented reef action" "$3" "$4"
    printf "%s\n" "$FM_WAKE_ENQUEUED"
  ' _ "$ROOT" "$2" "${4:-$SUBJECT}" "$3"
}

drain() {
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" "$DRAIN" > "$1/drain.out" 2> "$1/drain.err"
}

outcome() {
  local dir=$1
  shift
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$OUTCOME" record "$@" > "$dir/record.out" 2> "$dir/record.err"
}

ack() {
  local dir=$1 sequence generation
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) .*/\1/p' "$dir/drain.err")
  generation=$(recovery_marker_generation "$dir/state/.watcher-down")
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation"
}

wait_outcome() { # <dir> <sequence> [<next-check>]
  outcome "$1" --sequence "$2" --disposition waiting --detail 'await invented clearance' \
    --owner fictional-owner --next-check "${3:-$(( $(date +%s) + 3600 ))}" --tracking backlog:invented-clearance
}

watch_check() { # Real watcher entrypoint; checkpoint bounds the unchanged wait.
  local dir=$1 seconds=${2:-${FM_WP1_TEST_WATCH_SECS:-10}} rc=0
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" \
    FM_ROOT_OVERRIDE="$ROOT" FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds "$seconds" > "$dir/watch.out" 2> "$dir/watch.err" || rc=$?
  case "$rc" in 0|124) ;; *) fail "watcher checkpoint failed: $rc" ;; esac
}

install_check() {
  local dir=$1 data=$2
  printf '#!/usr/bin/env bash\nprintf '\''%%s\\t%%s\\t%%s\\n'\'' '\''invented reef ready'\'' '\''%s'\'' '\''%s'\''\n' \
    "$SUBJECT" "$data" > "$dir/state/reef.check.sh"
  chmod 700 "$dir/state/reef.check.sh"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-check-register.sh" reef > "$dir/register.out"
}

test_t11() {
  local dir control i delivered=0 folded=0 result
  control=$(make_case t11-undisposed-replay)
  i=0
  while [ "$i" -lt "$REPEATS" ]; do
    emit "$control" reef "$FACTS" >/dev/null
    i=$((i + 1))
  done
  drain "$control"
  if ack "$control" 2> "$control/refusal.err"; then fail "T1.1 accepted 90 undisposed actions"; fi
  [ "$(wc -l < "$control/state/.wake-queue" | tr -d ' ')" -eq "$REPEATS" ] || fail "T1.1 refusal lost an undisposed replay row"
  printf 'undisposed_source_events=%s observed_retained_events=%s\n' "$REPEATS" \
    "$(wc -l < "$control/state/.wake-queue" | tr -d ' ')"
  dir=$(make_case t11)
  install_check "$dir" "$FACTS"
  watch_check "$dir"
  grep -F 'check:' "$dir/watch.out" >/dev/null || fail 'T1.1 first real custom-check wake missing'
  drain "$dir"
  # Known-bad control: an action without a record cannot retire delivery.
  if ack "$dir" 2> "$dir/refusal.err"; then fail 'T1.1 accepted an undisposed action'; fi
  [ -s "$dir/state/.wake-queue" ] || fail 'T1.1 refusal lost its row'
  wait_outcome "$dir" 1
  ack "$dir"
  delivered=1
  i=1
  while [ "$i" -lt "$REPEATS" ]; do
    result=$(emit "$dir" reef "$FACTS")
    if [ "$result" = false ]; then folded=$((folded + 1)); else delivered=$((delivered + 1)); fi
    i=$((i + 1))
  done
  watch_check "$dir" 2
  if grep -E '^(check:|signal:|stale:|heartbeat)' "$dir/watch.out" >/dev/null; then
    fail 'T1.1 folded custom check still woke the session'
  fi
  [ ! -s "$dir/state/.wake-queue" ] || fail 'T1.1 folded repeats still enqueued'
  python3 - "$SOURCE" "$delivered" "$folded" <<'PY'
import json,sys
source=json.load(open(sys.argv[1]))
delivered,folded=map(int,sys.argv[2:])
assert delivered == source['expected']['delivered_before_wait']
assert folded == source['expected']['folded_repeats']
assert delivered + folded == source['repeat_count']
print(f'source_events={source["repeat_count"]} observed_events={delivered+folded} delivered={delivered} folded={folded}')
PY
  pass 'T1.1: 90 source events observed; one delivered and 89 folded; undisposed control rejected'
}

test_t12() {
  local dir
  dir=$(make_case t12)
  emit "$dir" reef "$FACTS" >/dev/null
  drain "$dir"; wait_outcome "$dir" 1; ack "$dir"
  install_check "$dir" "$CHANGED"
  watch_check "$dir"
  grep -F 'waiting ' "$dir/watch.out" >/dev/null || fail 'T1.2 changed head lacked wait age'
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail 'T1.2 changed head did not wake once'
  [ "$(emit "$dir" reef "$CHANGED")" = false ] || fail 'T1.2 repeat changed-head notification was not folded'
  drain "$dir"
  # Known-bad: the old head's disposition cannot retire the new head.
  if ack "$dir" 2> "$dir/refusal.err"; then fail 'T1.2 accepted disposition for an old head'; fi
  outcome "$dir" --sequence 2 --disposition 'done' --detail 'evaluated invented new head'
  ack "$dir"
  [ "$(emit "$dir" reef "$CHANGED")" = true ] || fail 'T1.2 completed wait still suppressed delivery'
  pass 'T1.2: a new head wakes once and rejects the old head disposition'
}

test_t13() {
  local dir due real_python remaining
  dir=$(make_case t13-future)
  emit "$dir" reef "$FACTS" >/dev/null
  drain "$dir"
  # Known-bad: a past schedule is rejected rather than silently muting a wait.
  if wait_outcome "$dir" 1 1; then fail 'T1.3 accepted past next-check'; fi
  wait_outcome "$dir" 1; ack "$dir"
  # This wait is the only remaining work in the home.
  # shellcheck disable=SC2016 # Variables expand in the child shell.
  "$BASH" -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2"' _ "$ROOT" "$dir/state" \
    || fail 'T1.3 tracked wait did not retain supervision after task/check removal'
  [ "$(emit "$dir" reef "$FACTS")" = false ] || fail 'T1.3 future wait did not fold'
  # The future assertion must not race the record/ack/supervision work against
  # a two-second deadline. Exercise expiry separately through the same APIs.
  dir=$(make_case t13)
  emit "$dir" reef "$FACTS" >/dev/null
  drain "$dir"
  due=$(( $(date +%s) + 10 ))
  wait_outcome "$dir" 1 "$due"; ack "$dir"
  remaining=$((due - $(date +%s)))
  if [ "$remaining" -gt 0 ]; then sleep "$remaining"; fi
  # No check script or fresh producer output exists at the deadline.
  # Delay the real deadline codec to expose a short checkpoint
  # deterministically, without replacing any queue, journal or deadline state.
  real_python=$(command -v python3)
  cat > "$dir/fakebin/python3" <<'PYTHON'
#!/usr/bin/env bash
case "$1:${!#}" in
  */fm-wake-outcome.py:due)
    if [ ! -f "$FM_WP1_DELAY_MARKER" ]; then
      : > "$FM_WP1_DELAY_MARKER"
      trap 'exit 143' TERM
      sleep 3
      trap - TERM
    fi
    ;;
esac
exec "$FM_WP1_REAL_PYTHON" "$@"
PYTHON
  chmod +x "$dir/fakebin/python3"
  FM_WP1_REAL_PYTHON="$real_python" FM_WP1_DELAY_MARKER="$dir/delayed" watch_check "$dir"
  [ -f "$dir/delayed" ] || fail 'T1.3 slow-start control did not execute'
  grep -E 'waiting [0-9]+s; due' "$dir/watch.out" >/dev/null \
    || fail "T1.3 due wake did not state elapsed wait: $(cat "$dir/watch.out" "$dir/watch.err")"
  [ "$(emit "$dir" reef "$FACTS")" = false ] || fail 'T1.3 due wait woke twice'
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail 'T1.3 due wake count differs from one'
  drain "$dir"
  outcome "$dir" --sequence 2 --disposition 'done' --detail 'processed invented deadline follow-up'
  ack "$dir"
  # shellcheck disable=SC2016 # Variables expand in the child shell.
  if "$BASH" -c '. "$1/bin/fm-supervision-lib.sh"; fm_supervision_needed "$2"' _ "$ROOT" "$dir/state"; then
    fail 'T1.3 completed wait retained supervision without remaining work'
  fi
  pass 'T1.3: due waits wake once with elapsed time and reject a past schedule'
}

test_t14() {
  local dir sequence generation
  dir=$(make_case t14)
  emit "$dir" reef "$FACTS" >/dev/null
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$DRAIN" 2> "$dir/drain.err" | cut -c1-90 > "$dir/clipped.out"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) .*/\1/p' "$dir/drain.err")
  generation=$(recovery_marker_generation "$dir/state/.watcher-down")
  # Known-bad: an unconditional final echo masks the shell's status, but cannot
  # erase refusal or consume an undisposed event, even with stderr discarded.
  FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation" 2>/dev/null && fail 'T1.4 clipped ack unexpectedly succeeded'
  echo acked > "$dir/masked.out"
  [ -s "$dir/state/.wake-ack-refused" ] || fail 'T1.4 refusal had no durable marker'
  grep -F 'acked' "$dir/masked.out" >/dev/null || fail 'T1.4 masking control did not execute'
  drain "$dir"
  grep -F 'WAKE_ACK_REFUSED' "$dir/drain.out" >/dev/null || fail 'T1.4 next drain hid durable refusal'
  outcome "$dir" --sequence 1 --disposition stale --detail 'checked fictional request was withdrawn'
  ack "$dir"
  [ ! -e "$dir/state/.wake-ack-refused" ] || fail 'T1.4 successful recovery did not clear its marker'
  pass 'T1.4: clipped output and an unconditional echo cannot erase durable ack refusal'
}

test_t15() {
  local dir
  dir=$(make_case t15)
  append_wake "$dir/state" heartbeat heartbeat heartbeat
  append_wake "$dir/state" stale pane 'stale: pane with no pending action'
  printf 'working: invented progress\n' > "$dir/state/worker.status"
  append_wake "$dir/state" signal worker.status 'signal: worker.status'
  drain "$dir"; ack "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail 'T1.5 benign rows required dispositions'
  printf 'done: invented completed work\n' >> "$dir/state/worker.status"
  append_wake "$dir/state" signal worker.status 'signal: worker.status'
  # Known-bad: replacing the status file later must not erase the triggering
  # actionable facts already captured in the queue.
  printf 'working: invented later progress\n' > "$dir/state/worker.status"
  drain "$dir"
  if ack "$dir" 2> "$dir/refusal.err"; then fail 'T1.5 treated completed work as benign after status changed'; fi
  outcome "$dir" --sequence 4 --disposition 'done' --detail 'processed invented completion'
  ack "$dir"
  pass 'T1.5: benign heartbeat/stale/working rows retire; captured completion still requires an outcome'
}

test_t16() {
  local dir
  dir=$(make_case t16)
  emit "$dir" reef "$FACTS" >/dev/null
  emit "$dir" buoy "$FACTS" 'pr:example.invalid/fictional/buoy:732' >/dev/null
  drain "$dir"
  outcome "$dir" --sequence 1 --disposition 'done' --detail 'processed invented reef request'
  # Known-bad: acknowledging both must refuse the second but retire the first.
  if ack "$dir" 2> "$dir/refusal.err"; then fail 'T1.6 accepted undisposed sibling'; fi
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail 'T1.6 did not consume only the disposed row'
  grep -F $'\t2\tcheck\tbuoy\t' "$dir/state/.wake-queue" >/dev/null || fail 'T1.6 wrong sibling retained'
  grep -x 2 "$dir/state/.main-eligible-rows" >/dev/null || fail 'T1.6 retained row lost its actor claim'
  outcome "$dir" --sequence 2 --disposition stale --detail 'verified fictional buoy request expired'
  ack "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail 'T1.6 final outcome did not clear the sibling'
  pass 'T1.6: partial acknowledgement retires the disposed sibling and retains its undisposed peer'
}

test_actor_ownership() {
  local dir generation
  dir=$(make_case ownership)
  append_wake "$dir/state" signal branch.status 'done: invented branch completion'
  append_wake "$dir/state" signal main.status 'done: invented main completion'
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-wake-grant.sh" activate "$$" invented-owner
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-wake-grant.sh" publish invented-owner 1
  drain "$dir"
  if outcome "$dir" --sequence 1 --disposition 'done' --detail 'attempted foreign disposition'; then
    fail 'main recorded an outcome for a branch-owned row'
  fi
  if FM_SUPERVISION_ACTOR=branch outcome "$dir" --sequence 2 --disposition 'done' --detail 'attempted main disposition'; then
    fail 'branch recorded an outcome for a main-owned row'
  fi
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" > "$dir/branch.out" 2> "$dir/branch.err"
  FM_SUPERVISION_ACTOR=branch outcome "$dir" --sequence 1 --disposition 'done' --detail 'processed invented branch completion'
  generation=$(recovery_marker_generation "$dir/state/.watcher-down")
  FM_STATE_OVERRIDE="$dir/state" FM_SUPERVISION_ACTOR=branch "$DRAIN" --ack-through 2 --recovery-generation "$generation"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail 'branch ack consumed main-owned work'
  if ack "$dir" 2> "$dir/refusal.err"; then fail 'foreign outcome retired the main event'; fi
  outcome "$dir" --sequence 2 --disposition 'done' --detail 'processed invented main completion'
  ack "$dir"
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-wake-grant.sh" deactivate "$$" invented-owner
  pass 'outcome recording and partial acknowledgement preserve both actor grants'
}

test_metadata_and_journal_controls() {
  local dir
  dir=$(make_case metadata)
  [ "$(emit "$dir" reef '{invalid-json')" = true ] || fail 'invalid metadata hid a check'
  drain "$dir"
  wait_outcome "$dir" 1
  ack "$dir"
  # A legacy check cannot acquire implicit suppression from inferred facts.
  [ "$(emit "$dir" reef '{invalid-json')" = true ] || fail 'malformed metadata gained waiting suppression'
  append_wake "$dir/state" heartbeat heartbeat heartbeat
  drain "$dir"
  printf '{"version":99}\n' > "$dir/state/wake-outcomes.jsonl"
  if FM_STATE_OVERRIDE="$dir/state" "$OUTCOME" validate > "$dir/invalid.out" 2>&1; then
    fail 'validator accepted an unknown journal version'
  fi
  if ack "$dir" 2> "$dir/refusal.err"; then fail 'invalid journal supplied an acknowledgement disposition'; fi
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail 'corrupt action journal blocked benign acknowledgement'
  pass 'invalid metadata delivers, legacy waits do not suppress, and malformed journals reject actions while benign rows retire'
}

test_fact_sets_and_due_restart() {
  local dir reordered changed_hold
  dir=$(make_case fact-sets)
  emit "$dir" reef "$FACTS" >/dev/null
  drain "$dir"; wait_outcome "$dir" 1; ack "$dir"
  reordered=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(json.dumps(dict(reversed(list(d.items())))))' "$FACTS")
  [ "$(emit "$dir" reef "$reordered")" = false ] || fail 'object key order changed identical facts'
  changed_hold=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); d["holds"]=["hold:invented-other"]; print(json.dumps(d))' "$FACTS")
  [ "$(emit "$dir" reef "$changed_hold")" = true ] || fail 'changed hold set was hidden'
  [ "$(emit "$dir" reef "$changed_hold")" = false ] || fail 'resumption receipt did not survive producer restart'
  emit "$dir" reef "$CHANGED" >/dev/null
  drain "$dir"
  [ "$(awk -F '\t' '$2 ~ /^[0-9]+$/ {n++} END{print n+0}' "$dir/drain.out")" -eq 2 ] || fail 'same-key presentation hid different facts'
  dir=$(make_case typed-facts)
  emit "$dir" gate '{"gate":true}' check:invented-type-gate >/dev/null
  drain "$dir"; wait_outcome "$dir" 1; ack "$dir"
  [ "$(emit "$dir" gate '{"gate":1}' check:invented-type-gate)" = true ] || fail 'JSON true and 1 were folded as identical facts'
  [ "$(emit "$dir" gate '{"gate":1}' check:invented-type-gate)" = false ] || fail 'typed fact resumption was repeated'
  pass 'typed facts compare canonically, changed hold sets wake, receipts survive restart, and distinct queued facts remain visible'
}

test_cleanup_signal_barrage() {
  local dir pid i real_rm owner
  dir=$(make_case cleanup-signals)
  real_rm=$(command -v rm)
  cat > "$dir/fakebin/rm" <<'RM'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_TEST_CLEANUP_LOCK" ]; then
    : > "$FM_TEST_CLEANUP_READY"
    sleep 0.5
  fi
done
exec "$FM_TEST_REAL_RM" "$@"
RM
  chmod +x "$dir/fakebin/rm"
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" \
    FM_TEST_CLEANUP_LOCK="$dir/state/.wake-queue.lock" FM_TEST_CLEANUP_READY="$dir/cleanup.ready" \
    FM_TEST_REAL_RM="$real_rm" "$OUTCOME" validate > "$dir/validate.out" 2> "$dir/validate.err" &
  pid=$!
  i=0
  while [ ! -f "$dir/cleanup.ready" ] && [ "$i" -lt 200 ]; do sleep 0.01; i=$((i + 1)); done
  [ -f "$dir/cleanup.ready" ] || { kill "$pid" 2>/dev/null || true; fail 'cleanup did not reach its release window'; }
  i=0
  while [ "$i" -lt 20 ]; do kill -TERM "$pid" 2>/dev/null || true; sleep 0.01; i=$((i + 1)); done
  wait "$pid" || fail 'repeated signals interrupted outcome lock cleanup'
  [ ! -e "$dir/state/.wake-queue.lock" ] && [ ! -L "$dir/state/.wake-queue.lock" ] || fail 'cleanup left the queue locked'
  for owner in "$dir/state/.wake-queue.lock.owner."*; do
    [ ! -e "$owner" ] || fail 'cleanup left its owner directory behind'
  done
  pass 'outcome cleanup finishes its lock release under a repeated signal barrage'
}

observed_named=0
observed_controls=0
for named_case in t11 t12 t13 t14 t15 t16; do
  "test_$named_case"
  observed_named=$((observed_named + 1))
  observed_controls=$((observed_controls + 1))
done
python3 - "$SOURCE" "$observed_named" "$observed_controls" <<'PY_COUNTS'
import json,sys
source=json.load(open(sys.argv[1]))
named,controls=map(int,sys.argv[2:])
assert named == source['named_cases']
assert controls == source['known_bad_controls']
print(f'source_named_cases={source["named_cases"]} observed_named_cases={named} source_known_bad_controls={source["known_bad_controls"]} observed_rejections={controls}')
PY_COUNTS
test_actor_ownership
test_metadata_and_journal_controls
test_fact_sets_and_due_restart
test_cleanup_signal_barrage
