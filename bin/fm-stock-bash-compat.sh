#!/usr/bin/env bash
# fm-stock-bash-compat.sh - run every stock macOS Bash compatibility consumer.
#
# Run under stock macOS Bash 3.2, or set FM_STOCK_BASH_BIN to a Bash 3.2 binary.
# --consumer ID runs one bounded consumer; no argument runs the CI inventory.
# RUNNER_TEMP holds streamed logs; when absent, a local temp root is created.
# FM_STOCK_BASH_*_TIMEOUT values may shorten individual consumer bounds.
# Every consumer is bounded independently, reports its own verdict, and leaves
# later consumers runnable before the aggregate verdict exits nonzero.
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STOCK_BASH=${FM_STOCK_BASH_BIN:-/bin/bash}
PARSE_TIMEOUT=${FM_STOCK_BASH_PARSE_TIMEOUT:-60}
FLEET_TIMEOUT=${FM_STOCK_BASH_FLEET_TIMEOUT:-120}
BEARINGS_TIMEOUT=${FM_STOCK_BASH_BEARINGS_TIMEOUT:-420}
BEARINGS_OVERSIZED_TIMEOUT=${FM_STOCK_BASH_BEARINGS_OVERSIZED_TIMEOUT:-180}
PUBLIC_FOLLOWUP_TIMEOUT=${FM_STOCK_BASH_PUBLIC_FOLLOWUP_TIMEOUT:-60}
WAKE_OUTCOMES_TIMEOUT=${FM_STOCK_BASH_WAKE_OUTCOMES_TIMEOUT:-180}
WATCH_CHURN_TIMEOUT=${FM_STOCK_BASH_WATCH_CHURN_TIMEOUT:-60}
LEARNING_TIMEOUT=${FM_STOCK_BASH_LEARNING_TIMEOUT:-30}
RULE_REMINDER_TIMEOUT=${FM_STOCK_BASH_RULE_REMINDER_TIMEOUT:-30}
MERGE_TIMEOUT=${FM_STOCK_BASH_MERGE_TIMEOUT:-120}
LANDING_TIMEOUT=${FM_STOCK_BASH_LANDING_TIMEOUT:-90}
LANDING_SPEC_TIMEOUT=${FM_STOCK_BASH_LANDING_SPEC_TIMEOUT:-240}
WORKER_TIMING_TIMEOUT=${FM_STOCK_BASH_WORKER_TIMING_TIMEOUT:-30}
TEARDOWN_FARM_TIMEOUT=${FM_STOCK_BASH_TEARDOWN_FARM_TIMEOUT:-90}
DOORBELL_TIMEOUT=${FM_STOCK_BASH_DOORBELL_TIMEOUT:-90}
LANE_SEND_TIMEOUT=${FM_STOCK_BASH_LANE_SEND_TIMEOUT:-90}
PR_OWNER_TIMEOUT=${FM_STOCK_BASH_PR_OWNER_TIMEOUT:-30}
FARM_RESULTS_TIMEOUT=${FM_STOCK_BASH_FARM_RESULTS_TIMEOUT:-90}
PR_COMMENT_RELAY_TIMEOUT=${FM_STOCK_BASH_PR_COMMENT_RELAY_TIMEOUT:-90}
PR_WAIT_TIMEOUT=${FM_STOCK_BASH_PR_WAIT_TIMEOUT:-30}
FRESH_READER_TIMEOUT=${FM_STOCK_BASH_FRESH_READER_TIMEOUT:-30}
FIX_STAGE_TIMEOUT=${FM_STOCK_BASH_FIX_STAGE_TIMEOUT:-90}
DISPATCH_DECISION_TIMEOUT=${FM_STOCK_BASH_DISPATCH_DECISION_TIMEOUT:-60}
DISPATCH_LAUNCH_TIMEOUT=${FM_STOCK_BASH_DISPATCH_LAUNCH_TIMEOUT:-90}
REQUEST_INTAKE_TIMEOUT=${FM_STOCK_BASH_REQUEST_INTAKE_TIMEOUT:-120}
HOLD_CLOCK_TIMEOUT=${FM_STOCK_BASH_HOLD_CLOCK_TIMEOUT:-120}
WATCH_STAGE_TIMEOUT=${FM_STOCK_BASH_WATCH_STAGE_TIMEOUT:-120}
selected=all
if [ "$#" -gt 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != --consumer ]; then
    echo "usage: $0 [--consumer parse|startup-memory|claude-working-rules|memory-rule|rule-inherit|startup-sheet|fleet|bearings|oversized|public-followup|watch-churn|watch-stage|learning|rule-reminder|startup-rule-reminder|merge|pr-decide|landing|landing-spec|landing-conflicts|worker-timing|teardown-farm|doorbell|lane-send|pr-owner|farm-results|pr-comment-relay|pr-wait|wake-outcomes|fresh-reader|remote-landing|remote-export|remote-child|fix-stage|dispatch-decision|dispatch-launch|openrouter-scan|request-intake|owner-authority|hold-clock]" >&2
    exit 2
  fi
  selected=$2
