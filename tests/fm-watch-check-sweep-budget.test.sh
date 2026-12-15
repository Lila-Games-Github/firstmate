#!/usr/bin/env bash
# Exercise the real watcher and authenticated check registration in private homes.
set -u
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-check-sweep-budget)
CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
REGISTER="$ROOT/bin/fm-check-register.sh"
UNREGISTER="$ROOT/bin/fm-check-unregister.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

register_check() {  # <home> <id> <body>
  local home=$1 id=$2 body=$3
  printf '#!/usr/bin/env bash\n%s\n' "$body" > "$home/state/$id.check.sh"
  chmod 0700 "$home/state/$id.check.sh"
  FM_HOME="$home" "$REGISTER" "$id" >/dev/null || fail "could not register $id"
}

checkpoint() {  # <home> <seconds> <budget>
  FM_HOME="$1" FM_TESTFARM_BIN=/bin/false FM_POLL=1 FM_SIGNAL_GRACE=1 FM_HEARTBEAT=999999 \
    FM_WATCH_HANDLING_SUCCESSOR=1 \
    FM_CHECK_INTERVAL="${4:-999999}" FM_CHECK_TIMEOUT=3 FM_CHECK_SWEEP_BUDGET="$3" \
    "$CHECKPOINT" --seconds "$2"
}

wait_for_file() {  # <path> <seconds>
  local path=$1 seconds=$2 i
  for ((i=0; i<seconds*10; i++)); do
    [ -e "$path" ] && return 0
    sleep 0.1
  done
  return 1
}

test_partial_pass_survives_restart_and_bounds_signal() {
  local home first second rc start elapsed count completed=0
  home=$(make_home restart-signal)
  for id in a b c d e f g h i j k l; do
    register_check "$home" "$id" "sleep 0.3; printf '%s\\n' '$id' >> '$home/ran'"
  done
  first="$home/first.out"
  checkpoint "$home" 20 6 > "$first" 2> "$home/first.err" &
  local watcher=$!
  wait_for_file "$home/state/.check-pass" 15 || fail "watcher did not start its first pass: $(cat "$first" "$home/first.err")"
  wait_for_file "$home/ran" 15 || fail "first check did not finish before the status-latency probe"
  # The status is a real file append; it must surface after at most one slice.
  start=$SECONDS
  printf 'done: completed while checks are due\n' > "$home/state/worker.status"
  rc=0
  wait "$watcher" || rc=$?
  elapsed=$((SECONDS - start))
  [ "$rc" -eq 0 ] || fail "signal did not wake the first checkpoint: $(cat "$home/first.err")"
  assert_contains "$(cat "$first")" 'signal:' "status signal was not surfaced"
  [ "$elapsed" -le 10 ] || fail "signal latency $elapsed s exceeded 6 s slice plus poll/grace and 2 s tolerance"
  [ -e "$home/state/.check-pass" ] || fail "early wake lost the unfinished pass"
  # The next watcher uses the durable identity queue, without replaying a.
  second="$home/second.out"
  rc=0
  checkpoint "$home" 20 6 > "$second" 2> "$home/second.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "restart did not remain quiet: $(cat "$second" "$home/second.err")"
  for id in a b c d e f g h i j k l; do
    count=$(rg -c "^$id$" "$home/ran" 2>/dev/null || true)
    [ -z "$count" ] || [ "$count" = 1 ] || fail "check $id completed $count times across restart; completed=$(cat "$home/ran"); triage=$(cat "$home/state/.watch-triage.log")"
    # A check may time out under CI load and must not be counted as successful.
    [ "$count" != 1 ] || completed=$((completed + 1))
  done
  [ "$completed" -ge 8 ] || fail "only $completed of 12 slow checks completed across the restart"
  [ -e "$home/state/.last-check" ] || fail "full pass did not update last-check"
  assert_contains "$(cat "$home/state/.watch-triage.log")" 'deferred=' "bounded sweep metrics missing"
  pass "partial pass resumes by identity and a real status surfaces within one budgeted slice"
}

test_timeout_does_not_consume_partial_output_or_starve_next() {
  local home rc
  home=$(make_home timeout)
  register_check "$home" a "printf 'merged\\n'; trap '' TERM; while :; do sleep 1; done"
  register_check "$home" b "printf 'later-check\\n'"
  rc=0
  checkpoint "$home" 15 6 > "$home/out" 2> "$home/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "later check did not wake after timeout: $(cat "$home/out" "$home/err")"
  assert_contains "$(cat "$home/out")" 'b.check.sh' "next check did not run"
  ! rg -q 'merged' "$home/out" || fail "partial timed-out output was delivered"
  rc=0
  checkpoint "$home" 15 6 0 > "$home/again.out" 2> "$home/again.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "repeated first timeout blocked the later check"
  assert_contains "$(cat "$home/again.out")" 'b.check.sh' "later check starved on repeated timeout"
  ! rg -q 'merged' "$home/again.out" || fail "repeated timeout delivered partial output"
  pass "TERM-resistant repeated timeout discards partial output and never starves the next check"
}

