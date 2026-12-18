#!/usr/bin/env bash
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# These fixtures supply their own landing consumer and assert its full output.
# The CI lane may skip private testfarm tests independently of this fixture.
unset FM_SKIP_TESTFARM

COMPAT="$ROOT/bin/fm-stock-bash-compat.sh"
TIMEOUT_LIB="$ROOT/bin/fm-timeout-lib.sh"

make_fixture() {
  local tmp=$1 file
  mkdir -p "$tmp/bin" "$tmp/tests" "$tmp/runner"
  cp "$COMPAT" "$tmp/bin/fm-stock-bash-compat.sh"
  cp "$TIMEOUT_LIB" "$tmp/bin/fm-timeout-lib.sh"
  cat > "$tmp/bin/fm-lint.sh" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_HANG_CONSUMER:-}" = inventory ]; then
  printf 'consumer started: inventory\n' >&2
  sleep 10
fi
printf '%s\n' "$0"
SH
  chmod +x "$tmp/bin/fm-lint.sh"
  cat > "$tmp/tests/consumer.sh" <<'SH'
#!/usr/bin/env bash
case "${0##*/}" in
  fm-startup-memory-budget.test.sh) key=startup-memory; count=3 ;;
  fm-claude-working-rules.test.sh) key=claude-working-rules; count=1 ;;
  fm-memory-rule.test.sh) key=memory-rule; count=1 ;;
  fm-shared-captain-inheritance.test.sh) key=rule-inherit; count=11 ;;
  fm-fleet-snapshot-view.test.sh) key=fleet; count=18 ;;
  fm-wake-outcomes.test.sh) key=wake-outcomes; count=10 ;;
  fm-bearings-snapshot.test.sh)
    if [ "${FM_BEARINGS_TEST_ONLY:-}" = oversized-parsed-backlog ]; then
      key=oversized
      count=1
    else
      key=bearings
      count=60
    fi
    ;;
  fm-public-followup.test.sh) key=public-followup; count=1 ;;
  fm-watch-triage.test.sh) key=watch-churn; count=1 ;;
  fm-watch-stage-timing.test.sh) key=watch-stage; count=4 ;;
  fm-learning-candidate.test.sh) key=learning; count=1 ;;
  fm-rule-guard.test.sh) key=rule-reminder; count=1 ;;
  fm-session-start.test.sh)
    case "${FM_SESSION_START_TEST_ONLY:-}" in
      sheet-delivery) key=startup-sheet; count=2 ;;
      owner-authority) key=owner-authority ;;
      correction-reminder) key=startup-rule-reminder ;;
      *) exit 2 ;;
    esac
    count=${count:-1}
    ;;
  fm-landing-queue.test.sh)
    if [ "${FM_LANDING_QUEUE_TEST_ONLY:-}" = spec ]; then
      key=landing-spec; count=20
    else
      key=landing; count=12
    fi
    ;;
  fm-worker-timing.test.sh) key=worker-timing; count=6 ;;
  fm-teardown.test.sh) key=teardown-farm; count=5 ;;
  fm-merge-local.test.sh) key=merge; count=23 ;;
  fm-pr-decide.test.sh) key=pr-decide; count=12 ;;
  fm-landing-conflicts.test.sh) key=landing-conflicts; count=5 ;;
  fm-worker-doorbell.test.sh) key=doorbell; count=5 ;;
  fm-lane-send.test.sh) key=lane-send; count=6 ;;
  fm-pr-owner.test.sh) key=pr-owner; count=4 ;;
  fm-farm-results.test.sh) key=farm-results; count=9 ;;
  fm-pr-comment-relay.test.sh) key=pr-comment-relay; count=15 ;;
  fm-pr-wait.test.sh) key=pr-wait; count=1 ;;
  fm-fix-stage.test.sh) key=fix-stage; count=10 ;;
  fm-request-intake.test.sh) key=request-intake; count=6 ;;
  fm-captain-hold-lifecycle.test.sh) key=hold-clock; count=4 ;;
  fm-fresh-reader.test.sh) key=fresh-reader; count=1 ;;
  fm-remote-landing.test.sh) key=remote-landing; count=14 ;;
  fm-task-delivery.test.sh) key=remote-export; count=1 ;;
  fm-remote-child-check.test.sh) key=remote-child; count=4 ;;
  fm-dispatch-resolve.test.sh) key=dispatch-decision; count=22 ;;
  fm-spawn-dispatch-profile.test.sh)
    if [ "${FM_OPENROUTER_SCAN_ONLY:-0}" = 1 ]; then
      key=openrouter-scan
    else
      key=dispatch-launch
    fi
    count=1
    ;;
  *) exit 2 ;;
