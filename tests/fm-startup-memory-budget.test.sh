#!/usr/bin/env bash
# Behavioral coverage for the visible startup-memory budget, its safe parser,
# accounting command, primary-to-secondmate convergence, and exact reread bytes.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-startup-memory-budget)
BUDGET="$ROOT/bin/fm-startup-memory-budget.sh"
BOOTSTRAP="$ROOT/bin/fm-bootstrap.sh"
CONFIG_PUSH="$ROOT/bin/fm-config-push.sh"

make_fake_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
fi
exit 0
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'quota-axi 0.1.29 (fake)'
fi
exit 0
SH
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
fi
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake)'
elif [ "${1:-} ${2:-} ${3:-}" = 'axi run --help' ]; then
  printf '%s\n' 'Usage: no-mistakes axi run --target-branch <branch>'
fi
SH
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-}:${2:-}" in
  --version:*) printf '%s\n' '0.2.4' ;;
  update:--help) printf '%s\n' '--archive-body' ;;
  mv:--help) printf '%s\n' 'usage: tasks-axi mv <id> [<id>...]' ;;
esac
SH
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_TMUX_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_TMUX_LOG"
case "$*" in
  *display-message*'#{pane_current_command}'*) printf '%s\n' codex ;;
  *display-message*'#{pane_id}'*) printf '%s\n' '%1' ;;
  *display-message*'#{cursor_y}'*) printf '%s\n' 0 ;;
  *list-windows*) printf '%s\n' fm-sm ;;
  *capture-pane*) printf '❯\n' ;;
