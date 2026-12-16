#!/usr/bin/env bash
# Behavior tests for primary-authoritative shared captain-preference inheritance.
#
# The narrow shared surface is exactly data/captain-shared.md.
# data/captain.md and data/learnings.md remain domain-local in every home.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-config-inherit-lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-shared-captain)

fm_git_identity fmtest fmtest@example.invalid

file_mode() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %Lp "$1" 2>/dev/null
  else
    stat -c %a "$1" 2>/dev/null
  fi
}

shared_header() {
  cat <<'EOF'
# Shared captain preferences

This file is main-authoritative in the main firstmate home.
In secondmate homes it is read-only in secondmate homes and must not be edited there.
Route new captain-preference discoveries to the main firstmate through marked status or a document pointer.
EOF
}

write_shared() {
  local path=$1 body=$2
  shared_header > "$path"
  printf '%s\n' "$body" >> "$path"
}

write_approved_shared() {
  local path=$1 revision=$2
  shared_header > "$path"
  printf '%s\n' \
    "<!-- fm-working-rules revision=$revision approved=2026-12-15 -->" \
    '## Owner instruction: shared-rule' \
    'Original words (2026-12-15; transcript fixture:1): "Keep this rule."' \
    'Session interpretation: Apply the shared rule.' \
    'Application: Keep this rule in the inherited sheet.' >> "$path"
}