esac
if [ "${FM_TEST_HANG_CONSUMER:-}" = "$key" ]; then
  printf 'consumer started: %s\n' "$key"
  sleep 10
fi
if [ "$key" = learning ]; then
    if [ "${FM_TEST_FAIL_LEARNING:-0}" = 1 ]; then
      printf 'wait: pid 42 is not a child of this shell\n' >&2
      exit 2
    fi
    if [ "${FM_TEST_SHORT_LEARNING:-0}" = 1 ]; then
      count=0
    fi
fi
while [ "$count" -gt 0 ]; do
  printf 'ok - fixture assertion %s\n' "$count"
  count=$((count - 1))
done
[ "$key" != merge ] || printf 'later consumer completed\n'
SH
  for file in \
    fm-startup-memory-budget.test.sh \
    fm-claude-working-rules.test.sh \
    fm-memory-rule.test.sh \
    fm-shared-captain-inheritance.test.sh \
    fm-fleet-snapshot-view.test.sh \
    fm-wake-outcomes.test.sh \
    fm-bearings-snapshot.test.sh \
    fm-captain-hold-lifecycle.test.sh \
    fm-public-followup.test.sh \
    fm-watch-triage.test.sh \
    fm-watch-stage-timing.test.sh \
    fm-learning-candidate.test.sh \
    fm-rule-guard.test.sh \
    fm-session-start.test.sh \
    fm-landing-queue.test.sh \
    fm-worker-timing.test.sh \
    fm-teardown.test.sh \
    fm-merge-local.test.sh \
    fm-pr-decide.test.sh \
    fm-landing-conflicts.test.sh \
    fm-worker-doorbell.test.sh \
    fm-lane-send.test.sh \
    fm-pr-owner.test.sh \
    fm-pr-comment-relay.test.sh \
    fm-farm-results.test.sh \
    fm-pr-wait.test.sh \
    fm-fix-stage.test.sh \
    fm-request-intake.test.sh \
    fm-fresh-reader.test.sh \
    fm-remote-landing.test.sh \
    fm-task-delivery.test.sh \
    fm-remote-child-check.test.sh \
    fm-dispatch-resolve.test.sh \
    fm-spawn-dispatch-profile.test.sh
  do
    cp "$tmp/tests/consumer.sh" "$tmp/tests/$file"
  done
}