fi
if [ -z "${RUNNER_TEMP:-}" ]; then
  RUNNER_TEMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-stock-bash-compat.XXXXXX")
  echo "stock Bash logs: $RUNNER_TEMP"
fi
validate_timeout() {
  case "$2" in
    ''|*[!0-9]*|0) echo "::error::$1 must be a positive integer"; exit 2 ;;
  esac
}
validate_timeout FM_STOCK_BASH_PARSE_TIMEOUT "$PARSE_TIMEOUT"
validate_timeout FM_STOCK_BASH_HOLD_CLOCK_TIMEOUT "$HOLD_CLOCK_TIMEOUT"
validate_timeout FM_STOCK_BASH_WATCH_STAGE_TIMEOUT "$WATCH_STAGE_TIMEOUT"
validate_timeout FM_STOCK_BASH_FLEET_TIMEOUT "$FLEET_TIMEOUT"
validate_timeout FM_STOCK_BASH_BEARINGS_TIMEOUT "$BEARINGS_TIMEOUT"
validate_timeout FM_STOCK_BASH_BEARINGS_OVERSIZED_TIMEOUT "$BEARINGS_OVERSIZED_TIMEOUT"
validate_timeout FM_STOCK_BASH_PUBLIC_FOLLOWUP_TIMEOUT "$PUBLIC_FOLLOWUP_TIMEOUT"
validate_timeout FM_STOCK_BASH_WAKE_OUTCOMES_TIMEOUT "$WAKE_OUTCOMES_TIMEOUT"
validate_timeout FM_STOCK_BASH_WATCH_CHURN_TIMEOUT "$WATCH_CHURN_TIMEOUT"
validate_timeout FM_STOCK_BASH_LEARNING_TIMEOUT "$LEARNING_TIMEOUT"
validate_timeout FM_STOCK_BASH_RULE_REMINDER_TIMEOUT "$RULE_REMINDER_TIMEOUT"
validate_timeout FM_STOCK_BASH_MERGE_TIMEOUT "$MERGE_TIMEOUT"
validate_timeout FM_STOCK_BASH_LANDING_TIMEOUT "$LANDING_TIMEOUT"
validate_timeout FM_STOCK_BASH_LANDING_SPEC_TIMEOUT "$LANDING_SPEC_TIMEOUT"
validate_timeout FM_STOCK_BASH_WORKER_TIMING_TIMEOUT "$WORKER_TIMING_TIMEOUT"
validate_timeout FM_STOCK_BASH_TEARDOWN_FARM_TIMEOUT "$TEARDOWN_FARM_TIMEOUT"
validate_timeout FM_STOCK_BASH_DOORBELL_TIMEOUT "$DOORBELL_TIMEOUT"
validate_timeout FM_STOCK_BASH_LANE_SEND_TIMEOUT "$LANE_SEND_TIMEOUT"
validate_timeout FM_STOCK_BASH_PR_OWNER_TIMEOUT "$PR_OWNER_TIMEOUT"
validate_timeout FM_STOCK_BASH_FARM_RESULTS_TIMEOUT "$FARM_RESULTS_TIMEOUT"
validate_timeout FM_STOCK_BASH_PR_COMMENT_RELAY_TIMEOUT "$PR_COMMENT_RELAY_TIMEOUT"
validate_timeout FM_STOCK_BASH_PR_WAIT_TIMEOUT "$PR_WAIT_TIMEOUT"
validate_timeout FM_STOCK_BASH_FRESH_READER_TIMEOUT "$FRESH_READER_TIMEOUT"
validate_timeout FM_STOCK_BASH_FIX_STAGE_TIMEOUT "$FIX_STAGE_TIMEOUT"
validate_timeout FM_STOCK_BASH_DISPATCH_DECISION_TIMEOUT "$DISPATCH_DECISION_TIMEOUT"
validate_timeout FM_STOCK_BASH_DISPATCH_LAUNCH_TIMEOUT "$DISPATCH_LAUNCH_TIMEOUT"
validate_timeout FM_STOCK_BASH_REQUEST_INTAKE_TIMEOUT "$REQUEST_INTAKE_TIMEOUT"

# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

echo "stock Bash timeout mechanism: $(fm_timeout_mechanism)"
# shellcheck disable=SC2016 # BASH_VERSION expands in the child stock Bash.
echo "stock Bash runtime: $STOCK_BASH $("$STOCK_BASH" -c 'echo "$BASH_VERSION"' 2>/dev/null || echo unknown)"
compatibility_failed=0
ran_consumer=0
run_consumer() {
  id=$1
  label=$2
  seconds=$3
  expected=$4
  shift 4
  [ "$selected" = all ] || [ "$selected" = "$id" ] || return 0
  ran_consumer=1
  output="$RUNNER_TEMP/stock-bash-${label//[^A-Za-z0-9]/-}.log"
  echo "::group::$label"
  set +e
  fm_run_timed "$seconds" "$@" 2>&1 | tee "$output"
  consumer_rc=${PIPESTATUS[0]}
  set -e
  echo "::endgroup::"
  if [ "$consumer_rc" -eq 124 ]; then
    echo "::error title=Stock Bash consumer timed out::$label exceeded ${seconds}s"
    compatibility_failed=1
    return 0
  fi
  if [ "$consumer_rc" -ne 0 ]; then
    echo "::error title=Stock Bash consumer failed::$label exited $consumer_rc"
    compatibility_failed=1
    return 0
  fi
  pass_count=$(grep -c '^ok - ' "$output" || true)
  if [ "$pass_count" -ne "$expected" ]; then
    echo "::error title=Stock Bash consumer incomplete::$label emitted $pass_count of $expected expected assertions"
    compatibility_failed=1
    return 0
  fi
  echo "::notice title=Stock Bash consumer passed::$label emitted $pass_count expected assertions"
}

shell_inventory="$RUNNER_TEMP/fm-shell-inventory"
# shellcheck disable=SC2016 # Variables expand in the child stock Bash.
run_consumer parse "shell parse sweep" "$PARSE_TIMEOUT" 0 "$STOCK_BASH" -c '
  root=$1
  stock_bash=$2
  shell_inventory=$3
  "$root/bin/fm-lint.sh" --list-files > "$shell_inventory" || exit $?
  [ -s "$shell_inventory" ] || {
    echo "::error::stock Bash shell inventory is empty"
    exit 1
  }
  parse_fail=0
  while IFS= read -r file; do
    "$stock_bash" -n "$file" || {
      echo "::error::stock macOS Bash 3.2 failed to parse $file"
      parse_fail=1
    }
  done < "$shell_inventory"
  [ "$parse_fail" -eq 0 ]