esac
exit 0
SH
  chmod +x "$fakebin"/*
  printf '%s\n' "$fakebin"
}

new_bootstrap_world() {
  local name=$1 world root home
  world="$TMP_ROOT/$name"
  root="$world/root"
  home="$world/home"
  mkdir -p "$home/config" "$home/data" "$home/state" "$root/bin"
  git init -q -b main "$root"
  printf '%s\n' 'config/' > "$root/.gitignore"
  printf '%s\n' '# Firstmate test root' > "$root/AGENTS.md"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$root/bin/placeholder.sh"
  chmod +x "$root/bin/placeholder.sh"
  git -C "$root" add -A
  git -C "$root" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm initial
  printf '%s|%s\n' "$root" "$home"
}

run_bootstrap() {
  local root=$1 home=$2 fakebin=$3
  PATH="$fakebin:$BASE_PATH" FM_BACKEND=tmux FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    "$BOOTSTRAP"
}

test_primary_bootstrap_materializes_visible_default() {
  local rec root home fakebin out second
  rec=$(new_bootstrap_world materialize)
  root=${rec%%|*}
  home=${rec#*|}
  fakebin=$(make_fake_toolchain "$TMP_ROOT/materialize")

  out=$(run_bootstrap "$root" "$home" "$fakebin")
  [ -z "$out" ] || fail "default materialization should stay quiet, got: $out"
  [ "$(<"$home/config/startup-memory-budget")" = 7500 ] \
    || fail "bootstrap did not materialize the visible 7500 default"
  [ "$(FM_HOME="$home" "$BUDGET" read)" = 7500 ] \
    || fail "read command did not expose the generated default"

  printf '321\n' > "$home/config/startup-memory-budget"
  run_bootstrap "$root" "$home" "$fakebin" >/dev/null
  [ "$(<"$home/config/startup-memory-budget")" = 321 ] \
    || fail "bootstrap replaced a valid captain-selected budget"

  second="$TMP_ROOT/materialize/secondmate"
  mkdir -p "$second/config" "$second/data" "$second/state"
  printf '%s\n' sm > "$second/.fm-secondmate-home"
  run_bootstrap "$root" "$second" "$fakebin" >/dev/null
  [ ! -e "$second/config/startup-memory-budget" ] \
    || fail "secondmate bootstrap created an independent budget instead of awaiting inheritance"
  pass "primary bootstrap materializes only the visible default and preserves valid captain choices"
}

expect_rejected_read() {
  local home=$1 expected=$2 out rc
  set +e
  out=$(FM_HOME="$home" "$BUDGET" read 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "unsafe budget unexpectedly parsed: $expected"
  assert_contains "$out" "$expected" "unsafe budget rejection was not specific"
}

test_safe_parser_rejects_ambiguous_and_unsafe_values() {
  local home outside
  home="$TMP_ROOT/parser-home"
  mkdir -p "$home/config" "$home/data"
  printf '42\n' > "$home/config/startup-memory-budget"
  [ "$(FM_HOME="$home" "$BUDGET" read)" = 42 ] || fail "valid positive decimal budget was rejected"

  printf '0\n' > "$home/config/startup-memory-budget"
  expect_rejected_read "$home" 'value must be one positive decimal integer'
  printf '42\nextra\n' > "$home/config/startup-memory-budget"
  expect_rejected_read "$home" 'value must be one positive decimal integer'
  printf '+42\n' > "$home/config/startup-memory-budget"
  expect_rejected_read "$home" 'value must be one positive decimal integer'

  outside="$TMP_ROOT/parser-outside"
  printf '77\n' > "$outside"
  rm -f "$home/config/startup-memory-budget"
  ln -s "$outside" "$home/config/startup-memory-budget"
  expect_rejected_read "$home" 'file is symlinked'
  [ "$(<"$outside")" = 77 ] || fail "symlink rejection changed its external target"

  rm -f "$home/config/startup-memory-budget"
  ln "$outside" "$home/config/startup-memory-budget"
  expect_rejected_read "$home" 'file is hardlinked'
  [ "$(<"$outside")" = 77 ] || fail "hardlink rejection changed its external source"

  rm -f "$home/config/startup-memory-budget"
  rm -rf "$home/config"
  ln -s "$TMP_ROOT/parser-config-target" "$home/config"
  mkdir -p "$TMP_ROOT/parser-config-target"
  printf '88\n' > "$TMP_ROOT/parser-config-target/startup-memory-budget"
  expect_rejected_read "$home" 'config directory is symlinked'
  pass "budget parser accepts one exact positive value and rejects malformed or unsafe inputs"
}

test_budget_accounting_reports_injected_payload_and_safe_failure() {
  local home out rc outside expected actual
  home="$TMP_ROOT/accounting-home"
  mkdir -p "$home/config" "$home/data"
  printf '7500\n' > "$home/config/startup-memory-budget"
  printf 'SYNTHETIC_PRIVATE_PREFERENCE\n' > "$home/data/captain.md"
  printf 'SYNTHETIC_LEGACY_SHARED\n' > "$home/data/captain-shared.md"
  printf 'SYNTHETIC_PRIVATE_LEARNING\n' > "$home/data/learnings.md"
  out=$(FM_HOME="$home" "$BUDGET" report) || fail "report failed"
  assert_contains "$out" 'injected_input_count=2' "wrong inventory count"
  assert_contains "$out" 'budget_status=within-budget' "placeholder exceeds ordinary budget"
  assert_not_contains "$out" 'file=data/captain.md ' "legacy preference still counted as injected"
  assert_not_contains "$out" 'file=data/learnings.md ' "legacy learning still counted as injected"
  expected=$(FM_HOME="$home" "$ROOT/bin/fm-startup-memory.sh" emit | LC_ALL=C wc -c | tr -d '[:space:]')
  actual=$(printf '%s\n' "$out" | awk '/^file=/{for(i=1;i<=NF;i++)if($i~/^bytes=/){sub(/^bytes=/,"",$i);sum+=$i}}END{print sum}')
  [ "$expected" = "$actual" ] || fail "loaded $expected bytes but budget counted $actual"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-startup-memory.sh" emit)
  assert_contains "$out" 'WORKING_RULES_REVISION=pending-d4-v1' "unapproved shared file entered sheet"
  assert_not_contains "$out" SYNTHETIC_PRIVATE "private legacy memory leaked into prompt"
  assert_not_contains "$out" SYNTHETIC_LEGACY_SHARED "legacy shared file inferred to be approved"
  outside="$TMP_ROOT/accounting-outside"
  printf 'outside\n' > "$outside"
  rm "$home/data/captain-shared.md"
  ln -s "$outside" "$home/data/captain-shared.md"
  rc=0
  out=$(FM_HOME="$home" "$BUDGET" report 2>&1) || rc=$?
  expect_code 2 "$rc" "unsafe injected memory must fail accounting"
  assert_contains "$out" 'unsafe startup memory input' "unsafe input not identified"
  [ "$(cat "$outside")" = outside ] || fail "symlink target changed"
  pass "inventory counts exactly the loaded bytes, preserves legacy memory, and rejects unsafe inputs"
}

test_t64_budget_and_migration_coverage_reject_known_bad() {
  local home out rc
  home="$TMP_ROOT/t64"
  mkdir -p "$home/config" "$home/data"
  printf '7500\n' > "$home/config/startup-memory-budget"
  printf '%s\n' '<!-- fm-working-rules revision=synthetic-v1 approved=2026-01-01 -->' \
    '## Owner instruction: synthetic-sheet' \
    'Original words (2026-01-01; transcript synthetic:1): "Keep the synthetic rule."' \
    'Session interpretation: This applies to this synthetic case.' \
    'Application: Keep the synthetic rule.' > "$home/data/captain-shared.md"
  FM_HOME="$home" "$BUDGET" check >/dev/null || fail "small approved sheet rejected"
  printf '1\n' > "$home/config/startup-memory-budget"
  rc=0
  out=$(FM_HOME="$home" "$BUDGET" check) || rc=$?
  expect_code 1 "$rc" "T6.4 over-budget known-bad accepted"
  assert_contains "$out" budget_status=over-budget "missing over-budget verdict"
  printf '%s\n' '{"source_count":2,"entries":[{"id":"synthetic-standing"},{"id":"synthetic-exception"}]}' > "$home/source.json"
  printf '%s\n' '[{"source_id":"synthetic-standing","destination":"rules/standing.md"},{"source_id":"synthetic-exception","retired_because":"synthetic exception ended"}]' > "$home/map.json"
  out=$("$ROOT/bin/fm-memory-migration-check.py" "$home/source.json" "$home/map.json") || fail "complete synthetic coverage rejected"
  assert_contains "$out" 'source_count=2 observed_source_entries=2 observed_mapped_entries=2' "missing source/observed counts"
  printf '%s\n' '[{"source_id":"synthetic-standing","destination":"rules/standing.md"}]' > "$home/map.json"
  rc=0
  out=$("$ROOT/bin/fm-memory-migration-check.py" "$home/source.json" "$home/map.json" 2>&1) || rc=$?
  expect_code 1 "$rc" "T6.4 source without destination accepted"
  assert_contains "$out" 'source entry without destination' "missing coverage failure"
  pass "T6.4 rejects over-budget sheets and unmapped synthetic sources with observed counts"
}

new_propagation_world() {
  local world=$1 root="$1/root" home="$1/home" sm="$1/sm" head
  mkdir -p "$home/config" "$home/data" "$home/state" "$root/bin"
  touch "$home/state/.last-watcher-beat"
  git init -q -b main "$root"
  printf '%s\n' 'config/' > "$root/.gitignore"
  printf '%s\n' '# Firstmate test root' > "$root/AGENTS.md"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$root/bin/placeholder.sh"
  chmod +x "$root/bin/placeholder.sh"
  git -C "$root" add -A
  git -C "$root" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm initial
  head=$(git -C "$root" rev-parse HEAD)
  git -C "$root" worktree add -q --detach "$sm" "$head"
  printf '%s\n' sm > "$sm/.fm-secondmate-home"
  mkdir -p "$sm/config" "$sm/data" "$sm/state" "$sm/projects"
  {
    printf 'window=firstmate:fm-sm\n'
    printf 'kind=secondmate\n'
    printf 'harness=codex\n'
    printf 'home=%s\n' "$sm"
  } > "$home/state/sm.meta"
  printf '%s|%s|%s\n' "$root" "$home" "$sm"
}

latest_reread_instruction() {
  local home=$1 state path latest=
  state=$(cd "$home/state" && pwd -P) || return 1
  for path in "$state"/.fm-inherited-config-reread.*; do
    case "$path" in *.pending) continue ;; esac
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    latest=$path
  done
  [ -n "$latest" ] || return 1
  printf '%s\n' "$latest"
}

inbox_record_body() {  # <record>
  bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$1"
}

run_config_push() {
  local root=$1 home=$2 fakebin=$3 log=$4
  PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_SEND_SETTLE=0 \
    FM_FAKE_TMUX_LOG="$log" "$CONFIG_PUSH"
}

test_primary_budget_converges_with_exact_reread_and_safe_failures() {
  local world="$TMP_ROOT/propagation" rec root home sm fakebin log out rc instruction expected outside
  mkdir -p "$world"
  rec=$(new_propagation_world "$world")
  root=${rec%%|*}
  rec=${rec#*|}
  home=${rec%%|*}
  sm=${rec#*|}
  fakebin=$(make_fake_toolchain "$world")
  log="$world/tmux.log"

  printf '321\n' > "$home/config/startup-memory-budget"
  out=$(run_config_push "$root" "$home" "$fakebin" "$log")
  assert_contains "$out" 'startup-memory-budget: pushed' \
    "config push did not report the new budget as inherited"
  [ "$(<"$sm/config/startup-memory-budget")" = 321 ] \
    || fail "secondmate did not receive the primary budget bytes"
  instruction=$(latest_reread_instruction "$sm") || fail "budget propagation did not publish a reread instruction"
  expected=$(printf '%s\n\n%s\n%s\n321\n%s' \
    'These inherited config files changed. Re-read and apply their exact contents at every future intake. They are defaults/rules and do not remove your judgment to choose differently when warranted.' \
    'config/startup-memory-budget' \
    '-----BEGIN config/startup-memory-budget-----' \
    '-----END config/startup-memory-budget-----')
  [ "$(<"$instruction")" = "$expected" ] \
    || fail "budget reread payload was not the exact destination bytes"
  assert_contains "$(inbox_record_body "$home/state/sm.inbox/001.msg")" "CONFIG_REREAD: $instruction" \
    "budget propagation did not enqueue the pointer to its exact reread generation"
  assert_contains "$(<"$log")" "Firstmate instruction waiting: list " \
    "budget propagation did not ring the durable inbox doorbell"
  assert_contains "$(<"$log")" "/state/sm.inbox'/*.msg" \
    "budget propagation doorbell did not identify the durable inbox"

  outside="$world/unsafe-budget"
  printf '555\n' > "$outside"
  rm -f "$sm/config/startup-memory-budget"
  ln "$outside" "$sm/config/startup-memory-budget"
  set +e
  out=$(run_config_push "$root" "$home" "$fakebin" "$log" 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "unsafe inherited destination should stop propagation"
  assert_contains "$out" 'startup-memory-budget: error - unsafe or invalid destination: file is hardlinked' \
    "unsafe inherited destination did not produce a concrete propagation error"
  [ "$(<"$outside")" = 555 ] || fail "unsafe destination handling changed its hardlinked source"
  rm -f "$sm/config/startup-memory-budget"
  run_config_push "$root" "$home" "$fakebin" "$log" >/dev/null
  [ "$(<"$sm/config/startup-memory-budget")" = 321 ] \
    || fail "safe retry did not restore the converged primary budget"

  rm -f "$home/config/startup-memory-budget"
  out=$(run_config_push "$root" "$home" "$fakebin" "$log")
  assert_contains "$out" 'startup-memory-budget: pushed - mirrored primary absence' \
    "primary absence was not reported as a converging removal"
  [ ! -e "$sm/config/startup-memory-budget" ] \
    || fail "primary absence did not remove the inherited budget"
  instruction=$(latest_reread_instruction "$sm") || fail "budget absence did not publish a reread instruction"
  assert_contains "$(<"$instruction")" $'-----BEGIN config/startup-memory-budget-----\nABSENT\n-----END config/startup-memory-budget-----' \
    "budget absence reread did not use the explicit ABSENT payload"

  rm -f "$sm/config/startup-memory-budget"
  printf '555\n' > "$outside"
  ln -s "$outside" "$home/config/startup-memory-budget"
  set +e
  out=$(run_config_push "$root" "$home" "$fakebin" "$log" 2>&1)
  rc=$?
  set -e
  expect_code 1 "$rc" "unsafe primary budget should stop propagation"
  assert_contains "$out" 'startup-memory-budget: error - unsafe or invalid primary source: file is symlinked' \
    "unsafe primary budget did not produce a concrete propagation error"
  [ ! -e "$sm/config/startup-memory-budget" ] \
    || fail "unsafe primary budget changed the converged secondmate copy"
  [ "$(<"$outside")" = 555 ] || fail "unsafe primary budget handling changed its symlink target"
  pass "budget propagation converges through config push with exact rereads, absence, and safe rejection"
}

test_t66_shared_sheet_revision_reaches_secondmate() {
  local world="$TMP_ROOT/sheet-propagation" rec root home sm fakebin out before
  mkdir -p "$world"
  rec=$(new_propagation_world "$world")
  root=${rec%%|*}; rec=${rec#*|}; home=${rec%%|*}; sm=${rec#*|}
  fakebin=$(make_fake_toolchain "$world")
  printf '7500\n' > "$home/config/startup-memory-budget"
  before=$(FM_HOME="$sm" "$ROOT/bin/fm-startup-memory.sh" emit)
  assert_contains "$before" 'WORKING_RULES_REVISION=pending-d4-v1' "unsynced control already has revision"
  printf '%s\n' '# Shared working rules - main-authoritative; read-only in secondmate homes; must not be edited there.' \
    'Changes go to main firstmate via marked status and document pointer.' \
    '<!-- fm-working-rules revision=synthetic-sync-v2 approved=2026-01-01 -->' \
    '## Owner instruction: synthetic-sync' \
    'Original words (2026-01-01; transcript synthetic:2): "Keep the shared rule."' \
    'Session interpretation: This applies to the shared synthetic case.' \
    'Application: Keep the shared rule.' > "$home/data/captain-shared.md"
  run_config_push "$root" "$home" "$fakebin" "$world/tmux.log" >/dev/null || fail "shared-preference sync failed"
  cmp "$home/data/captain-shared.md" "$sm/data/captain-shared.md" || fail "shared sheet bytes differ"
  out=$(FM_HOME="$sm" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    "$ROOT/bin/fm-session-start.sh" --reemit --source compact)
  assert_contains "$out" 'WORKING_RULES_REVISION=synthetic-sync-v2' "secondmate replay has stale sheet revision"
  [ "$(printf '%s\n' "$out" | grep -c '^WORKING_RULES_REVISION=')" -eq 1 ] || fail "sheet repeated during secondmate replay"
  [ ! -w "$sm/data/captain-shared.md" ] || fail "synced sheet is writable"
  pass "T6.6 shared-preference sync changes unsynced control into same-revision secondmate replay"
}

if [ "${FM_STARTUP_MEMORY_TEST_ONLY:-}" = delivery ]; then
  test_budget_accounting_reports_injected_payload_and_safe_failure
  test_t64_budget_and_migration_coverage_reject_known_bad
  test_t66_shared_sheet_revision_reaches_secondmate
  exit 0
fi

test_primary_bootstrap_materializes_visible_default
test_safe_parser_rejects_ambiguous_and_unsafe_values
test_budget_accounting_reports_injected_payload_and_safe_failure
test_t64_budget_and_migration_coverage_reject_known_bad
test_t66_shared_sheet_revision_reaches_secondmate
test_primary_budget_converges_with_exact_reread_and_safe_failures

echo '# all fm-startup-memory-budget tests passed'