run_fixture() {
  local tmp=$1
  shift
  (cd "$tmp" && env \
    RUNNER_TEMP="$tmp/runner" \
    FM_STOCK_BASH_PARSE_TIMEOUT=1 \
    FM_STOCK_BASH_HOLD_CLOCK_TIMEOUT=1 \
    FM_STOCK_BASH_FLEET_TIMEOUT=1 \
    FM_STOCK_BASH_WAKE_OUTCOMES_TIMEOUT=1 \
    FM_STOCK_BASH_BEARINGS_TIMEOUT=1 \
    FM_STOCK_BASH_BEARINGS_OVERSIZED_TIMEOUT=1 \
    FM_STOCK_BASH_PUBLIC_FOLLOWUP_TIMEOUT=1 \
    FM_STOCK_BASH_WATCH_CHURN_TIMEOUT=1 \
    FM_STOCK_BASH_LEARNING_TIMEOUT=1 \
    FM_STOCK_BASH_RULE_REMINDER_TIMEOUT=1 \
    FM_STOCK_BASH_LANDING_TIMEOUT=1 \
    FM_STOCK_BASH_LANDING_SPEC_TIMEOUT=1 \
    FM_STOCK_BASH_WORKER_TIMING_TIMEOUT=1 \
    FM_STOCK_BASH_TEARDOWN_FARM_TIMEOUT=1 \
    FM_STOCK_BASH_MERGE_TIMEOUT=1 \
    FM_STOCK_BASH_DOORBELL_TIMEOUT=1 \
    FM_STOCK_BASH_LANE_SEND_TIMEOUT=1 \
    FM_STOCK_BASH_PR_OWNER_TIMEOUT=1 \
    FM_STOCK_BASH_FARM_RESULTS_TIMEOUT=1 \
    FM_STOCK_BASH_PR_COMMENT_RELAY_TIMEOUT=1 \
    FM_STOCK_BASH_PR_WAIT_TIMEOUT=1 \
    FM_STOCK_BASH_FRESH_READER_TIMEOUT=1 \
    FM_STOCK_BASH_DISPATCH_DECISION_TIMEOUT=1 \
    FM_STOCK_BASH_DISPATCH_LAUNCH_TIMEOUT=1 \
    "$@" /bin/bash bin/fm-stock-bash-compat.sh 2>&1)
}

test_oversized_route_default_has_runner_headroom() {
  local tmp fakebin record out rc
  tmp=$(fm_test_tmproot fm-stock-bash-compat-default-bounds)
  make_fixture "$tmp"
  fakebin="$tmp/fakebin"
  record="$tmp/oversized-timeout"
  mkdir -p "$fakebin"
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" FM_BEARINGS_TEST_ONLY=oversized-parsed-backlog "*)
    printf '%s\n' "$3" > "$FM_TEST_TIMEOUT_RECORD"
    ;;
  *" FM_BEARINGS_TEST_SKIP_OVERSIZED=1 "*)
    printf '%s\n' "$3" > "$FM_TEST_TIMEOUT_RECORD.suite"
    ;;
esac
shift 3
"$@"
SH
  chmod +x "$fakebin/timeout"

  rc=0
  out=$(cd "$tmp" && env \
    PATH="$fakebin:$PATH" \
    RUNNER_TEMP="$tmp/runner" \
    FM_TEST_TIMEOUT_RECORD="$record" \
    /bin/bash bin/fm-stock-bash-compat.sh 2>&1) || rc=$?
  expect_code 0 "$rc" "default stock Bash compatibility fixture completes"
  [ "$(printf '%s\n' "$out" | grep -c 'Stock Bash consumer passed::')" -eq 40 ] \
    || fail "each stock Bash consumer needs one passing verdict"
  assert_contains "$out" "ok - fixture assertion 1" \
    "default oversized route completes through the public compatibility wrapper"
  assert_present "$record" "default oversized route did not receive a timeout bound"
  [ "$(cat "$record")" = 180 ] \
    || fail "default oversized route needs the proven 180s Bearings runner bound, got $(cat "$record")s"
  assert_present "$record.suite" "default Bearings snapshot suite did not receive a timeout bound"
  [ "$(cat "$record.suite")" = 420 ] \
    || fail "default Bearings snapshot suite needs the 420s bound above its 231-349s macOS CI runtime, got $(cat "$record.suite")s"
  pass "stock Bash compatibility: oversized route uses the proven Bearings runner bound"
}