' _ "$ROOT" "$STOCK_BASH" "$shell_inventory"
# Keep executable helpers and fixture shebangs on the selected runtime too.
memory_runtime_dir="$RUNNER_TEMP/startup-memory-runtime"
mkdir -p "$memory_runtime_dir"
ln -sf "$STOCK_BASH" "$memory_runtime_dir/bash"
run_consumer startup-memory "startup sheet budget and shared-preference replay" "$FLEET_TIMEOUT" 3 \
  env PATH="$memory_runtime_dir:$PATH" FM_TEST_BASE_PATH="$memory_runtime_dir:$PATH" FM_STARTUP_MEMORY_TEST_ONLY=delivery \
  "$STOCK_BASH" "$ROOT/tests/fm-startup-memory-budget.test.sh"
run_consumer claude-working-rules "Claude primary local import and hook fallback" "$FLEET_TIMEOUT" 1 \
  env PATH="$memory_runtime_dir:$PATH" FM_TEST_BASE_PATH="$memory_runtime_dir:$PATH" \
  "$STOCK_BASH" "$ROOT/tests/fm-claude-working-rules.test.sh"
run_consumer memory-rule "quoted memory rule startup rendering" "$FLEET_TIMEOUT" 1 \
  env PATH="$memory_runtime_dir:$PATH" FM_TEST_BASE_PATH="$memory_runtime_dir:$PATH" \
  "$STOCK_BASH" "$ROOT/tests/fm-memory-rule.test.sh"
run_consumer rule-inherit "validated shared rules through local and remote inheritance" "$FLEET_TIMEOUT" 11 \
  env PATH="$memory_runtime_dir:$PATH" FM_TEST_BASE_PATH="$memory_runtime_dir:$PATH" \
  "$STOCK_BASH" "$ROOT/tests/fm-shared-captain-inheritance.test.sh"
run_consumer startup-sheet "early startup sheet and read-only compaction" "$FLEET_TIMEOUT" 2 \
  env PATH="$memory_runtime_dir:$PATH" FM_TEST_BASE_PATH="$memory_runtime_dir:$PATH" FM_SESSION_START_TEST_ONLY=sheet-delivery \
  "$STOCK_BASH" "$ROOT/tests/fm-session-start.test.sh"
run_consumer wake-outcomes "wake outcome acknowledgement and custom checks" "$WAKE_OUTCOMES_TIMEOUT" 10 \
  "$STOCK_BASH" "$ROOT/tests/fm-wake-outcomes.test.sh"
run_consumer fleet "fleet snapshot and view" "$FLEET_TIMEOUT" 18 \
  "$STOCK_BASH" "$ROOT/tests/fm-fleet-snapshot-view.test.sh"
# Keep the oversized parsed-backlog route separate from the 60-case suite.
# Its own bound preserves a verdict when that CPU-heavy route stalls on Bash 3.2.
run_consumer bearings "Bearings snapshot" "$BEARINGS_TIMEOUT" 60 \
  env FM_BEARINGS_TEST_SKIP_OVERSIZED=1 \
  "$STOCK_BASH" "$ROOT/tests/fm-bearings-snapshot.test.sh"
run_consumer oversized "Bearings oversized parsed-backlog route" "$BEARINGS_OVERSIZED_TIMEOUT" 1 \
  env FM_BEARINGS_TEST_ONLY=oversized-parsed-backlog \
  "$STOCK_BASH" "$ROOT/tests/fm-bearings-snapshot.test.sh"
run_consumer public-followup "public-followup empty-lock register" "$PUBLIC_FOLLOWUP_TIMEOUT" 1 \
  env FM_TEST_ONLY=test_first_register_succeeds_with_empty_lock_list_under_bash32 \
  "$STOCK_BASH" "$ROOT/tests/fm-public-followup.test.sh"
run_consumer watch-churn "watcher churn deferral" "$WATCH_CHURN_TIMEOUT" 1 \
  env FM_TEST_ONLY=test_turn_ended_churn_existing_marker_absorbed \
  "$STOCK_BASH" "$ROOT/tests/fm-watch-triage.test.sh"