test_removed_and_added_checks_reconcile_by_identity() {
  local home rc
  home=$(make_home changed-pass)
  register_check "$home" a "sleep 2; printf 'a\\n' >> '$home/ran'"
  register_check "$home" z "printf 'z\\n' >> '$home/ran'"
  checkpoint "$home" 20 5 > "$home/first.out" 2> "$home/first.err" &
  local watcher=$!
  wait_for_file "$home/state/.check-pass" 15 || fail "changed-pass watcher did not begin"
  printf 'done: stop after the first slice\n' > "$home/state/worker.status"
  rc=0
  wait "$watcher" || rc=$?
  [ "$rc" -eq 0 ] || fail "changed-pass signal did not surface"
  FM_HOME="$home" "$UNREGISTER" z >/dev/null || fail "could not remove pending check"
  register_check "$home" y "printf 'new-check\\n'"
  rc=0
  checkpoint "$home" 12 5 > "$home/second.out" 2> "$home/second.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "new check was not visited after restart: $(cat "$home/second.err")"
  assert_contains "$(cat "$home/second.out")" 'new-check' "inserted check was missed"
  [ ! -s "$home/ran" ] || ! rg -q '^z$' "$home/ran" || fail "removed check ran"
  pass "removed identity is skipped and an inserted check is scheduled during the unfinished pass"
}

test_contribution_and_rejection_survive_early_wakes() {
  local home rc
  home=$(make_home carried-results)
  register_check "$home" contributions "printf 'contribution-wake: check: contributions one\\ncontribution diagnostic\\n'"
  printf '#!/usr/bin/env bash\nprintf "untrusted\\n"\n' > "$home/state/z-untrusted.check.sh"
  chmod 0700 "$home/state/z-untrusted.check.sh"
  rc=0
  checkpoint "$home" 20 6 > "$home/first.out" 2> "$home/first.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "contribution check did not wake: $(cat "$home/first.out" "$home/first.err")"
  assert_contains "$(cat "$home/first.out")" 'contribution diagnostic' "contribution diagnostic missing"
  assert_contains "$(cat "$home/first.out")" 'check: contributions one' "contribution wake was lost"
  rc=0
  checkpoint "$home" 20 6 > "$home/second.out" 2> "$home/second.err" || rc=$?
  [ "$rc" -eq 0 ] || fail "rejected check did not wake"
  assert_contains "$(cat "$home/second.out")" 'rejected unauthenticated state checks' "known-bad unregistered check was accepted"
  ! rg -q 'check.sh: untrusted' "$home/second.out" || fail "unregistered check executed"
  pass "contribution output and rejected-check evidence survive separate early wakes"
}

test_repeated_signals_cannot_starve_the_pass() {
  local home round rc id count
  home=$(make_home repeated-signals)
  for id in a b c d e f; do
    register_check "$home" "$id" "sleep 0.3; printf '%s\\n' '$id' >> '$home/ran'"
  done
  for round in 1 2 3 4 5 6; do
    checkpoint "$home" 25 5 > "$home/out-$round" 2> "$home/err-$round" &
    local watcher=$!
    wait_for_file "$home/state/.last-watcher-beat" 15 || fail "watcher $round did not beat"
    printf 'done: signal %s\n' "$round" > "$home/state/signal-$round.status"
    rc=0
    wait "$watcher" || rc=$?
    [ "$rc" -eq 0 ] || fail "signal $round did not surface: $(cat "$home/out-$round" "$home/err-$round")"
    assert_contains "$(cat "$home/out-$round")" 'signal:' "signal $round was missed"
    [ ! -e "$home/state/.check-pass" ] && break
    # Remove the prior beacon so this wait observes the next watcher.
    unlink "$home/state/.last-watcher-beat"
  done
  for id in a b c d e f; do
    count=$(rg -c "^$id$" "$home/ran" 2>/dev/null || true)
    [ "$count" = 1 ] || fail "continuous signals left check $id with $count executions"
  done
  pass "one signal per cycle still lets the finite check pass finish"
}

test_partial_pass_survives_restart_and_bounds_signal
test_timeout_does_not_consume_partial_output_or_starve_next
test_removed_and_added_checks_reconcile_by_identity
test_contribution_and_rejection_survive_early_wakes
test_repeated_signals_cannot_starve_the_pass