test_every_hung_consumer_is_named_and_streamed() {
  local key label tmp out rc
  while IFS='|' read -r key label; do
    tmp=$(fm_test_tmproot "fm-stock-bash-compat-$key")
    make_fixture "$tmp"
    rc=0
    out=$(run_fixture "$tmp" env FM_TEST_HANG_CONSUMER="$key") || rc=$?
    expect_code 1 "$rc" "hung $key consumer produces an aggregate compatibility failure"
    assert_contains "$out" "consumer started: $key" \
      "$key consumer streams output before its deadline"
    assert_contains "$out" "Stock Bash consumer timed out::$label exceeded 1s" \
      "$key failure is attributed to its exact consumer"
    [ "$(printf '%s\n' "$out" | grep -Ec "Stock Bash consumer (timed out|failed|incomplete|passed)::$label ")" -eq 1 ] \
      || fail "$key must emit exactly one explicit verdict"
    assert_contains "$out" "one or more stock macOS Bash consumers failed" \
      "$key timeout produces the final compatibility verdict"
    if [ "$key" != merge ] && [ "$key" != landing-conflicts ] && [ "$key" != doorbell ] && [ "$key" != lane-send ] && [ "$key" != pr-owner ] && [ "$key" != farm-results ] && [ "$key" != pr-comment-relay ] && [ "$key" != fresh-reader ] && [ "$key" != openrouter-scan ]; then
      assert_contains "$out" "later consumer completed" \
        "$key timeout does not suppress the later PR 19 consumer"
    fi
  done <<'EOF'
inventory|shell parse sweep
startup-memory|startup sheet budget and shared-preference replay
claude-working-rules|Claude primary local import and hook fallback
memory-rule|quoted memory rule startup rendering
rule-inherit|validated shared rules through local and remote inheritance
startup-sheet|early startup sheet and read-only compaction
hold-clock|hold policy through watcher, supervision and WP1 dispositions
wake-outcomes|wake outcome acknowledgement and custom checks
fleet|fleet snapshot and view
bearings|Bearings snapshot
oversized|Bearings oversized parsed-backlog route
public-followup|public-followup empty-lock register
watch-churn|watcher churn deferral
learning|PR 18 learning-candidate NUL enumeration
startup-rule-reminder|startup correction reminder counters
landing|landing-queue test farm resolve, watcher sweep, and front step-back
landing-spec|landing queue speculative candidate and watcher auto-land
worker-timing|worker timing status and teardown record
teardown-farm|teardown testfarm request ownership
merge|PR 19 local-merge branch resolution
landing-conflicts|post-landing trial merge notification
doorbell|worker gate and job doorbells
lane-send|lane test-service completion delivery
pr-owner|PR owner URL lookup and delivery
farm-results|fallback farm-result delivery and submit worker binding
pr-comment-relay|PR comment relay delivery, cursor and failure wake
pr-wait|PR wait deadline and one-rerun observer
fresh-reader|fresh-reader pre-send model contract
owner-authority|authority CLI through session-start compaction
dispatch-decision|typed dispatch decision record and validator
dispatch-launch|spawn invokes the local launch verdict
openrouter-scan|spawn rejects credentials before OpenRouter launch
EOF
  pass "stock Bash compatibility: every hung consumer is named, streamed, and independently bounded"
}

test_failed_learning_summary_is_named_and_later_merge_runs() {
  local tmp out rc
  tmp=$(fm_test_tmproot fm-stock-bash-compat-learning)
  make_fixture "$tmp"

  rc=0
  out=$(run_fixture "$tmp" env FM_TEST_FAIL_LEARNING=1) || rc=$?
  expect_code 1 "$rc" "failed PR 18 summary produces an aggregate compatibility failure"
  assert_contains "$out" "wait: pid 42 is not a child of this shell" \
    "PR 18 summary streams its Bash incompatibility"
  assert_contains "$out" "Stock Bash consumer failed::PR 18 learning-candidate NUL enumeration exited 2" \
    "PR 18 summary preserves its exact exit status"
  assert_contains "$out" "later consumer completed" \
    "failed PR 18 summary does not suppress the later PR 19 consumer"
  pass "stock Bash compatibility: failed PR 18 summary is named and later consumers run"
}