run_consumer watch-stage "watch stage diagnostics from the watcher through the guard" "$WATCH_STAGE_TIMEOUT" 4 \
  env PATH="$memory_runtime_dir:$PATH" FM_TEST_BASE_PATH="$memory_runtime_dir:$PATH" \
  FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-watch-stage-timing.test.sh"
run_consumer learning "PR 18 learning-candidate NUL enumeration" "$LEARNING_TIMEOUT" 1 \
  env FM_LEARNING_TEST_ONLY=stock-bash-summary-enumeration \
  "$STOCK_BASH" "$ROOT/tests/fm-learning-candidate.test.sh"
run_consumer rule-reminder "captured correction command reminder" "$RULE_REMINDER_TIMEOUT" 1 \
  "$STOCK_BASH" "$ROOT/tests/fm-rule-guard.test.sh"
run_consumer startup-rule-reminder "startup correction reminder counters" "$RULE_REMINDER_TIMEOUT" 1 \
  env FM_SESSION_START_TEST_ONLY=correction-reminder \
  "$STOCK_BASH" "$ROOT/tests/fm-session-start.test.sh"
# The watcher poll calls fm-landing-queue-sweep.sh and fm-landing-auto-land.sh.
merge_assertions=23
if [ "${FM_SKIP_TESTFARM:-}" = 1 ]; then
  if [ "$selected" = all ] || [ "$selected" = landing ]; then
    ran_consumer=1
    echo '::notice::Skipping stock Bash landing queue farm checks: TESTFARM_READ_TOKEN is absent.'
  fi
  merge_assertions=20
else
  run_consumer landing "landing-queue test farm resolve, watcher sweep, and front step-back" "$LANDING_TIMEOUT" 12 \
    env FM_LANDING_QUEUE_TEST_ONLY=farm \
    "$STOCK_BASH" "$ROOT/tests/fm-landing-queue.test.sh"
fi
run_consumer landing-spec "landing queue speculative candidate and watcher auto-land" "$LANDING_SPEC_TIMEOUT" 20 \
  env FM_LANDING_QUEUE_TEST_ONLY=spec \
  "$STOCK_BASH" "$ROOT/tests/fm-landing-queue.test.sh"
run_consumer worker-timing "worker timing status and teardown record" "$WORKER_TIMING_TIMEOUT" 6 \
  "$STOCK_BASH" "$ROOT/tests/fm-worker-timing.test.sh"
run_consumer teardown-farm "teardown testfarm request ownership" "$TEARDOWN_FARM_TIMEOUT" 5 \
  env FM_TEARDOWN_TEST_ONLY=farm \
  "$STOCK_BASH" "$ROOT/tests/fm-teardown.test.sh"
run_consumer merge "PR 19 local-merge branch resolution" "$MERGE_TIMEOUT" "$merge_assertions" \
  "$STOCK_BASH" "$ROOT/tests/fm-merge-local.test.sh"
run_consumer pr-decide "guarded PR decision and single-use merge receipt" "$MERGE_TIMEOUT" 12 \
  env BASH_ENV= FM_DECIDE_TEST_BASH="$STOCK_BASH" \
  "$STOCK_BASH" "$ROOT/tests/fm-pr-decide.test.sh"
run_consumer landing-conflicts "post-landing trial merge notification" "$MERGE_TIMEOUT" 4 \
  "$STOCK_BASH" "$ROOT/tests/fm-landing-conflicts.test.sh"
run_consumer doorbell "worker gate and job doorbells" "$DOORBELL_TIMEOUT" 5 \
  env FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-worker-doorbell.test.sh"
run_consumer lane-send "lane test-service completion delivery" "$LANE_SEND_TIMEOUT" 6 \
  env FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-lane-send.test.sh"
run_consumer pr-owner "PR owner URL lookup and delivery" "$PR_OWNER_TIMEOUT" 4 \
  env FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-pr-owner.test.sh"
# The watcher poll calls fm-farm-results.py, which delivers through fm-send.sh.
run_consumer farm-results "fallback farm-result delivery and submit worker binding" "$FARM_RESULTS_TIMEOUT" 9 \
  env FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-farm-results.test.sh"