test_bad_rule_keeps_last_valid_local_copy() {
  local rec primary second report err rc
  rec=$(new_home_pair invalid-rule)
  primary=${rec%%|*}
  second=${rec#*|}
  report="$TMP_ROOT/invalid-rule.report"
  err="$TMP_ROOT/invalid-rule.err"
  write_approved_shared "$primary/data/captain-shared.md" valid-v1
  propagate_secondmate_inheritance "$primary" "$second" >/dev/null 2>"$err" \
    || fail 'valid first rule propagation failed'
  cp "$second/data/captain-shared.md" "$TMP_ROOT/last-valid.md"
  write_approved_shared "$primary/data/captain-shared.md" invalid-v2
  printf '%s\n' 'This unquoted rule line must be rejected.' >> "$primary/data/captain-shared.md"

  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$second" \
    >/dev/null 2>"$err"; rc=$?
  [ "$rc" -eq 0 ] || fail 'one malformed inherited rule must not block the whole propagation'
  cmp -s "$TMP_ROOT/last-valid.md" "$second/data/captain-shared.md" \
    || fail 'malformed inherited rule replaced the last valid copy'
  assert_grep 'captain-shared.md:11:' "$err" 'malformed rule diagnostic must name the source line'
  assert_grep $'data/captain-shared.md\tskipped\t' "$report" 'malformed rule must be reported as skipped'
  assert_shared_readonly "$second/data/captain-shared.md"

  printf '%s\n' 'Malformed shared header' > "$primary/data/captain-shared.md"
  : > "$report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$second" \
    >/dev/null 2>"$err"; rc=$?
  [ "$rc" -eq 0 ] || fail 'malformed shared header blocked unrelated inheritance'
  cmp -s "$TMP_ROOT/last-valid.md" "$second/data/captain-shared.md" \
    || fail 'malformed shared header replaced the last valid copy'
  assert_grep 'primary source header missing required main-authoritative warning' "$err" \
    'malformed header skip needs an explicit warning'

  write_approved_shared "$primary/data/captain-shared.md" valid-v3
  : > "$report"
  FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$second" \
    >/dev/null 2>"$err" || fail 'corrected inherited rule did not propagate'
  cmp -s "$primary/data/captain-shared.md" "$second/data/captain-shared.md" \
    || fail 'corrected inherited rule did not replace the old copy'
  assert_grep $'data/captain-shared.md\tpushed\t' "$report" 'corrected rule must report pushed'
  pass 'malformed source keeps the last valid local rule and corrected source propagates'
}

test_remote_receiver_rejects_bad_rule_before_generation() {
  local rec primary second source dest bytes hash err generation rc
  rec=$(new_home_pair invalid-remote-rule)
  primary=${rec%%|*}
  second=${rec#*|}
  source="$primary/data/captain-shared.md"
  dest="$second/data/captain-shared.md"
  err="$TMP_ROOT/invalid-remote-rule.err"
  generation="$second/data/.fm-inherit-captain-shared.md.generation"
  write_approved_shared "$source" remote-v1
  bytes=$(LC_ALL=C wc -c < "$source" | tr -d ' ')
  hash=$(fm_inherit_sha256 "$source")
  FM_HOME="$second" "$ROOT/bin/fm-remote-inherit.sh" put data/captain-shared.md \
    "$bytes" "$hash" 1 < "$source" >/dev/null 2>"$err" \
    || fail 'valid remote rule propagation failed'
  cp "$dest" "$TMP_ROOT/last-valid-remote.md"
  cp "$generation" "$TMP_ROOT/last-valid-generation"

  write_approved_shared "$source" remote-invalid-v2
  printf '%s\n' 'This unquoted rule line must be rejected.' >> "$source"
  bytes=$(LC_ALL=C wc -c < "$source" | tr -d ' ')
  hash=$(fm_inherit_sha256 "$source")
  FM_HOME="$second" "$ROOT/bin/fm-remote-inherit.sh" put data/captain-shared.md \
    "$bytes" "$hash" 2 < "$source" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail 'remote receiver accepted a malformed inherited rule'
  cmp -s "$TMP_ROOT/last-valid-remote.md" "$dest" \
    || fail 'remote receiver replaced the last valid rule with malformed bytes'
  cmp -s "$TMP_ROOT/last-valid-generation" "$generation" \
    || fail 'remote receiver committed generation for malformed rules'
  assert_grep ':11:' "$err" 'remote validation must report the failing line'

  write_approved_shared "$source" remote-v3
  bytes=$(LC_ALL=C wc -c < "$source" | tr -d ' ')
  hash=$(fm_inherit_sha256 "$source")
  FM_HOME="$second" "$ROOT/bin/fm-remote-inherit.sh" put data/captain-shared.md \
    "$bytes" "$hash" 3 < "$source" >/dev/null 2>"$err" \
    || fail 'corrected remote rule propagation failed'
  cmp -s "$source" "$dest" || fail 'corrected remote rule did not reach the destination'
  assert_shared_readonly "$dest"
  pass 'remote receiver preserves valid bytes and generation on malformed rules'
}

test_remote_sender_skips_bad_rule_and_continues() {
  local rec primary second source fakebin log out before after err
  rec=$(new_home_pair invalid-remote-source)
  primary=${rec%%|*}
  second=${rec#*|}
  source="$primary/data/captain-shared.md"
  printf -- '- fixture - remote fixture (host: fixture-host; root: %s; home: %s; scope: fixture; projects: example; added 2026-12-15)\n' \
    "$ROOT" "$second" > "$primary/data/secondmates.md"
  fakebin="$TMP_ROOT/invalid-remote-source/ssh"
  mkdir -p "${fakebin%/*}"
  cat > "$fakebin" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_SSH_LOG"
cat >/dev/null
SH
  chmod +x "$fakebin"
  log="$TMP_ROOT/invalid-remote-source/ssh.log"
  err="$TMP_ROOT/invalid-remote-source/sender.err"
  write_approved_shared "$source" remote-sender-v1
  FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SSH_LOG="$log" FM_SSH_BIN="$fakebin" \
    "$ROOT/bin/fm-remote-inherit-push.sh" fixture 1 > "$err" 2>&1 \
    || fail 'valid remote sender rule push failed'
  before=$(wc -l < "$log")

  write_approved_shared "$source" remote-sender-invalid-v2
  printf '%s\n' 'This unquoted rule line must be rejected.' >> "$source"
  out=$(FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SSH_LOG="$log" FM_SSH_BIN="$fakebin" \
    "$ROOT/bin/fm-remote-inherit-push.sh" fixture 2 2>"$err") \
    || fail 'malformed remote source blocked unrelated inheritance'
  after=$(wc -l < "$log")
  [ "$((after - before))" -eq "$((before - 1))" ] \
    || fail 'remote sender attempted to transmit malformed shared rules'
  assert_contains "$out" 'skipped: data/captain-shared.md - invalid primary rules:' \
    'remote sender did not explain its skipped rule'
  assert_contains "$out" 'captain-shared.md:11:' 'remote sender did not report the failing source line'

  write_approved_shared "$source" remote-sender-v3
  FM_HOME="$primary" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SSH_LOG="$log" FM_SSH_BIN="$fakebin" \
    "$ROOT/bin/fm-remote-inherit-push.sh" fixture 3 > "$err" 2>&1 \
    || fail 'corrected remote sender push failed'
  [ "$(wc -l < "$log")" -eq "$((after + before))" ] \
    || fail 'remote sender did not transmit corrected shared rules'
  pass 'remote sender skips malformed rules while continuing other inherited items'
}

new_home_pair() {
  local name=$1 base primary second
  base="$TMP_ROOT/$name"
  primary="$base/primary"
  second="$base/second"
  mkdir -p "$primary/data" "$primary/config" "$second/data" "$second/config"
  printf '%s\n' "primary local captain" > "$primary/data/captain.md"
  printf '%s\n' "second local captain" > "$second/data/captain.md"
  printf '%s\n' "primary local learning" > "$primary/data/learnings.md"
  printf '%s\n' "second local learning" > "$second/data/learnings.md"
  printf '%s\n' "$primary|$second"
}

assert_shared_readonly() {
  local path=$1
  [ "$(file_mode "$path")" = "$FM_SHARED_CAPTAIN_MODE" ] \
    || fail "$path mode should be $FM_SHARED_CAPTAIN_MODE, got $(file_mode "$path")"
}

assert_secondmate_write_fails() {
  local path=$1
  if ( printf '%s\n' "secondmate edit" >> "$path" ) 2>/dev/null; then
    fail "ordinary write unexpectedly succeeded for read-only shared captain file"
  fi
}

test_first_copy_readonly_and_local_files_preserved() {
  local rec primary second report out
  rec=$(new_home_pair first-copy)
  primary=${rec%%|*}
  second=${rec#*|}
  write_shared "$primary/data/captain-shared.md" "shared v1"
  report="$TMP_ROOT/first-copy.report"

  out=$(FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$second")

  [ -z "$out" ] || fail "first copy should not emit a quarantine diagnostic: $out"
  cmp -s "$primary/data/captain-shared.md" "$second/data/captain-shared.md" \
    || fail "first copy did not converge secondmate shared preferences"
  assert_shared_readonly "$second/data/captain-shared.md"
  assert_secondmate_write_fails "$second/data/captain-shared.md"
  assert_grep $'data/captain-shared.md\tpushed\t' "$report" "first copy should report pushed"
  assert_grep "second local captain" "$second/data/captain.md" "domain-local captain.md was changed"
  assert_grep "second local learning" "$second/data/learnings.md" "domain-local learnings.md was changed"

  : > "$report"
  out=$(FM_CONFIG_INHERIT_REPORT="$report" propagate_secondmate_inheritance "$primary" "$second")
  [ -z "$out" ] || fail "unchanged convergence should stay quiet: $out"
  assert_grep $'data/captain-shared.md\tunchanged\t' "$report" "unchanged bytes should report unchanged"
  assert_shared_readonly "$second/data/captain-shared.md"
  pass "shared captain first copy converges, is read-only, and preserves local captain/learnings files"
}

test_drift_quarantine_collision_and_repeated_convergence() {
  local rec primary second fakebin hash collision report out diag qpath qcount
  rec=$(new_home_pair drift)
  primary=${rec%%|*}
  second=${rec#*|}
  write_shared "$primary/data/captain-shared.md" "shared v2"
  write_shared "$second/data/captain-shared.md" "local drift"
  chmod "$FM_SHARED_CAPTAIN_MODE" "$second/data/captain-shared.md"
  hash=$(fm_inherit_sha256 "$second/data/captain-shared.md")
  collision="$second/data/.captain-shared.md.quarantine.20260102T030405Z.$hash"
  printf '%s\n' "preexisting different artifact" > "$collision"
  chmod 0600 "$collision"

  fakebin="$TMP_ROOT/fake-date"
  mkdir -p "$fakebin"
  cat > "$fakebin/date" <<'SH'
#!/usr/bin/env bash
printf '%s\n' 20260102T030405Z
SH
  chmod +x "$fakebin/date"
  report="$TMP_ROOT/drift.report"

  out=$(PATH="$fakebin:$BASE_PATH" FM_CONFIG_INHERIT_REPORT="$report" \
    propagate_secondmate_inheritance "$primary" "$second")

  diag=$(printf '%s\n' "$out" | grep '^SECONDMATE_SYNC: secondmate home ' || true)
  [ -n "$diag" ] || fail "drift quarantine should emit a SECONDMATE_SYNC diagnostic"
  qpath=${diag##* at }
  [ "$qpath" = "$collision.1" ] || fail "collision-safe quarantine name should use .1, got $qpath"
  assert_grep "local drift" "$qpath" "quarantine artifact lost the secondmate-local bytes"
  assert_grep $'data/captain-shared.md\tpushed\tquarantined local drift at '"$qpath" "$report" \
    "drift push should name the quarantine artifact in the report"
  cmp -s "$primary/data/captain-shared.md" "$second/data/captain-shared.md" \
    || fail "drift convergence did not install primary bytes"
  assert_shared_readonly "$second/data/captain-shared.md"

  : > "$report"
  out=$(PATH="$fakebin:$BASE_PATH" FM_CONFIG_INHERIT_REPORT="$report" \
    propagate_secondmate_inheritance "$primary" "$second")
  [ -z "$out" ] || fail "repeated convergence should not quarantine again: $out"
  qcount=$(find "$second/data" -name '.captain-shared.md.quarantine.*' | wc -l | tr -d ' ')
  [ "$qcount" -eq 2 ] || fail "repeated convergence created extra quarantine artifacts"
  assert_grep $'data/captain-shared.md\tunchanged\t' "$report" "repeated convergence should report unchanged"
  pass "shared captain drift is quarantined collision-safely and repeated convergence is idempotent"
}

test_missing_source_mirrors_absence_without_losing_local_bytes() {
  local rec primary second out diag qpath
  rec=$(new_home_pair missing-source)
  primary=${rec%%|*}
  second=${rec#*|}
  write_shared "$second/data/captain-shared.md" "orphaned local shared file"
  chmod "$FM_SHARED_CAPTAIN_MODE" "$second/data/captain-shared.md"

  out=$(propagate_secondmate_inheritance "$primary" "$second")

  diag=$(printf '%s\n' "$out" | grep '^SECONDMATE_SYNC: secondmate home ' || true)
  [ -n "$diag" ] || fail "primary absence with a local copy should quarantine before removal"
  qpath=${diag##* at }
  assert_absent "$second/data/captain-shared.md" "primary absence should converge destination to absence"
  assert_grep "orphaned local shared file" "$qpath" "missing-source quarantine lost local bytes"
  assert_grep "second local captain" "$second/data/captain.md" "missing-source changed local captain.md"
  assert_grep "second local learning" "$second/data/learnings.md" "missing-source changed local learnings.md"
  pass "missing primary shared file mirrors absence only after quarantining a local copy"
}

test_unsafe_artifacts_and_failure_restore_readonly_mode() {
  local rec primary second other err before_mode rc
  rec=$(new_home_pair unsafe)
  primary=${rec%%|*}
  second=${rec#*|}

  ln -s "$primary/data/captain.md" "$primary/data/captain-shared.md"
  err="$TMP_ROOT/unsafe-source.err"
  propagate_secondmate_inheritance "$primary" "$second" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked primary source should be rejected"
  assert_grep "unsafe primary source" "$err" "unsafe source error should be explicit"
  rm -f "$primary/data/captain-shared.md"
  write_shared "$primary/data/captain-shared.md" "safe source"

  ln -s "$second/data/captain.md" "$second/data/captain-shared.md"
  err="$TMP_ROOT/unsafe-dest-symlink.err"
  propagate_secondmate_inheritance "$primary" "$second" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "symlinked destination should be rejected"
  assert_grep "unsafe destination" "$err" "unsafe destination symlink error should be explicit"
  rm -f "$second/data/captain-shared.md"

  write_shared "$second/data/captain-shared.md" "hardlinked local drift"
  other="$second/data/hardlink-copy"
  ln "$second/data/captain-shared.md" "$other"
  err="$TMP_ROOT/unsafe-dest-hardlink.err"
  propagate_secondmate_inheritance "$primary" "$second" >/dev/null 2>"$err"; rc=$?
  [ "$rc" -ne 0 ] || fail "hardlinked destination should be rejected"
  assert_grep "unsafe destination" "$err" "unsafe destination hardlink error should be explicit"
  rm -f "$second/data/captain-shared.md" "$other"

  write_shared "$second/data/captain-shared.md" "permission drift"
  chmod "$FM_SHARED_CAPTAIN_MODE" "$second/data/captain-shared.md"
  before_mode=$(file_mode "$second/data/captain-shared.md")
  chmod 500 "$second/data"
  err="$TMP_ROOT/restore-readonly.err"
  propagate_secondmate_inheritance "$primary" "$second" >/dev/null 2>"$err"; rc=$?
  chmod 700 "$second/data"
  [ "$rc" -ne 0 ] || fail "unwritable destination directory should make quarantine fail"
  [ "$(file_mode "$second/data/captain-shared.md")" = "$before_mode" ] \
    || fail "failed quarantine did not restore read-only mode"
  assert_grep "failed to quarantine divergent destination" "$err" \
    "recoverable failure should explain quarantine failure"
  pass "unsafe shared captain artifacts are rejected and failure restores read-only mode"
}

make_fake_spawn_toolchain() {
  local dir=$1 fakebin
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s\n' "$fakebin"
}

# Version-aware stubs so bootstrap's tool floors stay quiet in fixture PATH.
add_bootstrap_compatible_tools() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" node chrome-devtools-axi gh treehouse
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake)'
  exit 0
fi
exit 0
SH
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "--version ") printf '%s\n' '0.2.4' ;;
  "update --help") printf '%s\n' 'usage: tasks-axi update <id> [flags]' '  --archive-body' ;;
  "mv --help") printf '%s\n' 'usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>' ;;
esac
exit 0
SH
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi" "$fakebin/no-mistakes" "$fakebin/tasks-axi" "$fakebin/quota-axi"
}

new_git_world() {
  local name=$1 w root home c1
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  touch "$home/state/.last-watcher-beat"
  git init -q -b main "$root"
  {
    printf '%s\n' '.fm-secondmate-home'
    printf '%s\n' 'data/'
    printf '%s\n' 'state/'
    printf '%s\n' 'config/'
    printf '%s\n' 'projects/'
  } > "$root/.gitignore"
  printf '%s\n' "instructions" > "$root/AGENTS.md"
  mkdir -p "$root/bin" "$root/.agents/skills"
  printf '%s\n' "echo spawn" > "$root/bin/fm-spawn.sh"
  printf '%s\n' "skill" > "$root/.agents/skills/example.md"
  git -C "$root" add -A
  git -C "$root" commit -qm initial
  c1=$(git -C "$root" rev-parse HEAD)
  git -C "$root" worktree add -q --detach "$w/sm" "$c1"
  printf '%s\n' sm > "$w/sm/.fm-secondmate-home"
  mkdir -p "$w/sm/data" "$w/sm/state" "$w/sm/config" "$w/sm/projects"
  printf '%s\n' "charter" > "$w/sm/data/charter.md"
  write_shared "$home/data/captain-shared.md" "shared from primary"
  printf '%s|%s|%s|%s\n' "$w" "$root" "$home" "$w/sm"
}

test_spawn_convergence_point_copies_shared_file() {
  local rec w root home sm fakebin data_override
  rec=$(new_git_world spawn-point)
  IFS='|' read -r w root home sm <<EOF
$rec
EOF
  data_override="$w/primary-data-override"
  mkdir -p "$data_override"
  write_shared "$data_override/captain-shared.md" "shared from override"
  fakebin=$(make_fake_spawn_toolchain "$w")

  PATH="$fakebin:$BASE_PATH" TMUX='' \
    FM_ROOT_OVERRIDE="$root" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$data_override" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 \
    "$ROOT/bin/fm-spawn.sh" sm "$sm" codex --secondmate >/dev/null 2>&1 || true

  cmp -s "$data_override/captain-shared.md" "$sm/data/captain-shared.md" \
    || fail "spawn convergence point did not copy shared captain preferences from FM_DATA_OVERRIDE"
  assert_shared_readonly "$sm/data/captain-shared.md"
  pass "spawn convergence point propagates data/captain-shared.md from FM_DATA_OVERRIDE"
}

test_bootstrap_convergence_point_copies_shared_file() {
  local rec w root home sm fakebin data_override out
  rec=$(new_git_world bootstrap-point)
  IFS='|' read -r w root home sm <<EOF
$rec
EOF
  data_override="$w/primary-data-override"
  mkdir -p "$data_override"
  write_shared "$data_override/captain-shared.md" "shared from bootstrap override"
  {
    printf 'window=firstmate:fm-sm\n'
    printf 'kind=secondmate\n'
  } > "$home/state/sm.meta"
  printf -- '- sm - fixture secondmate (home: %s; scope: fixture; projects: sample; added 2026-07-16)\n' "$sm" \
    > "$data_override/secondmates.md"
  fakebin=$(make_fake_spawn_toolchain "$w")
  add_bootstrap_compatible_tools "$fakebin"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    FM_DATA_OVERRIDE="$data_override" \
    "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null)

  assert_not_contains "$out" "SECONDMATE_SYNC: secondmate sm: skipped: inheritance failed" \
    "bootstrap inheritance should succeed"
  cmp -s "$data_override/captain-shared.md" "$sm/data/captain-shared.md" \
    || fail "bootstrap convergence point did not copy shared captain preferences from FM_DATA_OVERRIDE"
  assert_shared_readonly "$sm/data/captain-shared.md"
  pass "bootstrap convergence point propagates data/captain-shared.md from FM_DATA_OVERRIDE"
}

test_config_push_convergence_point_updates_changed_source() {
  local rec w root home sm data_override out err rc
  rec=$(new_git_world config-push-point)
  IFS='|' read -r w root home sm <<EOF
$rec
EOF
  data_override="$w/primary-data-override"
  mkdir -p "$data_override"
  {
    printf 'window=firstmate:fm-sm\n'
    printf 'kind=secondmate\n'
    printf 'home=%s\n' "$sm"
  } > "$home/state/sm.meta"
  write_shared "$sm/data/captain-shared.md" "old shared bytes"
  chmod "$FM_SHARED_CAPTAIN_MODE" "$sm/data/captain-shared.md"
  write_shared "$data_override/captain-shared.md" "changed override shared bytes"

  out=$(PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    FM_DATA_OVERRIDE="$data_override" \
    "$ROOT/bin/fm-config-push.sh" 2>/dev/null)

  assert_contains "$out" "data/captain-shared.md: pushed - quarantined local drift at" \
    "config-push should report the shared file update and quarantine"
  cmp -s "$data_override/captain-shared.md" "$sm/data/captain-shared.md" \
    || fail "config-push convergence point did not update shared captain preferences from FM_DATA_OVERRIDE"
  assert_shared_readonly "$sm/data/captain-shared.md"
  cp "$sm/data/captain-shared.md" "$w/last-valid-config-push.md"
  write_approved_shared "$data_override/captain-shared.md" invalid-config-push
  printf '%s\n' 'This unquoted rule line must be rejected.' >> "$data_override/captain-shared.md"
  err="$w/invalid-config-push.err"
  out=$(PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    FM_DATA_OVERRIDE="$data_override" \
    "$ROOT/bin/fm-config-push.sh" 2>"$err"); rc=$?
  [ "$rc" -eq 0 ] || fail 'malformed rule blocked the config-push entry point'
  assert_contains "$out" 'data/captain-shared.md: skipped - invalid primary rules:' \
    'config-push entry point did not report the skipped rule'
  assert_grep 'captain-shared.md:11:' "$err" 'config-push did not report the failing line'
  cmp -s "$w/last-valid-config-push.md" "$sm/data/captain-shared.md" \
    || fail 'config-push replaced the last valid shared rule'
  write_approved_shared "$data_override/captain-shared.md" corrected-config-push
  out=$(PATH="$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    FM_DATA_OVERRIDE="$data_override" \
    "$ROOT/bin/fm-config-push.sh" 2>"$err") \
    || fail 'corrected config-push failed'
  assert_contains "$out" 'data/captain-shared.md: pushed' 'corrected rule was not pushed'
  cmp -s "$data_override/captain-shared.md" "$sm/data/captain-shared.md" \
    || fail 'corrected rule did not reach the config-push destination'
  pass "fm-config-push convergence point updates changed shared captain source bytes from FM_DATA_OVERRIDE"
}

test_session_start_digest_labels_shared_file_and_read_once_rule() {
  local rec w root home _sm fakebin out contract before
  rec=$(new_git_world session-start-label)
  IFS='|' read -r w root home _sm <<EOF
$rec
EOF
  fakebin=$(make_fake_spawn_toolchain "$w")
  add_bootstrap_compatible_tools "$fakebin"
  fm_fake_exit0 "$fakebin" pgrep

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    "$ROOT/bin/fm-session-start.sh")

  assert_not_contains "$out" "shared from primary" "unapproved shared source entered the sheet"
  assert_contains "$out" 'WORKING_RULES_REVISION=pending-d4-v1' "unapproved source lost the placeholder"
  shared_header > "$home/data/captain-shared.md"
  printf '%s\n' '<!-- fm-working-rules revision=synthetic-shared-v1 approved=2026-01-01 -->' \
    '## Owner instruction: synthetic-shared' \
    'Original words (2026-01-01; transcript synthetic:3): "Keep shared from primary."' \
    'Session interpretation: This applies to the synthetic shared source.' \
    'Application: Keep the shared source.' >> "$home/data/captain-shared.md"
  before=$(cksum "$home/data/captain-shared.md")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    "$ROOT/bin/fm-session-start.sh")
  [ "$(cksum "$home/data/captain-shared.md")" = "$before" ] || fail "startup rewrote the approved sheet"
  assert_contains "$out" 'WORKING_RULES_REVISION=synthetic-shared-v1' "approved sheet revision omitted"
  assert_contains "$out" "data/captain-shared.md: primary-owned shared preferences; read-only in secondmate homes." \
    "session-start digest should label the shared captain file unmistakably"
  assert_contains "$out" "shared from primary" "session-start digest should render the approved sheet"
  contract=$(printf '%s\n' "$out" | awk '/^READ-ONCE CONTRACT$/ { f = 1 } /^FLEET STATE$/ { f = 0 } f')
  assert_contains "$contract" "injected sheet/index" \
    "read-once contract should name the rendered injection inventory"
  pass "session-start digest labels the read-only approved sheet and preserves unapproved sources on demand"
}

test_first_copy_readonly_and_local_files_preserved
test_bad_rule_keeps_last_valid_local_copy
test_remote_receiver_rejects_bad_rule_before_generation
test_remote_sender_skips_bad_rule_and_continues
test_drift_quarantine_collision_and_repeated_convergence
test_missing_source_mirrors_absence_without_losing_local_bytes
test_unsafe_artifacts_and_failure_restore_readonly_mode
test_spawn_convergence_point_copies_shared_file
test_bootstrap_convergence_point_copies_shared_file
test_config_push_convergence_point_updates_changed_source
test_session_start_digest_labels_shared_file_and_read_once_rule

echo "# all fm-shared-captain-inheritance tests passed"