test_incomplete_consumer_has_one_verdict_and_later_merge_runs() {
  local tmp out rc
  tmp=$(fm_test_tmproot fm-stock-bash-compat-incomplete)
  make_fixture "$tmp"

  rc=0
  out=$(run_fixture "$tmp" env FM_TEST_SHORT_LEARNING=1) || rc=$?
  expect_code 1 "$rc" "incomplete learning summary produces an aggregate failure"
  assert_contains "$out" "Stock Bash consumer incomplete::PR 18 learning-candidate NUL enumeration emitted 0 of 1 expected assertions" \
    "incomplete learning summary has an explicit verdict"
  [ "$(printf '%s\n' "$out" | grep -c 'Stock Bash consumer passed::PR 18 learning-candidate NUL enumeration ')" -eq 0 ] \
    || fail "incomplete learning summary must not also receive a passing verdict"
  assert_contains "$out" "later consumer completed" \
    "incomplete learning summary does not suppress the final consumer"
  pass "stock Bash compatibility: incomplete consumer has one verdict and later consumers run"
}

test_single_consumer_runs_with_own_temp_root() {
  local tmp out rc log_root
  tmp=$(fm_test_tmproot fm-stock-bash-compat-single)
  make_fixture "$tmp"
  mkdir -p "$tmp/local-tmp"
  rc=0
  out=$(cd "$tmp" && env -u RUNNER_TEMP TMPDIR="$tmp/local-tmp" /bin/bash bin/fm-stock-bash-compat.sh --consumer merge 2>&1) || rc=$?
  expect_code 0 "$rc" "a single consumer runs without CI's RUNNER_TEMP"
  log_root=$(printf '%s\n' "$out" | sed -n 's/^stock Bash logs: //p')
  case "$log_root" in
    "$tmp/local-tmp/fm-stock-bash-compat."*) ;;
    *) fail "local log root must honor TMPDIR (got: $log_root)" ;;
  esac
  [ -s "$log_root/stock-bash-PR-19-local-merge-branch-resolution.log" ] \
    || fail "selected consumer must stream its log under the local temp root"
  assert_contains "$out" "stock Bash runtime: /bin/bash " "the child runtime is reported"
  assert_contains "$out" "Stock Bash consumer passed::PR 19 local-merge branch resolution emitted 23 expected assertions" \
    "selected consumer keeps its assertion floor"
  [ "$(printf '%s\n' "$out" | grep -c 'Stock Bash consumer passed::')" -eq 1 ] \
    || fail "single-consumer selection must produce exactly one verdict"
  pass "stock Bash compatibility: one consumer runs locally with its own temp root"
}

test_unknown_consumer_fails_without_running_any() {
  local tmp out rc
  tmp=$(fm_test_tmproot fm-stock-bash-compat-unknown)
  make_fixture "$tmp"
  rc=0
  out=$(cd "$tmp" && env RUNNER_TEMP="$tmp/runner" /bin/bash bin/fm-stock-bash-compat.sh --consumer merg 2>&1) || rc=$?
  expect_code 2 "$rc" "an unmatched consumer ID must not pass"
  assert_contains "$out" "unknown stock Bash consumer: merg" "the unmatched consumer ID is named"
  [ "$(printf '%s\n' "$out" | grep -c 'Stock Bash consumer passed::')" -eq 0 ] \
    || fail "an unmatched consumer ID must run no consumer"
  pass "stock Bash compatibility: an unmatched consumer ID fails instead of passing empty"
}

test_oversized_route_default_has_runner_headroom
test_every_hung_consumer_is_named_and_streamed
test_failed_learning_summary_is_named_and_later_merge_runs
test_incomplete_consumer_has_one_verdict_and_later_merge_runs
test_single_consumer_runs_with_own_temp_root
test_unknown_consumer_fails_without_running_any