# The watcher starts fm-pr-comment-relay.py, which delivers through fm-send.sh and queues wakes through fm-wake-lib.sh.
run_consumer pr-comment-relay "PR comment relay delivery, cursor and failure wake" "$PR_COMMENT_RELAY_TIMEOUT" 15 \
  env FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-pr-comment-relay.test.sh"
remote_landing_assertions=14
[ "${FM_SKIP_TESTFARM:-}" != 1 ] || remote_landing_assertions=11
run_consumer pr-wait "PR wait deadline and one-rerun observer" "$PR_WAIT_TIMEOUT" 1 \
  "$STOCK_BASH" "$ROOT/tests/fm-pr-wait.test.sh"
run_consumer owner-authority "authority CLI through session-start compaction" "$FRESH_READER_TIMEOUT" 1 \
  env FM_SESSION_START_TEST_ONLY=owner-authority \
  "$STOCK_BASH" "$ROOT/tests/fm-session-start.test.sh"
run_consumer fresh-reader "fresh-reader pre-send model contract" "$FRESH_READER_TIMEOUT" 1 \
  "$STOCK_BASH" "$ROOT/tests/fm-fresh-reader.test.sh"
run_consumer remote-landing "remote branch import and workstation landing" "$MERGE_TIMEOUT" "$remote_landing_assertions" \
  "$STOCK_BASH" "$ROOT/tests/fm-remote-landing.test.sh"
run_consumer remote-export "remote local-only brief launch and promotion" "$MERGE_TIMEOUT" 1 \
  env FM_TASK_DELIVERY_TEST_ONLY=remote-local "$STOCK_BASH" "$ROOT/tests/fm-task-delivery.test.sh"
run_consumer remote-child "remote secondmate child heartbeat and parent ack" "$MERGE_TIMEOUT" 4 \
  "$STOCK_BASH" "$ROOT/tests/fm-remote-child-check.test.sh"
# Covers watcher scan/surface, PR and merge boundaries, and board projection.
run_consumer fix-stage "per-fix stage boundaries and consumers" "$FIX_STAGE_TIMEOUT" 10 \
  "$STOCK_BASH" "$ROOT/tests/fm-fix-stage.test.sh"
run_consumer dispatch-decision "typed dispatch decision record and validator" "$DISPATCH_DECISION_TIMEOUT" 22 \
  "$STOCK_BASH" "$ROOT/tests/fm-dispatch-resolve.test.sh"
run_consumer dispatch-launch "spawn invokes the local launch verdict" "$DISPATCH_LAUNCH_TIMEOUT" 1 \
  env FM_ROUTING_LAUNCH_ONLY=1 "$STOCK_BASH" "$ROOT/tests/fm-spawn-dispatch-profile.test.sh"
run_consumer openrouter-scan "spawn rejects credentials before OpenRouter launch" "$DISPATCH_LAUNCH_TIMEOUT" 1 \
  env FM_OPENROUTER_SCAN_ONLY=1 "$STOCK_BASH" "$ROOT/tests/fm-spawn-dispatch-profile.test.sh"
# Intake calls the existing home-addressed backlog and captain-hold shells.
run_consumer request-intake "multi-action request backlog and hold entrypoints" "$REQUEST_INTAKE_TIMEOUT" 6 \
  env FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-request-intake.test.sh"
run_consumer hold-clock "hold policy through watcher, supervision and WP1 dispositions" "$HOLD_CLOCK_TIMEOUT" 4 \
  env FM_HOLD_CLOCK_ONLY=1 FM_STOCK_BASH_BIN="$STOCK_BASH" "$STOCK_BASH" "$ROOT/tests/fm-captain-hold-lifecycle.test.sh"
[ "$ran_consumer" -eq 1 ] || {
  echo "::error::unknown stock Bash consumer: $selected" >&2
  exit 2
}
[ "$compatibility_failed" -eq 0 ] || {
  echo "::error::one or more stock macOS Bash consumers failed or did not return a verdict"
  exit 1
}
