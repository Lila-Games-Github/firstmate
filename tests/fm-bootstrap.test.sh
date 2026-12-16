#!/usr/bin/env bash
# Behavior tests for fm-bootstrap.sh reporting and session-start clone refresh bounds.
#
# Bootstrap prints one block or line per actionable problem, optional verbose
# BOOTSTRAP_INFO fact, or completed bootstrap no-action fact and is silent when
# all is well. firstmate consumes the exact 'MISSING: treehouse (install: ...)',
# 'MISSING: tasks-axi (install: ...)', 'MISSING: quota-axi (install: ...)',
# 'MISSING: gh-axi (install: ...)', 'PRESENTATION_UNAVAILABLE: lavish-axi ...', and
# 'BOOTSTRAP_INFO: ...' lines, so those contracts are pinned verbatim. The cases
# are table-driven over the inputs that vary: whether `treehouse get --help`
# advertises --lease, which (if any) tasks-axi version is on PATH, whether
# tasks-axi update advertises --archive-body, whether its mv help advertises
# multi-ID moves, whether quota-axi is on PATH,
# whether the local backend config opts out of tasks-axi backlog mutations,
# which no-mistakes version is on PATH, which gh-axi version is on PATH, and
# which lavish-axi version is on PATH.
# Dedicated fleet-sync cases pin the computed bootstrap timeout, explicit
# override, blank-env defaulting, partial-output relay, and pre-launch timeout
# scan.
# Dedicated network-phase cases pin FM_BOOTSTRAP_NETWORK as a true partition of
# one run into its local and network halves, and the one-hop tasks-axi
# compatibility handoff that keeps a session start from paying for that verdict
# twice.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-bootstrap-tests)
export FM_BACKEND_CMUX_BUNDLE_BIN="$TMP_ROOT/no-bundled-cmux"

# Hermetic runtime-backend detection. These cases pin the backend per-home via
# config/backend; the dev shell's ambient runtime markers ($TMUX inside tmux,
# HERDR_ENV inside herdr, CMUX_* inside a cmux terminal) must not leak into
# fm_backend_name and flip a default-backend case onto a non-tmux backend. Unset
# them once so the suite resolves the tmux reference backend unless a case says
# otherwise - the same hermeticity discipline as pinning PATH via BASE_PATH.
unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SESSION HERDR_SOCKET_PATH \
  CMUX_WORKSPACE_ID CMUX_SURFACE_ID CMUX_SOCKET_PATH CMUX_TAB_ID CMUX_PANEL_ID 2>/dev/null || true

# A fake toolchain where every required tool is present and gh is authenticated.
# treehouse's `get --help` advertises --lease only when FM_FAKE_TREEHOUSE_LEASE_HELP=1.
make_fake_toolchain() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  fm_fake_exit0 "$fakebin" tmux node python3 chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.46
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_GH_AXI_VERSION:-0.1.29}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = auth ] && [ "${2:-}" = status ]; then
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  if [ "${FM_FAKE_TREEHOUSE_LEASE_HELP:-}" = 1 ]; then
    printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>]'
  else
    printf '%s\n' 'Usage: treehouse get'
  fi
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_NO_MISTAKES_VERSION:-no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z}"
  exit 0
fi
if [ "${1:-}" = axi ] && [ "${2:-}" = run ] && [ "${3:-}" = --help ]; then
  [ "${NO_MISTAKES_NO_UPDATE_CHECK:-}" = 1 ] || exit 1
  [ "${FM_FAKE_NM_TARGET_SUPPORT:-1}" != 0 ] || exit 0
  printf '%s\n' 'Usage: no-mistakes axi run --target-branch <branch>'
  exit "${FM_FAKE_NM_HELP_STATUS:-0}"
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  add_tasks_axi "$fakebin" "0.2.4"
  add_quota_axi "$fakebin"
  printf '%s\n' "$fakebin"
}

add_quota_axi() {
  local fakebin=$1
  cat > "$fakebin/quota-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' "${FM_FAKE_QUOTA_AXI_VERSION:-0.1.29}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/quota-axi"
}

add_tasks_axi() {
  local fakebin=$1 version=$2 archive_body=${3:-yes} multi_id=${4:-yes} archive_line mv_usage
  archive_line=""
  [ "$archive_body" = yes ] && archive_line='  --archive-body'
  mv_usage='usage: tasks-axi mv <id> [<id>...] --to <path-or-dir>'
  [ "$multi_id" = yes ] || mv_usage='usage: tasks-axi mv <id> --to <path-or-dir>'
  cat > "$fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\n' '$version'
  exit 0
fi
if [ "\${1:-}" = update ] && [ "\${2:-}" = --help ]; then
  printf '%s\n' 'usage: tasks-axi update <id> [flags]'
  printf '%s\n' '  --body-file <path>'
  [ -z '$archive_line' ] || printf '%s\n' '$archive_line'
  exit 0
fi
if [ "\${1:-}" = mv ] && [ "\${2:-}" = --help ]; then
  printf '%s\n' '$mv_usage'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/tasks-axi"
}

add_real_jq() {
  local fakebin=$1 real_jq
  real_jq=$(command -v jq 2>/dev/null) || fail "jq is required for dispatch profile validation tests"
  cat > "$fakebin/jq" <<SH
#!/usr/bin/env bash
if [ -n "\${FM_TEST_CHILD_ENV_LOG:-}" ]; then
  if [ -n "\${TYPESAFE_API_KEY+x}" ] || [ -n "\${TYPESAFE_API_KEY_PRIVATE+x}" ]; then
    printf 'secret-present\n' >> "\$FM_TEST_CHILD_ENV_LOG"
  else
    printf 'clean\n' >> "\$FM_TEST_CHILD_ENV_LOG"
  fi
fi
exec '$real_jq' "\$@"
SH
  chmod +x "$fakebin/jq"
}

make_fake_fleet_sync_root() {
  local dir=$1 fake_root
  fake_root="$dir/fake-root"
  mkdir -p "$fake_root/bin"
  cat > "$fake_root/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:-}" ] || : > "$FM_FAKE_FLEET_SYNC_STARTED_MARKER"
printf '%s\n' 'alpha: synced'
printf '%s\n' 'beta: skipped: no origin remote'
exec perl -e 'sleep 300'
SH
  chmod +x "$fake_root/bin/fm-fleet-sync.sh"
  printf '%s\n' "$fake_root"
}

add_origin_backed_projects() {
  local home=$1 count=$2 i repo
  mkdir -p "$home/projects"
  i=1
  while [ "$i" -le "$count" ]; do
    repo=$(printf '%s/projects/repo-%02d' "$home" "$i")
    git init -q "$repo"
    git -C "$repo" remote add origin "file://$home/remotes/repo-$i.git"
    i=$((i + 1))
  done
}

add_no_origin_projects() {
  local home=$1 count=$2 i repo
  mkdir -p "$home/projects"
  i=1
  while [ "$i" -le "$count" ]; do
    repo=$(printf '%s/projects/local-%02d' "$home" "$i")
    git init -q "$repo"
    i=$((i + 1))
  done
}

run_bootstrap_timeout_case() {
  local home=$1 fake_root=$2 fakebin=$3 override started_marker git_record wait_for_marker
  override=__unset__
  started_marker=${5:-}
  git_record=${6:-}
  wait_for_marker=${7:-0}
  [ "$#" -lt 4 ] || override=$4
  (
    # shellcheck disable=SC2317,SC2329 # Exported and invoked by the bootstrap subprocess.
    sleep() {
      local inc=${1:-1}
      SECONDS=$((SECONDS + inc))
      # Advance fake time quickly, but yield on every tick so the background
      # fleet-sync process can deterministically write its partial output before
      # the simulated timeout kills it, even on a busy full-suite runner.
      command sleep 0.01
    }
    # shellcheck disable=SC2317,SC2329 # Exported and invoked by the bootstrap subprocess.
    git() {
      local tries
      if [ "${FM_FAKE_GIT_WAIT_FOR_FLEET_START:-}" = 1 ] && [ -n "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:-}" ]; then
        tries=0
        while [ "$tries" -lt 5 ] && [ ! -e "$FM_FAKE_FLEET_SYNC_STARTED_MARKER" ]; do
          command sleep 0.01
          tries=$((tries + 1))
        done
      fi
      if [ -n "${FM_FAKE_GIT_SYNC_STARTED_RECORD:-}" ] && [ -n "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:-}" ] && [ -e "$FM_FAKE_FLEET_SYNC_STARTED_MARKER" ]; then
        printf '%s\n' "$*" >> "$FM_FAKE_GIT_SYNC_STARTED_RECORD"
      fi
      command git "$@"
    }
    export -f sleep
    export -f git
    if [ "$override" = __unset__ ]; then
      PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$fake_root" \
        FM_FAKE_FLEET_SYNC_STARTED_MARKER="$started_marker" \
        FM_FAKE_GIT_SYNC_STARTED_RECORD="$git_record" \
        FM_FAKE_GIT_WAIT_FOR_FLEET_START="$wait_for_marker" \
        FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null
    else
      PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$fake_root" \
        FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT="$override" \
        FM_FAKE_FLEET_SYNC_STARTED_MARKER="$started_marker" \
        FM_FAKE_GIT_SYNC_STARTED_RECORD="$git_record" \
        FM_FAKE_GIT_WAIT_FOR_FLEET_START="$wait_for_marker" \
        FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null
    fi
  )
}

assert_timeout_report() {
  local out=$1 expected_timeout=$2 timing timeout elapsed
  timing=$(printf '%s\n' "$out" | sed -n 's/^FLEET_SYNC: fleet: skipped: bootstrap refresh timed out (timeout=\([0-9][0-9]*\)s elapsed=\([0-9][0-9]*\)s)$/\1 \2/p')
  [ -n "$timing" ] || fail "missing fleet-sync timeout report"
  timeout=${timing%% *}
  elapsed=${timing#* }
  [ "$timeout" -eq "$expected_timeout" ] || fail "expected timeout=${expected_timeout}s, got timeout=${timeout}s"
  [ "$elapsed" -ge "$timeout" ] || fail "expected elapsed >= timeout, got elapsed=${elapsed}s timeout=${timeout}s"
}

# Each row (fields are '^'-separated; the install URL contains a literal '|'):
#   <label>^<lease 1/0>^<tasks-axi version or ->^<quota 1/0>^<backend or ->^<mode>^<expect>^<notcontains>
#   mode=empty -> output must be empty (expect/notcontains ignored)
#   mode=exact -> output must equal <expect>
#   mode=grep  -> output must contain <expect> (fixed string); <notcontains> must not appear
# --- freed-slot detection ---------------------------------------------------
#
# A crewmate's Treehouse slot is held by a live process lease, so a host restart
# releases every slot while the task records naming them survive. Treehouse then
# reports the slot available and the next spawn can be handed a live task's copy
# (observed 2026-09-21). Bootstrap reports that drift, and only when Treehouse
# gives a definite answer: "cannot tell" is not evidence a record has drifted.

# make_slot_case <name> <slot-status>: a home with one task record naming a real
# Treehouse pool slot, and a treehouse whose `status --json` reports that slot
# with <slot-status>, in the record shape real treehouse prints (recorded in
# docs/verification/runtime-backends.md). The reported status and the reported
# path spelling are overridable per run via FM_FAKE_TREEHOUSE_SLOT_STATUS and
# FM_FAKE_TREEHOUSE_SLOT_PATH, because real treehouse records the spelling it
# was launched through rather than the one the meta holds, and the durable lease
# holder via FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER, which is empty for every slot
# no one has leased.
# Echoes "<case-dir>|<home>|<project>|<worktree>|<fakebin>".
make_slot_case() {
  local name=$1 status=$2 case_dir home proj pool wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  pool="$case_dir/pool"
  wt="$pool/1/repo"
  mkdir -p "$home/state" "$home/data" "$home/config" "$pool/1"
  fakebin=$(make_fake_toolchain "$case_dir")
  git init -q "$proj"
  git -C "$proj" -c user.name=test -c user.email=test@example.invalid \
    commit --allow-empty -qm slot-fixture
  git -C "$proj" worktree add -q --detach "$wt"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$wt" > "$pool/treehouse-state.json"
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = get ] && [ "\${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>]'
  exit 0
fi
if [ "\${1:-}" = status ] && [ "\${2:-}" = --json ]; then
  [ "\${FM_FAKE_TREEHOUSE_STATUS_FAILS:-0}" != 1 ] || exit 1
  printf '[{"name":"1","path":"%s","status":"%s","lease_id":"","lease_holder":"%s","leased_at":null,"processes":[{"pid":1,"name":"sh"}]}]\n' \
    "\${FM_FAKE_TREEHOUSE_SLOT_PATH:-$wt}" "\${FM_FAKE_TREEHOUSE_SLOT_STATUS:-$status}" \
    "\${FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER:-}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

run_slot_bootstrap() {  # <home> <fakebin> [VAR=value ...]
  local home=$1 fakebin=$2
  shift 2
  env "$@" PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh"
}

test_recorded_slot_that_reads_free_is_reported() {
  local rec case_dir home proj wt fakebin out id=slot-drift-task

  rec=$(make_slot_case slot-free available)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$wt" "project=$proj" "kind=ship"

  out=$(run_slot_bootstrap "$home" "$fakebin")
  printf '%s\n' "$out" | grep -F "SLOT_RECONCILE: task $id's local copy $wt" >/dev/null \
    || fail "bootstrap did not report a recorded slot Treehouse reports free (got: $out)"
  assert_contains "$out" "bin/fm-crew-state.sh $id" \
    "the diagnostic did not say how to confirm the task"

  # A slot Treehouse still holds is the healthy case and stays silent.
  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_STATUS=in-use)
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported a slot Treehouse still reports in use"

  # A status read that failed proves nothing either way, so it says nothing.
  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_STATUS_FAILS=1)
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported drift from a Treehouse status read that failed"

  # A record whose worktree is an ordinary directory is not a pool slot at all.
  rec=$(make_slot_case slot-not-pooled available)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  mkdir -p "$case_dir/plain-worktree"
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$case_dir/plain-worktree" "project=$proj" "kind=ship"
  out=$(run_slot_bootstrap "$home" "$fakebin")
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported drift for a worktree that is not a Treehouse pool slot"

  pass "bootstrap reports a recorded pool slot Treehouse reports free, and only on a definite answer"
}

# Treehouse records the path spelling it was launched through, which on an
# ostree host is the /home alias of the /var/home path the meta records
# (docs/verification/runtime-backends.md). Both spellings name one slot, so the
# drift report must still recognise it - while a record that names a DIFFERENT
# slot of the pool stays as silent as it would with no record at all.
test_recorded_slot_is_identified_through_a_path_alias() {
  local rec case_dir home proj wt fakebin out id=slot-alias-task alias_wt gone

  rec=$(make_slot_case slot-alias available)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$wt" "project=$proj" "kind=ship"

  # The meta records the physical slot; treehouse reports it through a symlinked
  # prefix that resolves to that same directory.
  ln -s "$case_dir/pool" "$case_dir/pool-alias"
  alias_wt="$case_dir/pool-alias/1/repo"
  [ "$alias_wt" != "$wt" ] || fail "the alias spelling must differ from the recorded worktree"
  out=$(run_slot_bootstrap "$home" "$fakebin" "FM_FAKE_TREEHOUSE_SLOT_PATH=$alias_wt")
  printf '%s\n' "$out" | grep -F "SLOT_RECONCILE: task $id's local copy $wt" >/dev/null \
    || fail "bootstrap did not recognise its own slot through a path alias (got: $out)"

  # A recorded spelling whose prefix resolves nowhere on this host is still that
  # pool slot...
  gone="$case_dir/vanished-alias/pool/1/repo"
  [ ! -e "$gone" ] || fail "the vanished-alias fixture path must not exist"
  out=$(run_slot_bootstrap "$home" "$fakebin" "FM_FAKE_TREEHOUSE_SLOT_PATH=$gone")
  printf '%s\n' "$out" | grep -F "SLOT_RECONCILE: task $id's local copy $wt" >/dev/null \
    || fail "bootstrap did not identify an unresolvable spelling by its pool slot (got: $out)"

  # ...but slot 2 of that pool is a different slot, and reports nothing.
  out=$(run_slot_bootstrap "$home" "$fakebin" \
    "FM_FAKE_TREEHOUSE_SLOT_PATH=$case_dir/vanished-alias/pool/2/repo")
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported drift from a Treehouse record for a different slot"

  pass "bootstrap identifies a recorded slot through a path alias, and only that slot"
}

# The other direction of the same drift: a copy a task record names that carries
# a DURABLE lease for someone else. A crewmate never takes one, so the holder is
# the lease a refused secondmate seed keeps rather than returning it - returning
# cleans and resets the copy the refusal protected - and nothing releases it on
# its own, so session start has to keep saying so.
test_recorded_slot_with_foreign_lease_is_reported() {
  local rec case_dir home proj wt fakebin out id=slot-lease-task

  rec=$(make_slot_case slot-lease leased)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$wt" "project=$proj" "kind=ship"

  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER=seeded-mate)
  printf '%s\n' "$out" \
    | grep -F "SLOT_RECONCILE: task $id's local copy $wt carries a Treehouse lease held for 'seeded-mate'" >/dev/null \
    || fail "bootstrap did not report a durable lease held on a recorded copy (got: $out)"
  assert_contains "$out" "treehouse return --if-lease-holder seeded-mate $wt" \
    "the diagnostic did not print the command that releases the stranded lease"

  # A copy Treehouse holds no durable lease on is the healthy live case.
  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_STATUS=in-use)
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported drift for a copy carrying no durable lease"

  # A lease under the recording task's own id is not another allocation's hold.
  out=$(run_slot_bootstrap "$home" "$fakebin" "FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER=$id")
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported a durable lease the recording task holds itself"

  # `treehouse return` matches its path argument against its own records as a
  # string, so a remedy built from the meta's spelling is refused wherever the
  # two differ. The command has to carry the spelling treehouse recorded.
  ln -s "$case_dir/pool" "$case_dir/pool-alias"
  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER=seeded-mate \
    "FM_FAKE_TREEHOUSE_SLOT_PATH=$case_dir/pool-alias/1/repo")
  assert_contains "$out" "treehouse return --if-lease-holder seeded-mate $case_dir/pool-alias/1/repo" \
    "the remedy did not print the spelling treehouse records for the copy"
  assert_not_contains "$out" "--if-lease-holder seeded-mate $wt" \
    "the remedy printed the meta's spelling, which treehouse's string match refuses"

  pass "bootstrap reports a durable lease stranded on a recorded copy, and only another holder's"
}

# Stock macOS ships a BSD grep, whose basic regular expressions have no
# alternation: the GNU-only `\|` is an escaped ordinary character there. An
# extraction that relies on it yields no tokens at all, and BOTH SLOT_RECONCILE
# directions then go silent with no error anywhere - which is how this defect
# survived two rounds unnoticed on a GNU host. These cases drive a real bootstrap
# through a grep that reproduces exactly that one difference.
install_bsd_grep_shim() {  # <fakebin> <real-grep>
  local fakebin=$1 real=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'REAL_GREP=%s\n' "$real"
    cat <<'SH'
extended=0
for a in "$@"; do
  case "$a" in
    --extended-regexp|--perl-regexp) extended=1 ;;
    --*) ;;
    -*) case "$a" in *E*|*P*) extended=1 ;; esac ;;
  esac
done
args=()
for a in "$@"; do
  [ "$extended" = 1 ] || a=${a//\\|/[|]}
  args+=("$a")
done
exec "$REAL_GREP" "${args[@]}"
SH
  } > "$fakebin/grep"
  chmod +x "$fakebin/grep"
}

test_slot_drift_survives_a_grep_without_bre_alternation() {
  local rec case_dir home proj wt fakebin out real_grep id=slot-posix-grep-task

  rec=$(make_slot_case slot-posix-grep available)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "endpoint_task_id=$id" \
    "worktree=$wt" "project=$proj" "kind=ship"
  real_grep=$(PATH="$BASE_PATH" command -v grep) || fail "no grep on the hermetic PATH"
  install_bsd_grep_shim "$fakebin" "$real_grep"

  out=$(run_slot_bootstrap "$home" "$fakebin")
  printf '%s\n' "$out" | grep -F "SLOT_RECONCILE: task $id's local copy $wt reads free" >/dev/null \
    || fail "the freed-slot report went silent on a grep without BRE alternation (got: $out)"

  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_STATUS=leased \
    FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER=refused-seed)
  printf '%s\n' "$out" | grep -F "carries a Treehouse lease held for 'refused-seed'" >/dev/null \
    || fail "the stranded-lease report went silent on a grep without BRE alternation (got: $out)"

  pass "bootstrap reports both slot-drift directions on a grep with no BRE alternation"
}

# A secondmate seeded onto an explicit path that is itself a pool slot leaves
# that slot unleased, so a later seed can be handed it and refused - and the
# refused seed keeps its lease on purpose. The only record naming that copy is
# then a kind=secondmate one, so the stranded lease is reported from it or it is
# never reported at all.
test_secondmate_home_with_foreign_lease_is_reported() {
  local rec case_dir home proj wt fakebin out id=mate-on-a-slot

  rec=$(make_slot_case slot-secondmate-lease leased)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  fm_write_meta "$home/state/$id.meta" \
    "window=firstmate:fm-$id" "kind=secondmate" "harness=claude" \
    "home=$wt" "worktree=$wt"

  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER=refused-seed)
  [ "$(printf '%s\n' "$out" | grep -c SLOT_RECONCILE)" = 1 ] \
    || fail "a stranded lease on a secondmate home must report exactly one line (got: $out)"
  printf '%s\n' "$out" \
    | grep -F "task $id's local copy $wt carries a Treehouse lease held for 'refused-seed'" >/dev/null \
    || fail "the line did not name both the secondmate record and the lease holder (got: $out)"
  assert_contains "$out" "treehouse return --if-lease-holder refused-seed $wt" \
    "the diagnostic did not print the command that releases the stranded lease"

  # The lease a secondmate home is held by is its own, and says nothing.
  out=$(run_slot_bootstrap "$home" "$fakebin" "FM_FAKE_TREEHOUSE_SLOT_LEASE_HOLDER=$id")
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported the durable lease that holds a secondmate home for itself"

  # The freed-slot half stays crewmate-only: a dispatch re-prepares a crewmate
  # copy, and nothing re-prepares a secondmate home.
  out=$(run_slot_bootstrap "$home" "$fakebin" FM_FAKE_TREEHOUSE_SLOT_STATUS=available)
  assert_not_contains "$out" SLOT_RECONCILE \
    "bootstrap reported a secondmate home as a freed dispatch slot"

  pass "bootstrap reports a lease stranded on a secondmate home record, and only another holder's"
}

test_bootstrap_reporting() {
  local label lease tasks quota backend mode expect notcontains case_dir fakebin out n archive_body multi_id
  n=0
  while IFS='^' read -r label lease tasks quota backend mode expect notcontains; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/case-$n"
    mkdir -p "$case_dir/home"
    if [ "$backend" != "-" ]; then
      mkdir -p "$case_dir/home/config"
      printf '%s\n' "$backend" > "$case_dir/home/config/backlog-backend"
    fi
    fakebin=$(make_fake_toolchain "$case_dir")
    if [ "$tasks" = "-" ]; then
      rm -f "$fakebin/tasks-axi"
    else
      archive_body=yes
      multi_id=yes
      case "$tasks" in
        *:noarchive)
          archive_body=no
          tasks=${tasks%:noarchive}
          ;;
      esac
      case "$tasks" in
        *:nomulti)
          multi_id=no
          tasks=${tasks%:nomulti}
          ;;
      esac
      add_tasks_axi "$fakebin" "$tasks" "$archive_body" "$multi_id"
    fi
    if [ "$quota" = "0" ]; then
      rm -f "$fakebin/quota-axi"
    fi
    # FM_ROOT_OVERRIDE points the worktree-tangle check at the non-git home dir so
    # it stays inert: this suite pins tool detection, not the tangle guard, and the
    # ambient checkout (CI runs on a feature branch) must not leak a TANGLE line in.
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP="$lease" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      exact)
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
      grep)
        printf '%s\n' "$out" | grep -Fx "$expect" >/dev/null || fail "$label: missing '$expect' (got: $out)"
        if [ -n "$notcontains" ]; then
          printf '%s\n' "$out" | grep -F "$notcontains" >/dev/null && fail "$label: unexpected '$notcontains' in: $out"
        fi
        ;;
    esac
  done <<'ROWS'
treehouse --lease support is accepted silently^1^0.2.4^1^manual^empty^^
treehouse without --lease reports an upgrade, gh auth is fine^0^0.2.4^1^-^grep^MISSING: treehouse (install: curl -fsSL https://kunchenguid.github.io/treehouse/install.sh | sh)^NEEDS_GH_AUTH
compatible tasks-axi is silent by default^1^0.2.4^1^-^empty^^
missing tasks-axi is required by default^1^-^1^-^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
incompatible tasks-axi is required by default^1^0.1.0^1^-^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
tasks-axi without archive-body is required by default^1^0.2.4:noarchive^1^-^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
tasks-axi without multi-id mv is required by default^1^0.2.4:nomulti^1^-^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
missing quota-axi is required by default^1^0.2.4^0^manual^exact^MISSING: quota-axi (install: npm install -g quota-axi)^
manual backlog backend still requires missing tasks-axi^1^-^1^manual^exact^MISSING: tasks-axi (install: npm install -g tasks-axi)^
manual backlog backend suppresses tasks-axi availability^1^0.2.4^1^manual^empty^^
ROWS
  pass "bootstrap reports treehouse lease + tasks-axi/quota-axi bootstrap contracts"
}

test_no_mistakes_min_version() {
  local label version mode case_dir fakebin out missing n
  missing='MISSING_MANUAL: no-mistakes (instructions: https://github.com/Lila-Games-Github/no-mistakes)'
  n=0
  while IFS='^' read -r label version mode; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/no-mistakes-$n"
    mkdir -p "$case_dir/home"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_NO_MISTAKES_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
    esac
  done <<'ROWS'
minimum no-mistakes version is accepted^no-mistakes version v1.46.0 (fake)^empty
newer no-mistakes minor is accepted^no-mistakes version v1.47.0 (fake)^empty
newer no-mistakes major is accepted^no-mistakes version v2.0.0 (fake)^empty
older no-mistakes patch reports an upgrade^no-mistakes version v1.45.4 (fake)^missing
unparseable no-mistakes version reports an upgrade^no-mistakes development build^missing
ROWS
  pass "bootstrap enforces no-mistakes minimum version"
}

test_gh_axi_min_version() {
  local label version mode case_dir fakebin out missing n
  missing='MISSING: gh-axi (install: npm install -g gh-axi && gh-axi setup hooks)'
  n=0
  while IFS='^' read -r label version mode; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/gh-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_GH_AXI_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
    esac
  done <<'ROWS'
minimum gh-axi version is accepted^0.1.29^empty
newer gh-axi patch is accepted^0.1.30^empty
newer gh-axi minor is accepted^0.2.0^empty
newer gh-axi major is accepted^1.0.0^empty
older gh-axi patch reports an upgrade^0.1.19^missing
much older gh-axi minor reports an upgrade^0.0.9^missing
unparseable gh-axi version reports an upgrade^gh-axi development build^missing
ROWS
  pass "bootstrap enforces gh-axi minimum version"
}

test_lavish_axi_min_version() {
  local label version mode case_dir fakebin out unavailable n
  unavailable='PRESENTATION_UNAVAILABLE: lavish-axi (requires >=0.1.46; install: npm install -g lavish-axi && lavish-axi setup hooks) - nonvisual work may proceed with plain-text decisions and reports; install or upgrade before using Lavish'
  n=0
  while IFS='^' read -r label version mode; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/lavish-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    [ "$version" != absent ] || rm -f "$fakebin/lavish-axi"
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_LAVISH_AXI_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh") \
      || fail "$label: optional presentation must not fail bootstrap"
    assert_not_contains "$out" 'MISSING:' "$label: optional presentation must not block nonvisual dispatch"
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      unavailable)
        [ "$out" = "$unavailable" ] || fail "$label: expected '$unavailable', got: $out" ;;
    esac
  done <<'ROWS'
absent lavish-axi permits text fallback^absent^unavailable
minimum lavish-axi version is accepted^0.1.46^empty
newer lavish-axi patch is accepted^0.1.47^empty
newer lavish-axi minor is accepted^0.2.0^empty
newer lavish-axi major is accepted^1.0.0^empty
the patch just below the floor permits text fallback^0.1.45^unavailable
much older lavish-axi minor permits text fallback^0.0.9^unavailable
unparseable lavish-axi version permits text fallback^lavish-axi development build^unavailable
ROWS
  pass "bootstrap permits nonvisual work without compatible lavish-axi and retains its presentation floor"
}

test_tasks_axi_min_version() {
  local label version mode case_dir fakebin out missing n archive_body multi_id
  missing='MISSING: tasks-axi (install: npm install -g tasks-axi)'
  n=0
  while IFS='^' read -r label version mode; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/tasks-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    archive_body=yes
    multi_id=yes
    case "$version" in
      *:noarchive)
        archive_body=no
        version=${version%:noarchive}
        ;;
    esac
    case "$version" in
      *:nomulti)
        multi_id=no
        version=${version%:nomulti}
        ;;
    esac
    add_tasks_axi "$fakebin" "$version" "$archive_body" "$multi_id"
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
    esac
  done <<'ROWS'
minimum tasks-axi version is accepted^0.2.4^empty
newer tasks-axi patch is accepted^0.2.5^empty
newer tasks-axi minor is accepted^0.3.0^empty
newer tasks-axi major is accepted^1.0.0^empty
older tasks-axi with features reports an upgrade^0.1.1^missing
the patch just below the floor reports an upgrade^0.2.3^missing
unparseable tasks-axi version reports an upgrade^tasks-axi development build^missing
tasks-axi at floor without archive-body reports an upgrade^0.2.4:noarchive^missing
tasks-axi at floor without multi-id reports an upgrade^0.2.4:nomulti^missing
ROWS
  pass "bootstrap enforces tasks-axi minimum version"
}

# These rows exercise the real bootstrap check with a fake quota-axi answering
# --version: below the floor produces MISSING, while at or above is silent.
test_quota_axi_min_version() {
  local label version mode case_dir fakebin out missing n
  missing='MISSING: quota-axi (install: npm install -g quota-axi)'
  n=0
  while IFS='^' read -r label version mode; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/quota-axi-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    fakebin=$(make_fake_toolchain "$case_dir")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_FAKE_QUOTA_AXI_VERSION="$version" "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      missing)
        [ "$out" = "$missing" ] || fail "$label: expected '$missing', got: $out" ;;
    esac
  done <<'ROWS'
minimum quota-axi version is accepted^0.1.29^empty
newer quota-axi patch is accepted^0.1.30^empty
newer quota-axi minor is accepted^0.2.0^empty
newer quota-axi major is accepted^1.0.0^empty
the patch just below the floor reports an upgrade^0.1.28^missing
much older quota-axi minor reports an upgrade^0.0.9^missing
unparseable quota-axi version reports an upgrade^quota-axi development build^missing
ROWS
  pass "bootstrap enforces quota-axi minimum version"
}

test_git_is_required_with_supported_install_instruction() {
  local case_dir fakebin bash_env out expected
  case_dir="$TMP_ROOT/git-required"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  bash_env="$case_dir/no-git.bash"
  cat > "$bash_env" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = git ]; then
    return 1
  fi
  builtin command "$@"
}
git() {
  return 127
}
SH

  out=$(PATH="$fakebin:$BASE_PATH" BASH_ENV="$bash_env" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  expected="MISSING: git (install: brew install git  # or the platform's package manager)"
  [ "$out" = "$expected" ] || fail "missing git should report the supported install instruction, got: $out"
  pass "bootstrap requires git with an install instruction"
}

test_python3_is_required_for_routing_ledger() {
  local case_dir fakebin bash_env out expected
  case_dir="$TMP_ROOT/python3-required"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  bash_env="$case_dir/no-python3.bash"
  cat > "$bash_env" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = python3 ]; then return 1; fi
  builtin command "$@"
}
SH
  out=$(PATH="$fakebin:$BASE_PATH" BASH_ENV="$bash_env" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  expected="MISSING: python3 (install: brew install python  # or the platform's package manager)"
  [ "$out" = "$expected" ] || fail "missing Python 3 should report its install instruction, got: $out"
  pass "bootstrap requires Python 3 for routing ledger cleanup"
}

test_orca_backend_gates_orca_tool_only_when_selected() {
  local case_dir fakebin out missing_orca hostbin missing_path
  missing_orca="MISSING: orca (install: brew install orca  # or the platform's package manager)"

  case_dir="$TMP_ROOT/orca-backend-selected"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' orca > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  # Model a host with Orca installed even when the real host has no Orca binary.
  # The missing-tool fixture must hide that executable without hiding other tools.
  hostbin=$(fm_fakebin "$case_dir/host")
  fm_fake_exit0 "$hostbin" orca
  PATH="$hostbin:$BASE_PATH" command -v orca >/dev/null \
    || fail "the host-tool fixture did not expose Orca"
  missing_path=$(fm_test_base_path_sans "$hostbin:$BASE_PATH" orca)
  if PATH="$fakebin:$missing_path" command -v orca >/dev/null; then
    fail "the missing-tool fixture still exposes host Orca"
  fi
  out=$(PATH="$fakebin:$missing_path" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = "$missing_orca" ] || fail "backend=orca should require only the Orca-specific missing tool, got: $out"

  out=$(PATH="$fakebin:$hostbin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "backend=orca with its CLI present should be silent, got: $out"

  case_dir="$TMP_ROOT/orca-backend-not-selected"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" "MISSING: orca" "bootstrap should not require orca unless backend=orca is selected"
  pass "bootstrap: backend=orca gates the Orca CLI without requiring it on the default backend"
}

# Build a fake toolchain with tmux REMOVED and the named backend session CLI(s)
# plus jq added, so a backend that must NOT require tmux can be proven silent
# with tmux absent. Echoes the fakebin dir. The removed tmux is what makes these
# cases catch the old "everything but orca demands tmux" bug: with the buggy
# TOOLS list a herdr/zellij/cmux home would report MISSING: tmux here.
make_fake_toolchain_no_tmux() {  # <case-dir> <extra-cli...>
  local dir=$1 fakebin
  shift
  fakebin=$(make_fake_toolchain "$dir")
  rm -f "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" jq "$@"
  printf '%s\n' "$fakebin"
}

test_session_provider_backends_do_not_require_tmux() {
  local backend cli case_dir fakebin out
  # herdr/zellij/cmux are session providers only: they require their own CLI, jq,
  # and treehouse, never tmux. With all genuine deps present and tmux absent,
  # bootstrap must be silent.
  while IFS='^' read -r backend cli; do
    [ -n "$backend" ] || continue
    case_dir="$TMP_ROOT/$backend-no-tmux"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$backend" > "$case_dir/home/config/backend"
    fakebin=$(make_fake_toolchain_no_tmux "$case_dir" "$cli")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    [ -z "$out" ] || fail "backend=$backend with tmux absent but its own deps present should be silent, got: $out"
  done <<'ROWS'
herdr^herdr
zellij^zellij
cmux^cmux
ROWS
  pass "bootstrap: session-provider backends require their own CLI + jq + treehouse, never tmux"
}

test_session_provider_backends_gate_own_cli_not_tmux() {
  local backend cli case_dir fakebin out missing
  # With the backend's OWN session CLI absent (and tmux also absent), bootstrap
  # must fail closed on the genuine dep and never substitute a false tmux demand.
  while IFS='^' read -r backend cli; do
    [ -n "$backend" ] || continue
    case_dir="$TMP_ROOT/$backend-missing-cli"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$backend" > "$case_dir/home/config/backend"
    # Toolchain has jq + treehouse but NOT the session CLI and NOT tmux.
    fakebin=$(make_fake_toolchain_no_tmux "$case_dir")
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    if [ "$backend" = herdr ]; then
      missing="MISSING_MANUAL: herdr (instructions: https://herdr.dev)"
    else
      missing="MISSING: $cli"
    fi
    assert_contains "$out" "$missing" "backend=$backend must fail closed on its own missing session CLI"
    if [ "$backend" = herdr ]; then
      assert_not_contains "$out" "MISSING: herdr (install:" \
        "backend=herdr must not advertise manual guidance as an executable install command"
    fi
    assert_not_contains "$out" "MISSING: tmux" "backend=$backend must not demand tmux when its own CLI is missing"
  done <<'ROWS'
herdr^herdr
zellij^zellij
cmux^cmux
ROWS
  pass "bootstrap: a session-provider backend gates its own CLI, never a false tmux requirement"
}

test_herdr_install_requires_manual_action() {
  local out status
  out=$("$ROOT/bin/fm-bootstrap.sh" install herdr 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "install herdr should fail instead of evaluating its manual-install hint"
  [ "$out" = "error: herdr requires manual installation (instructions: https://herdr.dev)" ] \
    || fail "install herdr should return actionable manual-install guidance, got: $out"
  pass "bootstrap: Herdr manual-install guidance is never executed as a shell command"
}

test_no_mistakes_install_requires_manual_fork_build() {
  local case_dir fakebin out status
  case_dir="$TMP_ROOT/no-mistakes-install"
  fakebin="$case_dir/bin"
  mkdir -p "$fakebin"
  for tool in brew npm curl go; do
    cat > "$fakebin/$tool" <<SH
#!/bin/sh
printf '%s\n' "$tool \$*" >> "$case_dir/calls.log"
exit 0
SH
    chmod +x "$fakebin/$tool"
  done
  : > "$case_dir/calls.log"
  out=$(PATH="$fakebin:$BASE_PATH" "$ROOT/bin/fm-bootstrap.sh" install no-mistakes 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "install no-mistakes should refuse instead of evaluating an install hint"
  [ "$out" = "error: no-mistakes requires manual installation (instructions: https://github.com/Lila-Games-Github/no-mistakes)" ] \
    || fail "install no-mistakes should return fork manual-install guidance, got: $out"
  assert_not_contains "$out" 'command not found' "install no-mistakes must not evaluate prose"
  [ ! -s "$case_dir/calls.log" ] || fail "install no-mistakes ran installers: $(cat "$case_dir/calls.log")"
  pass "bootstrap: no-mistakes install refuses and points at the Lila fork"
}

test_cmux_bundled_cli_satisfies_dependency() {
  local case_dir fakebin bundle out
  case_dir="$TMP_ROOT/cmux-bundled-cli"
  mkdir -p "$case_dir/home/config" "$case_dir/bundle"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' cmux > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain_no_tmux "$case_dir")
  fm_fake_exit0 "$case_dir/bundle" cmux
  bundle="$case_dir/bundle/cmux"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BACKEND_CMUX_BUNDLE_BIN="$bundle" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "a usable bundled cmux CLI should satisfy bootstrap without a PATH shim, got: $out"
  pass "bootstrap: the bundled cmux CLI satisfies the active backend dependency"
}

test_unknown_backend_reports_invalid_configuration() {
  local case_dir fakebin out
  case_dir="$TMP_ROOT/unknown-backend"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' bogus > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "BACKEND_INVALID: bogus (known: tmux herdr zellij orca cmux)" \
    "bootstrap should report an unknown resolved backend"
  assert_not_contains "$out" "MISSING: tmux" "an unknown backend should not silently fall back to tmux dependencies"
  pass "bootstrap: unknown resolved backends fail closed with an actionable diagnostic"
}

test_json_backends_require_jq_not_tmux() {
  local backend case_dir fakebin bash_env out
  # herdr/zellij/cmux parse their backend's JSON output, so jq is a genuine dep.
  # jq lives in a system BASE_PATH dir on many hosts, so force it missing with a
  # command()/jq() override (the same technique the git-required case uses) to keep
  # the assertion host-independent.
  while IFS='^' read -r backend; do
    [ -n "$backend" ] || continue
    case_dir="$TMP_ROOT/$backend-missing-jq"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$backend" > "$case_dir/home/config/backend"
    # Session CLI present, tmux absent, jq deliberately NOT stubbed and masked below.
    fakebin=$(make_fake_toolchain "$case_dir")
    rm -f "$fakebin/tmux"
    fm_fake_exit0 "$fakebin" "$backend"
    bash_env="$case_dir/no-jq.bash"
    cat > "$bash_env" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = jq ]; then
    return 1
  fi
  builtin command "$@"
}
jq() {
  return 127
}
SH
    out=$(PATH="$fakebin:$BASE_PATH" BASH_ENV="$bash_env" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    assert_contains "$out" "MISSING: jq" "backend=$backend must fail closed on missing jq"
    assert_not_contains "$out" "MISSING: tmux" "backend=$backend must not demand tmux when jq is missing"
  done <<'ROWS'
herdr
zellij
cmux
ROWS
  pass "bootstrap: JSON-emitting backends require jq (their genuine dep), never tmux"
}

test_treehouse_lease_check_follows_resolved_backend() {
  local case_dir fakebin out
  # A treehouse that lacks durable --lease support is only a problem for a backend
  # that actually uses treehouse. Orca owns its own worktrees, so an old treehouse
  # must NOT trip MISSING: treehouse under backend=orca...
  case_dir="$TMP_ROOT/orca-old-treehouse"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' orca > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  rm -f "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" orca
  # FM_FAKE_TREEHOUSE_LEASE_HELP unset: the fake treehouse advertises NO --lease.
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "backend=orca must not require treehouse (even lease-less) or tmux, got: $out"

  # ...but the same lease-less treehouse IS a problem for a session-provider
  # backend that relies on treehouse for worktrees.
  case_dir="$TMP_ROOT/herdr-old-treehouse"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' herdr > "$case_dir/home/config/backend"
  fakebin=$(make_fake_toolchain_no_tmux "$case_dir" herdr)
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "MISSING: treehouse" "backend=herdr must still require treehouse with durable lease support"
  assert_not_contains "$out" "MISSING: tmux" "backend=herdr must not demand tmux even when treehouse is too old"
  pass "bootstrap: the treehouse lease check follows the resolved backend's worktree provider"
}

test_fleet_sync_timeout_scales_with_origin_backed_project_count() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-scaled"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 18
  add_no_origin_projects "$home" 3
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin")

  assert_contains "$out" $'FLEET_SYNC: alpha: synced\nFLEET_SYNC: beta: skipped: no origin remote' "bootstrap timeout should relay partial fleet-sync output first"
  assert_timeout_report "$out" 59
  pass "bootstrap computes a fleet-size-aware default timeout and preserves partial fleet-sync output"
}

test_fleet_sync_timeout_floor_preserves_small_fleets() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-small"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 2
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin")

  assert_timeout_report "$out" 20
  pass "bootstrap keeps the quick 20s default for small fleets"
}

test_fleet_sync_timeout_explicit_override_wins() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-override"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 18
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin" 7)

  assert_timeout_report "$out" 7
  assert_not_contains "$out" "timeout=59s" "explicit override should not be replaced by the computed timeout"
  pass "bootstrap preserves FM_FLEET_SYNC_BOOTSTRAP_TIMEOUT as an explicit override"
}

test_fleet_sync_timeout_empty_override_uses_default() {
  local case_dir home fakebin fake_root out
  case_dir="$TMP_ROOT/fleet-timeout-empty-override"
  home="$case_dir/home"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 18
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin" "")

  assert_timeout_report "$out" 59
  assert_not_contains "$out" "timeout=20s" "blank timeout env should not force the legacy floor on a large fleet"
  pass "bootstrap treats a blank timeout override as unset"
}

test_fleet_sync_timeout_is_computed_before_launch() {
  local case_dir home fakebin fake_root out started_marker git_record
  case_dir="$TMP_ROOT/fleet-timeout-launch-order"
  home="$case_dir/home"
  started_marker="$case_dir/fleet-started"
  git_record="$case_dir/git-after-start"
  mkdir -p "$home/config"
  printf '%s\n' manual > "$home/config/backlog-backend"
  add_origin_backed_projects "$home" 3
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root=$(make_fake_fleet_sync_root "$case_dir")

  out=$(run_bootstrap_timeout_case "$home" "$fake_root" "$fakebin" __unset__ "$started_marker" "$git_record" 1)

  [ ! -s "$git_record" ] || fail "fleet sync launched before timeout scan finished: $(tr '\n' ';' < "$git_record")"
  assert_contains "$out" $'FLEET_SYNC: alpha: synced\nFLEET_SYNC: beta: skipped: no origin remote' "launch-order case should relay partial fleet-sync output before reporting its timeout"
  assert_timeout_report "$out" 20
  pass "bootstrap computes the timeout before launching fleet sync"
}

make_routine_bootstrap_fixture() {
  local case_dir=$1 fakebin root home sm c1
  root="$case_dir/root"
  home="$case_dir/home"
  sm="$case_dir/sm"
  fm_git_identity
  mkdir -p "$home/config" "$home/state"
  printf '%s\n' codex > "$home/config/crew-harness"
  printf '%s\n' '{"rules":[{"when":"normal work","use":{"harness":"codex"}}],"default":{"harness":"claude","effort":"low"}}' \
    > "$home/config/crew-dispatch.json"
  git init -q -b main "$root"
  {
    printf '%s\n' '.fm-secondmate-home'
    printf '%s\n' 'config/crew-harness'
    printf '%s\n' 'config/crew-dispatch.json'
    printf '%s\n' 'config/startup-memory-budget'
  } > "$root/.gitignore"
  printf '%s\n' 'instructions' > "$root/AGENTS.md"
  mkdir -p "$root/bin" "$root/.agents/skills"
  printf '%s\n' 'echo ok' > "$root/bin/fm-spawn.sh"
  printf '%s\n' 'skill' > "$root/.agents/skills/example.md"
  git -C "$root" add -A
  git -C "$root" commit -qm initial
  c1=$(git -C "$root" rev-parse HEAD)
  git -C "$root" worktree add -q --detach "$sm" "$c1"
  printf '%s\n' sm > "$sm/.fm-secondmate-home"
  {
    printf 'window=firstmate:fm-sm\n'
    printf 'kind=secondmate\n'
    printf 'harness=codex\n'
    printf 'home=%s\n' "$sm"
  } > "$home/state/sm.meta"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    case "$*" in
      *'#{cursor_y}'*) printf '%s\n' 0 ;;
      *) printf '%s\n' codex ;;
    esac
    ;;
  capture-pane) printf '❯\n' ;;
  list-windows) printf '%s\n' fm-sm ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

run_routine_bootstrap_fixture() {
  local shell=$1 case_dir=$2 fixture root home fakebin
  fixture=$(make_routine_bootstrap_fixture "$case_dir")
  root=${fixture%%|*}
  fixture=${fixture#*|}
  home=${fixture%%|*}
  fakebin=${fixture#*|}
  PATH="$fakebin:$BASE_PATH" FM_BACKEND=tmux FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    "$shell" "$ROOT/bin/fm-bootstrap.sh"
}

test_routine_bootstrap_confirmations_are_silent() {
  local out
  out=$(run_routine_bootstrap_fixture bash "$TMP_ROOT/routine-silent")
  [ -z "$out" ] || fail "routine bootstrap confirmations should be silent, got: $out"
  pass "bootstrap keeps routine tasks-axi, harness, dispatch, and already-live liveness confirmations silent"
}

test_routine_bootstrap_contract_runs_under_system_bash() {
  local out
  [ -x /bin/bash ] || { pass "bootstrap routine contract skipped without /bin/bash"; return; }
  out=$(run_routine_bootstrap_fixture /bin/bash "$TMP_ROOT/routine-bash")
  [ -z "$out" ] || fail "routine bootstrap contract should be silent under /bin/bash, got: $out"
  pass "bootstrap routine contract runs under system /bin/bash"
}

# FM_BOOTSTRAP_NETWORK splits one bootstrap run into its local and network
# halves so a session start can compose its digest from the local half alone and
# run the network half concurrently. The property that has to hold is that the
# split is a PARTITION: `skip` plus `only` together do exactly what `all` does,
# with no step dropped and no step run twice.
test_network_phase_partitions_the_run() {
  local case_dir fakebin all_out skip_out only_out combined
  case_dir="$TMP_ROOT/network-phase"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  # Break the two diagnostics that stand for the two halves: a local tool floor
  # and the network GitHub-auth probe.
  rm -f "$fakebin/node"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/gh"

  all_out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$all_out" "MISSING: node (install:" "the unsplit run lost its local diagnostic"
  assert_contains "$all_out" "NEEDS_GH_AUTH" "the unsplit run lost its network diagnostic"

  skip_out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=skip "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$skip_out" "MISSING: node (install:" "the local half lost its own diagnostic"
  assert_not_contains "$skip_out" "NEEDS_GH_AUTH" "the local half still made a network call"

  only_out=$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$only_out" "NEEDS_GH_AUTH" "the network half lost its own diagnostic"
  assert_not_contains "$only_out" "MISSING: node" "the network half repeated the local half's work"

  combined=$(printf '%s\n%s\n' "$skip_out" "$only_out" | LC_ALL=C sort)
  [ "$combined" = "$(printf '%s\n' "$all_out" | LC_ALL=C sort)" ] \
    || fail "skip + only is not the same set of findings as an unsplit run"$'\n'"all:      $all_out"$'\n'"skip:     $skip_out"$'\n'"only:     $only_out"

  # A typo must never silently drop a safety sweep, so anything unrecognized
  # resolves to the complete run.
  [ "$(PATH="$fakebin:$(fm_test_base_path_sans "$BASE_PATH" node)" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=sikp "$ROOT/bin/fm-bootstrap.sh")" = "$all_out" ] \
    || fail "an unrecognized FM_BOOTSTRAP_NETWORK value did not fall back to the complete run"
  pass "bootstrap: FM_BOOTSTRAP_NETWORK partitions one run into local and network halves"
}

test_network_sweeps_recheck_lock_ownership() {
  local case_dir fakebin fake_root marker out
  case_dir="$TMP_ROOT/network-lock-handoff"
  mkdir -p "$case_dir/home/config" "$case_dir/home/projects" "$case_dir/home/state"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '222222\n' > "$case_dir/home/state/.lock"
  fakebin=$(make_fake_toolchain "$case_dir")
  fake_root="$case_dir/root"
  marker="$case_dir/fleet-sync.started"
  mkdir -p "$fake_root/bin"
  cat > "$fake_root/bin/fm-fleet-sync.sh" <<'SH'
#!/usr/bin/env bash
: > "${FM_FAKE_FLEET_SYNC_STARTED_MARKER:?}"
SH
  chmod +x "$fake_root/bin/fm-fleet-sync.sh"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$fake_root" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only \
    FM_BOOTSTRAP_NETWORK_LOCK_PID=111111 FM_FAKE_FLEET_SYNC_STARTED_MARKER="$marker" \
    "$ROOT/bin/fm-bootstrap.sh")
  assert_absent "$marker" "a stale worker refreshed project clones after lock handoff"
  assert_contains "$out" "changed before dead-secondmate relaunch" \
    "the stale worker did not report the refused liveness sweep"
  assert_contains "$out" "changed before secondmate convergence" \
    "the stale worker did not report the refused convergence sweep"
  assert_contains "$out" "changed before pending handoff delivery" \
    "the stale worker did not report the refused handoff sweep"
  assert_contains "$out" "changed before project clone refresh" \
    "the stale worker did not report the refused clone refresh"
  pass "bootstrap: every deferred mutating sweep rechecks fleet-lock ownership"
}

# The verdict costs three subprocesses, so a caller that already has it can hand
# it over - but only one hop, and never onward into a spawned agent's
# environment, where it could outlive a tasks-axi upgrade.
# assert_timing_record <log> <scope> <name> <detail> <msg>: one bin/fm-timing-lib.sh
# record with exactly these fields must exist. Field-exact rather than a substring
# match, so a detail that landed in the wrong column cannot pass.
assert_timing_record() {
  local log=$1 scope=$2 name=$3 detail=$4 msg=$5
  awk -F'\t' -v s="$scope" -v n="$name" -v d="$detail" '
    $1 == "v1" && $2 == s && $3 == n && $6 == d { found = 1 }
    END { exit found ? 0 : 1 }
  ' "$log" || fail "$msg"$'\n'"$(cat "$log")"
}

# The deferred network stage publishes ONE started/finished pair, so a slow run
# used to be unattributable without re-running it by hand. These are the records
# that make it attributable, and they must come from the real sweeps rather than
# a stand-in: what is being pinned is that each network owner is actually wrapped.
# bin/fm-timing-lib.sh stays inert unless FM_TIMING_LOG names a file, so an
# ordinary bootstrap run is unaffected either way, which is asserted here too.
test_network_phases_record_per_step_elapsed_times() {
  local case_dir fakebin log fields
  case_dir="$TMP_ROOT/network-timings"
  mkdir -p "$case_dir/home/config" "$case_dir/home/state" "$case_dir/home/data" "$case_dir/home/projects"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' $$ > "$case_dir/home/state/.lock"
  fakebin=$(make_fake_toolchain "$case_dir")
  # A real clone with a real origin, so fm-fleet-sync.sh genuinely iterates it.
  fm_git_init_commit "$case_dir/home/projects/alpha"
  fm_git_add_origin "$case_dir/home/projects/alpha" "$case_dir/alpha-origin"
  # A secondmate the liveness sweep must account for. Whatever verdict it reaches
  # is owned elsewhere; what matters here is that the step is measured.
  fm_write_secondmate_meta "$case_dir/home/state/mate-a.meta" "$case_dir/home"

  log="$case_dir/timings.tsv"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only \
    FM_BOOTSTRAP_NETWORK_LOCK_PID=$$ FM_TIMING_LOG="$log" FM_TIMING_EPOCH_MS=0 \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1

  assert_present "$log" "the network phase recorded no elapsed times at all"
  assert_timing_record "$log" phase gh-auth '' "the GitHub auth probe was not timed"
  assert_timing_record "$log" phase secondmate-liveness '' "the dead-secondmate relaunch sweep was not timed"
  assert_timing_record "$log" phase secondmate-sync '' "the secondmate convergence sweep was not timed"
  assert_timing_record "$log" phase handoff-delivery '' "the pending handoff sweep was not timed"
  assert_timing_record "$log" phase fleet-sync '' "the project clone refresh was not timed"
  assert_timing_record "$log" secondmate liveness mate-a \
    "the liveness sweep was not attributed to the individual secondmate it checked"
  assert_timing_record "$log" clone sync alpha \
    "the clone refresh was not attributed to the individual clone it refreshed"

  # Every record carries a start offset and an elapsed time, both numeric, so the
  # artifact can be read as a timeline rather than a bag of durations.
  fields=$(awk -F'\t' '$4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ { n++ } END { print n+0 }' "$log")
  [ "$fields" = "$(grep -c . "$log")" ] \
    || fail "some records lack a numeric start offset and elapsed time: $(cat "$log")"

  # And an ordinary run - the local half, or any caller that never asked for
  # timings - writes nothing anywhere.
  rm -f "$log"
  PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 FM_BOOTSTRAP_NETWORK=only \
    FM_BOOTSTRAP_NETWORK_LOCK_PID=$$ \
    "$ROOT/bin/fm-bootstrap.sh" >/dev/null 2>&1
  assert_absent "$log" "a run that never asked for timings recorded them anyway"
  pass "bootstrap: each deferred network phase, secondmate, and clone records its own elapsed time"
}

test_tasks_axi_verdict_handoff_is_consumed_once() {
  local case_dir fakebin log out
  case_dir="$TMP_ROOT/tasks-axi-handoff"
  mkdir -p "$case_dir/home/config"
  fakebin=$(make_fake_toolchain "$case_dir")
  log="$case_dir/tasks-axi.log"
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_TASKS_AXI_LOG:?}"
printf '0.0.1\n'
exit 0
SH
  chmod +x "$fakebin/tasks-axi"

  # Without the handoff, the incompatible stub is probed and reported.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "MISSING: tasks-axi (install:" "the unaided run did not probe tasks-axi"
  assert_grep '--version' "$log" "the unaided run never ran the probe"

  # With it, the probe is skipped entirely and the handed-in verdict is used.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_TASKS_AXI_COMPATIBLE=1 "$ROOT/bin/fm-bootstrap.sh")
  assert_not_contains "$out" "MISSING: tasks-axi" "the handed-in verdict was ignored"
  [ ! -s "$log" ] || fail "the handed-in verdict did not save the probe: $(cat "$log")"

  # A malformed value is not a verdict.
  : > "$log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
    FM_TASKS_AXI_COMPATIBLE=yes "$ROOT/bin/fm-bootstrap.sh")
  assert_contains "$out" "MISSING: tasks-axi (install:" "a malformed handoff value was trusted"

  # And the handoff never reaches a grandchild: bootstrap spawns agents, and a
  # verdict cached into an agent's environment would outlive the tool it describes.
  out=$(FM_TASKS_AXI_COMPATIBLE=1 bash -c '. "$1"; printf "%s\n" "${FM_TASKS_AXI_COMPATIBLE-unset}"' \
    _ "$ROOT/bin/fm-tasks-axi-lib.sh")
  [ "$out" = unset ] || fail "sourcing the library left the handoff in the environment: $out"
  pass "bootstrap: the tasks-axi compatibility verdict travels exactly one process hop"
}

test_crew_dispatch_active_rules_are_verbose_bootstrap_info() {
  local case_dir fakebin out expect
  case_dir="$TMP_ROOT/dispatch-active"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  printf '%s\n' '{"rules":[{"when":"fresh news","use":{"harness":"grok"},"why":"current context"},{"when":"big feature","use":[{"harness":"claude","model":"claude-sonnet-5","effort":"high"},{"harness":"codex","model":"gpt-5.5","effort":"high"}]},{"when":"legacy feature","use":[{"harness":"claude"},{"harness":"codex"}],"select":"quota-balanced"}],"default":[{"harness":"pi","model":"anthropic/claude-sonnet-5","effort":"high"},{"harness":"grok","model":"grok-4.5","effort":"high"}]}' > "$case_dir/home/config/crew-dispatch.json"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "active dispatch profile should be silent by default, got: $out"

  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_BOOTSTRAP_VERBOSE_FACTS=1 FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")

  expect=$'BOOTSTRAP_INFO: crew dispatch active config/crew-dispatch.json\nBOOTSTRAP_INFO: crew dispatch rule: fresh news -> grok\nBOOTSTRAP_INFO: crew dispatch rule: big feature -> quota-balanced[claude/claude-sonnet-5/high, codex/gpt-5.5/high]\nBOOTSTRAP_INFO: crew dispatch rule: legacy feature -> quota-balanced[claude, codex]\nBOOTSTRAP_INFO: crew dispatch default: quota-balanced[pi/anthropic/claude-sonnet-5/high, grok/grok-4.5/high]'
  [ "$out" = "$expect" ] || fail "active dispatch verbose info block mismatch"$'\n'"expected: $expect"$'\n'"actual:   $out"
  pass "bootstrap surfaces active crew-dispatch rules only as verbose BOOTSTRAP_INFO"
}

test_crew_dispatch_validation() {
  local label body expect mode case_dir fakebin out child_env n codex_home
  n=0
  while IFS='^' read -r label body mode expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/dispatch-$n"
    mkdir -p "$case_dir/home/config"
    printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
    printf '%s\n' "$body" > "$case_dir/home/config/crew-dispatch.json"
    if [ "$label" != "missing rule id is flagged" ] && jq -e . "$case_dir/home/config/crew-dispatch.json" >/dev/null 2>&1; then
      jq 'if (.rules | type) == "array" then .rules |= (to_entries | map(.value + {id: ("rule_" + ((.key + 1) | tostring))})) else . end' "$case_dir/home/config/crew-dispatch.json" > "$case_dir/dispatch-with-ids.json"
      mv "$case_dir/dispatch-with-ids.json" "$case_dir/home/config/crew-dispatch.json"
    fi
    fakebin=$(make_fake_toolchain "$case_dir")
    add_real_jq "$fakebin"
    codex_home="$case_dir/codex-home"
    mkdir -p "$case_dir/playbot-harness"
    printf '%s\n' '{"models":[{"slug":"gpt-6.2-sol","supported_reasoning_levels":[{"effort":"medium"}]}]}' > "$case_dir/playbot-harness/playbot-model-catalog.json"
    case "$label" in
      "codex Luna max effort is accepted via catalog")
        mkdir -p "$codex_home"
        printf '%s\n' '{"models":[{"slug":"gpt-5.6-luna","supported_reasoning_levels":[{"effort":"high"},{"effort":"max"}]}]}' > "$codex_home/models_cache.json" ;;
      "codex gpt-6-luna max effort is accepted via catalog")
        mkdir -p "$codex_home"
        printf '%s\n' '{"models":[{"slug":"gpt-6-luna","supported_reasoning_levels":[{"effort":"medium"},{"effort":"max"}]}]}' > "$codex_home/models_cache.json" ;;
      "codex catalog model without max is flagged")
        mkdir -p "$codex_home"
        printf '%s\n' '{"models":[{"slug":"gpt-5","supported_reasoning_levels":[{"effort":"high"},{"effort":"xhigh"}]},{"slug":"gpt-6-luna","supported_reasoning_levels":[{"effort":"max"}]}]}' > "$codex_home/models_cache.json" ;;
    esac
    out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
      CODEX_HOME="$codex_home" PLAYBOT_HARNESS_HOME="$case_dir/playbot-harness" TYPESAFE_API_KEY=test-key FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
    case "$mode" in
      empty)
        [ -z "$out" ] || fail "$label: expected silence, got: $out" ;;
      exact)
        [ "$out" = "$expect" ] || fail "$label: expected '$expect', got: $out" ;;
      grep)
        printf '%s\n' "$out" | grep -Fx "$expect" >/dev/null || fail "$label: missing '$expect' (got: $out)" ;;
    esac
  done <<'ROWS'
malformed dispatch config is flagged^{"rules":[^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - malformed JSON
missing rule id is flagged^{"rules":[{"when":"anything","use":{"harness":"codex"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each rule needs a stable id matching ^[a-z][a-z0-9_-]*$ other than default
unverified dispatch harness is flagged^{"rules":[{"when":"anything","use":{"harness":"spaceship"}}],"default":{"harness":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - unverified harness: spaceship
Playbot profile is accepted^{"rules":[{"when":"FrogPile work","use":[{"surface":"playbot","model":"gpt-6.2-sol","effort":"medium"},{"harness":"codex"}]}]}^empty^
unknown Playbot model is flagged^{"rules":[{"when":"FrogPile work","use":{"surface":"playbot","model":"not-listed","effort":"medium"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - unknown Playbot model: not-listed
codex Luna max effort is accepted via catalog^{"rules":[{"when":"big feature","use":{"harness":"codex","model":"gpt-5.6-luna","effort":"max"}}]}^empty^
codex gpt-6-luna max effort is accepted via catalog^{"rules":[{"when":"big feature","use":{"harness":"codex","model":"gpt-6-luna","effort":"max"}}]}^empty^
codex Luna max effort is flagged without a readable catalog^{"rules":[{"when":"big feature","use":{"harness":"codex","model":"gpt-5.6-luna","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:max
codex catalog model without max is flagged^{"rules":[{"when":"big feature","use":{"harness":"codex","model":"gpt-5","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:max
unsupported grok max effort is flagged^{"rules":[{"when":"deep current work","use":{"harness":"grok","model":"grok-4","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: grok:max
unsupported grok xhigh effort is flagged^{"rules":[{"when":"deep current work","use":{"harness":"grok","model":"grok-4","effort":"xhigh"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: grok:xhigh
native pi ultra is accepted^{"rules":[],"default":{"harness":"pi","model":"codex-native/gpt-6-astra","effort":"ultra","provider":"codex"}}^empty^
native signed pi ultra is accepted^{"rules":[{"when":"native reasoning","use":{"harness":"pi-signed","model":"codex-native/gpt-6-astra","effort":"ultra","provider":"codex"}}]}^empty^
ordinary pi ultra is refused^{"default":{"harness":"pi","model":"openai-codex/gpt-6-astra","effort":"ultra","provider":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: pi:ultra
missing native model ultra is refused^{"default":{"harness":"pi","effort":"ultra","provider":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: pi:ultra
empty native model ultra is refused^{"default":{"harness":"pi","model":"codex-native/","effort":"ultra","provider":"codex"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: pi:ultra
codex harness ultra is refused^{"default":{"harness":"codex","model":"codex-native/gpt-6-astra","effort":"ultra"}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:ultra
pi max effort is accepted^{"rules":[{"when":"deep coding","use":{"harness":"pi","model":"openai-codex/gpt-5.6-sol","effort":"max","provider":"codex"}}]}^empty^
pi-signed max effort is accepted^{"rules":[{"when":"signed coding","use":{"harness":"pi-signed","model":"openai-codex/gpt-5.6-sol","effort":"max","provider":"codex"}}]}^empty^
muse shared efforts are accepted^{"rules":[{"when":"muse low","use":{"harness":"muse","effort":"low"}},{"when":"muse medium","use":{"harness":"muse","effort":"medium"}},{"when":"muse high","use":{"harness":"muse","effort":"high"}},{"when":"muse xhigh","use":{"harness":"muse","effort":"xhigh"}},{"when":"muse max","use":{"harness":"muse","effort":"max"}}]}^empty^
unsupported muse ultra effort is flagged^{"rules":[{"when":"muse ultra","use":{"harness":"muse","effort":"ultra"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: muse:ultra
agy model profile is accepted^{"rules":[{"when":"agy work","use":{"harness":"agy","model":"gemini-3.8-flash-high"}}]}^empty^
gemini profile with explicit provider is accepted^{"rules":[{"when":"gemini work","use":{"harness":"gemini","model":"gemini-3.8-flash-high","provider":"google"}}]}^empty^
agy low medium high efforts are accepted^{"rules":[{"when":"agy low","use":{"harness":"agy","effort":"low"}},{"when":"agy medium","use":{"harness":"agy","effort":"medium"}},{"when":"agy high","use":{"harness":"agy","effort":"high"}}]}^empty^
unsupported agy xhigh effort is flagged^{"rules":[{"when":"agy xhigh","use":{"harness":"agy","effort":"xhigh"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: agy:xhigh
unsupported agy max effort is flagged^{"rules":[{"when":"agy max","use":{"harness":"agy","effort":"max"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: agy:max
unsupported opencode effort is flagged^{"rules":[{"when":"opencode work","use":{"harness":"opencode","model":"anthropic/claude-sonnet-4-5","effort":"high","provider":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: opencode:high
kimi model profile is accepted^{"rules":[{"when":"kimi work","use":{"harness":"kimi","model":"kimi-code/k3"}}]}^empty^
unsupported kimi effort is flagged^{"rules":[{"when":"kimi work","use":{"harness":"kimi","model":"kimi-code/k3","effort":"high"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: kimi:high
cursor model profile is accepted^{"rules":[{"when":"cursor work","use":{"harness":"cursor","model":"cursor-grok-4.5-high"}}]}^empty^
unsupported cursor effort is flagged^{"rules":[{"when":"cursor work","use":{"harness":"cursor","model":"cursor-grok-4.5-high","effort":"high"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: cursor:high
array use with quota-balanced is accepted^{"rules":[{"when":"big feature","use":[{"harness":"claude","model":"claude-sonnet-5","effort":"high"},{"harness":"codex","model":"gpt-5.5","effort":"high"}],"select":"quota-balanced"}]}^empty^
array use with ordered is accepted^{"rules":[{"when":"big feature","use":[{"harness":"claude"},{"harness":"codex"}],"select":"ordered"}]}^empty^
array use with ranked and prepaid is accepted^{"rules":[{"when":"big feature","use":[{"harness":"claude","prepaid_preference":true},{"harness":"codex"}],"select":"ranked"}]}^empty^
array use without select is accepted^{"rules":[{"when":"big feature","use":[{"harness":"claude"},{"harness":"codex"}]}]}^empty^
one-element array use is accepted^{"rules":[{"when":"focused feature","use":[{"harness":"claude"}]}]}^empty^
default array is accepted^{"default":[{"harness":"pi","model":"anthropic/claude-sonnet-5"},{"harness":"grok"}]}^empty^
provider-less multi-provider profile remains accepted without opt-in^{"rules":[{"when":"cross-provider work","use":{"harness":"opencode","model":"anthropic/claude-sonnet-4-5"}}],"default":{"harness":"pi","model":"anthropic/claude-sonnet-5"}}^empty^
one-element default array is accepted^{"default":[{"harness":"codex"}]}^empty^
empty array use is flagged^{"rules":[{"when":"big feature","use":[]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each rule needs at least one use profile
array profile without harness is flagged^{"rules":[{"when":"big feature","use":[{"model":"gpt-5.5"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each use profile needs harness
array profile with malformed model is flagged^{"rules":[{"when":"big feature","use":[{"harness":"codex","model":5}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
resolve fields are accepted^{"rules":[{"when":"hard design","approval":"captain","floor":{"scope":"model:fable","min_percent":20,"provider":"claude"},"use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":"codex"},{"harness":"codex","model":"gpt-5.6-sol","floor":{"scope":"all_models","min_percent":50}}]}],"default":[{"harness":"pi","model":"kimi-code/k3","provider":"kimi","floor":{"scope":"all_models","min_percent":10}}]}^empty^
non-captain approval is flagged^{"rules":[{"when":"hard design","approval":"firstmate","use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - approval must be "captain" when present
rule floor without provider is flagged^{"rules":[{"when":"hard design","floor":{"scope":"model:fable","min_percent":20},"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z
rule floor uppercase provider is flagged^{"rules":[{"when":"hard design","floor":{"scope":"model:fable","min_percent":20,"provider":"CLAUDE"},"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z
rule floor out of range is flagged^{"rules":[{"when":"hard design","floor":{"scope":"model:fable","min_percent":120,"provider":"claude"},"use":{"harness":"claude"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\z
empty profile provider is flagged^{"rules":[{"when":"images","use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":""}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
whitespace profile provider is flagged^{"rules":[{"when":"images","use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":" claude"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
newline profile provider is flagged^{"rules":[{"when":"images","use":[{"harness":"pi","model":"openai-codex/gpt-5.6-sol","provider":"claude\n"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
profile floor without scope is flagged^{"rules":[{"when":"images","use":[{"harness":"codex","floor":{"min_percent":50}}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile floor needs scope and min_percent 0..100
profile floor provider override is flagged^{"rules":[{"when":"images","use":{"harness":"codex","floor":{"scope":"all_models","min_percent":50,"provider":"claude"}}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - use profile floor needs scope and min_percent 0..100
unknown select is flagged^{"rules":[{"when":"big feature","use":[{"harness":"claude"},{"harness":"codex"}],"select":"mystery"}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - unknown select: mystery
array profile codex max without Luna model is flagged^{"rules":[{"when":"big feature","use":[{"harness":"codex","effort":"max"}]}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - invalid effort: codex:max
empty default array is flagged^{"default":[]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default needs at least one profile
non-object default array entry is flagged^{"default":["codex"]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each default profile must be an object
default array profile without harness is flagged^{"default":[{"model":"gpt-5.5"}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - each default profile needs harness
default array malformed effort is flagged^{"default":[{"harness":"codex","effort":3}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present
default profile floor without min_percent is flagged^{"default":[{"harness":"codex","floor":{"scope":"all_models"}}]}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile floor needs scope and min_percent 0..100
default profile floor provider override is flagged^{"default":{"harness":"codex","floor":{"scope":"all_models","min_percent":50,"provider":"claude"}}}^exact^CREW_DISPATCH: invalid config/crew-dispatch.json - default profile floor needs scope and min_percent 0..100
ROWS

  case_dir="$TMP_ROOT/dispatch-opt-in-gate"
  mkdir -p "$case_dir/home/config"
  printf '%s\n' manual > "$case_dir/home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$case_dir")
  add_real_jq "$fakebin"

  printf '%s\n' '{"rules":[{"when":"legacy malformed model","use":{"harness":"codex","model":5}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings when present' ] \
    || fail "no-key use-profile diagnostic changed from main, got: $out"

  printf '%s\n' '{"default":{"harness":"codex","effort":3}}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - default profile model and effort must be non-empty strings when present' ] \
    || fail "no-key default-profile diagnostic changed from main, got: $out"

  printf '%s\n' '{"rules":[{"when":"legacy metadata","approval":"firstmate","floor":{"scope":"all_models","min_percent":200,"provider":"CLAUDE"},"use":{"harness":"claude","provider":"Anthropic","floor":{"scope":"all_models"}}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "resolver-only fields must be ignored without the typed key, got: $out"
  jq '.rules[0].id = "rule_1"' "$case_dir/home/config/crew-dispatch.json" > "$case_dir/typed-dispatch.json"
  mv "$case_dir/typed-dispatch.json" "$case_dir/home/config/crew-dispatch.json"
  printf '%s\n' 'TYPESAFE_API_KEY=test-key' > "$case_dir/home/.env"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - use profile model and effort must be non-empty strings, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\z when present' ] \
    || fail "typed .env key must activate resolver-field validation, got: $out"

  rm -f "$case_dir/home/.env"
  printf '%s\n' '{"rules":[{"when":"gemini work","use":{"harness":"gemini","model":"gemini-3.8-flash-high","provider":"google"}}]}' > "$case_dir/home/config/crew-dispatch.json"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ "$out" = 'CREW_DISPATCH: invalid config/crew-dispatch.json - unverified harness: gemini' ] \
    || fail "no-key bootstrap must preserve its former verified-harness baseline, got: $out"
  jq '.rules[0].id = "rule_1"' "$case_dir/home/config/crew-dispatch.json" > "$case_dir/typed-dispatch.json"
  mv "$case_dir/typed-dispatch.json" "$case_dir/home/config/crew-dispatch.json"
  printf '%s\n' 'TYPESAFE_API_KEY=test-key' > "$case_dir/home/.env"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "typed resolution should add verified Gemini crewmate routing, got: $out"

  rm -f "$case_dir/home/.env"
  : > "$case_dir/child-env.log"
  out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/home" \
    TYPESAFE_API_KEY=test-key FM_TEST_CHILD_ENV_LOG="$case_dir/child-env.log" \
    FM_FAKE_TREEHOUSE_LEASE_HELP=1 "$ROOT/bin/fm-bootstrap.sh")
  [ -z "$out" ] || fail "environment-key validation should remain silent, got: $out"
  child_env=$(cat "$case_dir/child-env.log")
  [ -n "$child_env" ] || fail "bootstrap child environment probe did not run"
  assert_not_contains "$child_env" 'secret-present' "bootstrap children never inherit the typesafe key"
  pass "bootstrap gates resolver fields and additive harnesses on the typed key"
}

# --- crew working-directory check (bin/fm-bootstrap.sh crew_cwd_reconcile) ---
#
# Each case builds a real process tree standing in for a restored pane: a root
# shell (the pane's own process) whose child is an agent-named process, each
# with its own working directory. A fake tmux reports that root as the pane's
# process, so the sweep has to walk down to the agent and read the agent's
# directory, not the pane's.

# crew_cwd_procs_in <dir> [skip-pid]: pids whose working directory is <dir> or
# under it, other than <skip-pid>. Written to a file so the fake treehouse can
# take the same reading.
crew_cwd_write_procs_helper() {  # <file>
  cat > "$1" <<'SH'
crew_cwd_procs_in() {
  local dir=$1 skip=${2:-} p cwd
  if [ -d /proc/self ]; then
    for p in /proc/[0-9]*; do
      cwd=$(readlink "$p/cwd" 2>/dev/null) || continue
      case "$cwd" in
        "$dir"|"$dir"/*) [ "${p#/proc/}" = "$skip" ] || printf '%s\n' "${p#/proc/}" ;;
      esac
    done
  else
    lsof -a -d cwd -Fpn 2>/dev/null | awk -v d="$dir" -v skip="$skip" '
      /^p/ { pid = substr($0, 2) }
      /^n/ { path = substr($0, 2); if ((path == d || index(path, d "/") == 1) && pid != skip) print pid }'
  fi
}
SH
}

# make_crew_cwd_case <name>: a slot case (make_slot_case) plus a fake tmux that
# names the window and answers #{pane_pid} with FM_TEST_PANE_PID, a fake
# treehouse whose status is FM_FAKE_TREEHOUSE_SLOT_STATUS - or, for `count`,
# in-use only while some process OTHER than FM_TEST_AGENT_PID works inside the
# slot (a Treehouse that does not see the agent) - and a logging fm-control.sh
# stub under the FM_ROOT the bootstrap run resolves.
# Echoes "<case-dir>|<home>|<project>|<worktree>|<fakebin>".
make_crew_cwd_case() {
  local name=$1 rec case_dir home proj wt fakebin
  rec=$(make_slot_case "$name" in-use)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  crew_cwd_write_procs_helper "$case_dir/procs-in.sh"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf '%s\n' "${FM_TEST_TMUX_WINDOWS:-}"; exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_pid*)
          if [ -s "${FM_TEST_PANE_PID_FILE:-}" ]; then cat "$FM_TEST_PANE_PID_FILE"; else printf '%s\n' "${FM_TEST_PANE_PID:-}"; fi
          exit 0
          ;;
      esac
    done
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = get ] && [ "\${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease] [--lease-holder <holder>]'
  exit 0
fi
if [ "\${1:-}" = status ] && [ "\${2:-}" = --json ]; then
  status=\${FM_FAKE_TREEHOUSE_SLOT_STATUS:-in-use}
  if [ "\$status" = count ]; then
    . '$case_dir/procs-in.sh'
    status=available
    [ -z "\$(crew_cwd_procs_in '$wt' "\${FM_TEST_AGENT_PID:-}")" ] || status=in-use
  fi
  printf '[{"name":"1","path":"%s","status":"%s","lease_id":"","lease_holder":"","leased_at":null,"processes":[]}]\n' '$wt' "\$status"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  mkdir -p "$home/bin"
  cat > "$home/bin/fm-control.sh" <<'SH'
#!/usr/bin/env bash
{
  printf 'FM_HOME=%s\n' "${FM_HOME:-}"
  printf 'FM_SPAWN_NO_GUARD=%s\n' "${FM_SPAWN_NO_GUARD:-}"
  printf 'arg=%s\n' "$@"
} >> "${FM_TEST_CONTROL_LOG:?}"
if [ -n "${FM_TEST_CONTROL_MOVE_TO:-}" ]; then
  printf '%s\n' "$FM_TEST_CONTROL_MOVE_TO" > "${FM_TEST_PANE_PID_FILE:?}"
fi
if [ "${FM_TEST_CONTROL_FAIL:-0}" = 1 ]; then
  echo "error: endpoint state is ambiguous; refusing to relaunch" >&2
  exit 1
fi
exit 0
SH
  chmod +x "$home/bin/fm-control.sh"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

# start_crew_cwd_tree <case-dir> <root-cwd> <agent-cwd>: a root shell working in
# <root-cwd> whose child is an agent-named process working in <agent-cwd>.
# Echoes "<root-pid> <agent-pid>".
start_crew_cwd_tree() {
  local dir=$1 root_cwd=$2 agent_cwd=$3 root agent='' tries=0
  mkdir -p "$dir/agentbin"
  fm_test_build_sleeper "$dir/agentbin/sleeper" || fail "could not build the process-identity fixture"
  ln -sf "$dir/agentbin/sleeper" "$dir/agentbin/claude"
  # shellcheck disable=SC2016 # expanded by the root shell.
  ( cd "$root_cwd" && exec sh -c '(cd "$2" && exec "$1" 300); :' sh "$dir/agentbin/claude" "$agent_cwd" ) \
    </dev/null >/dev/null 2>&1 &
  root=$!
  while [ -z "$agent" ] && [ "$tries" -lt 50 ]; do
    agent=$(pgrep -P "$root" 2>/dev/null | head -1)
    [ -n "$agent" ] || sleep 0.1
    tries=$((tries + 1))
  done
  [ -n "$agent" ] || fail "the fake agent process never started under root $root"
  printf '%s %s\n' "$root" "$agent"
}

stop_crew_cwd_tree() {  # <root-pid> <agent-pid>
  kill "$2" "$1" 2>/dev/null || true
}

run_crew_cwd_bootstrap() {  # <home> <fakebin> <id> <root-pid> <log> [VAR=value ...]
  local home=$1 fakebin=$2 id=$3 root=$4 log=$5
  shift 5
  run_slot_bootstrap "$home" "$fakebin" FM_TEST_TMUX_WINDOWS="fm-$id" \
    FM_TEST_PANE_PID="$root" FM_TEST_CONTROL_LOG="$log" "$@"
}

wait_crew_cwd_wake() {  # <home> <id>: the detached relaunch worker's outcome wake
  local tries=0
  while ! grep -qF "crew-cwd:$2" "$1/state/.wake-queue" 2>/dev/null; do
    [ "$tries" -lt 100 ] || fail "the background relaunch of $2 never queued its outcome wake"
    sleep 0.1
    tries=$((tries + 1))
  done
}

write_crew_cwd_meta() {  # <home> <id> <worktree> <project>
  fm_write_meta "$1/state/$2.meta" \
    "window=firstmate:fm-$2" "endpoint_task_id=$2" \
    "worktree=$3" "project=$4" "harness=claude" "kind=ship"
}

test_crew_cwd_inside_recorded_copy_is_silent() {
  local rec case_dir home proj wt fakebin out id=cwd-ok-task log tree root agent

  rec=$(make_crew_cwd_case crew-cwd-ok)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  # The pane's own process sits in the primary checkout - the shape a
  # `treehouse get` subshell leaves - while the agent works in its copy.
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$wt")
  read -r root agent <<EOF
$tree
EOF
  # shellcheck source=/dev/null
  . "$case_dir/procs-in.sh"
  crew_cwd_procs_in "$proj" | grep -qx "$root" \
    || fail "precondition: the pane root should work in the primary checkout"

  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log")
  stop_crew_cwd_tree "$root" "$agent"
  assert_not_contains "$out" CREW_CWD "a worker inside its recorded copy was reported misplaced"
  assert_not_contains "$out" BOOTSTRAP_INFO "a correctly placed worker on an in-use slot produced a fact"
  [ ! -s "$log" ] || fail "a correctly placed worker was relaunched: $(cat "$log")"
  pass "crew working directory: an agent inside its recorded copy is left alone, whatever its pane root's directory"
}

test_crew_cwd_in_primary_checkout_is_relaunched() {
  local rec case_dir home proj wt fakebin out id=cwd-primary-task log tree root agent

  rec=$(make_crew_cwd_case crew-cwd-primary)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$proj")
  read -r root agent <<EOF
$tree
EOF

  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log")
  assert_contains "$out" "CREW_CWD: task $id's agent is running in the primary checkout $proj instead of its recorded local copy $wt; started relaunching it into that copy with a progress note in the background" \
    "a locked session did not report the background relaunch it started"
  wait_crew_cwd_wake "$home" "$id"
  assert_grep "FM_HOME=$home" "$log" "the relaunch did not carry the explicit home"
  assert_grep "arg=$id" "$log" "the relaunch did not target the task id"
  assert_grep "arg=relaunch" "$log" "the lifecycle owner was not asked to relaunch"
  assert_grep "arg=--note" "$log" "the relaunch carried no progress note"
  assert_grep "instead of its recorded local copy $wt" "$log" "the progress note did not name the copy"
  assert_grep "FM_SPAWN_NO_GUARD=1" "$log" "the relaunch did not bypass the spawn guard"
  assert_grep "check: crew-cwd: task $id's agent was running in the primary checkout $proj instead of its recorded local copy $wt; relaunched it into that copy" \
    "$home/state/.wake-queue" "the background relaunch did not queue its success as a check wake"

  : > "$log"; : > "$home/state/.wake-queue"
  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" FM_TEST_CONTROL_FAIL=1)
  assert_contains "$out" "started relaunching it into that copy with a progress note in the background" \
    "a locked session did not report the background relaunch it started"
  wait_crew_cwd_wake "$home" "$id"
  assert_grep "arg=relaunch" "$log" "the failing relaunch was never attempted"
  assert_grep "the automatic relaunch failed: error: endpoint state is ambiguous; refusing to relaunch; relaunch it into that copy with FM_HOME=$home bin/fm-control.sh $id relaunch" \
    "$home/state/.wake-queue" "a failed relaunch was not queued with its refusal and the manual command"

  : > "$log"
  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" FM_BOOTSTRAP_DETECT_ONLY=1)
  stop_crew_cwd_tree "$root" "$agent"
  assert_contains "$out" "CREW_CWD: task $id's agent is running in the primary checkout $proj instead of its recorded local copy $wt; read-only session must leave the relaunch to the session holding the fleet lock" \
    "a read-only session did not report the misplaced worker as advisory"
  [ ! -s "$log" ] || fail "a read-only session relaunched a worker: $(cat "$log")"
  pass "crew working directory: an agent in the primary checkout is relaunched in the background by a locked session and only reported by a read-only one"
}

wait_crew_cwd_worker_gone() {  # <home>: the detached relaunch worker for <home> has exited
  local tries=0
  while pgrep -f "fm-crew-cwd-relaunch .*$1/bin/fm-control.sh" >/dev/null 2>&1; do
    [ "$tries" -lt 100 ] || fail "the background relaunch worker never exited"
    sleep 0.1
    tries=$((tries + 1))
  done
}

test_crew_cwd_failed_relaunch_of_a_moved_agent_queues_no_failure() {
  local rec case_dir home proj wt fakebin out id=cwd-moved-task log tree root agent moved_root moved_agent pidfile

  rec=$(make_crew_cwd_case crew-cwd-moved)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$proj")
  read -r root agent <<EOF
$tree
EOF
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$wt")
  read -r moved_root moved_agent <<EOF
$tree
EOF
  pidfile="$case_dir/pane-pid"
  printf '%s\n' "$root" > "$pidfile"

  # A concurrent relaunch moves the agent into its copy while this one is
  # refused: the refusal is not a misplaced worker, so no failure is queued.
  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" \
    FM_TEST_PANE_PID_FILE="$pidfile" FM_TEST_CONTROL_MOVE_TO="$moved_root" FM_TEST_CONTROL_FAIL=1)
  assert_contains "$out" "started relaunching it into that copy with a progress note in the background" \
    "a locked session did not report the background relaunch it started"
  wait_crew_cwd_worker_gone "$home"
  assert_grep "arg=relaunch" "$log" "the relaunch was never attempted"
  ! grep -qF "crew-cwd:$id" "$home/state/.wake-queue" 2>/dev/null \
    || fail "a refused relaunch of an agent already inside its copy queued a wake: $(cat "$home/state/.wake-queue")"
  stop_crew_cwd_tree "$root" "$agent"
  stop_crew_cwd_tree "$moved_root" "$moved_agent"
  pass "crew working directory: a refused relaunch of an agent already moved into its copy queues no failure"
}

test_crew_cwd_worker_skips_an_agent_already_back_in_its_copy() {
  local rec case_dir home proj wt fakebin out id=cwd-back-task log tree root agent moved_root moved_agent pidfile holder tries=0

  rec=$(make_crew_cwd_case crew-cwd-back)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$proj")
  read -r root agent <<EOF
$tree
EOF
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$wt")
  read -r moved_root moved_agent <<EOF
$tree
EOF
  pidfile="$case_dir/pane-pid"
  printf '%s\n' "$root" > "$pidfile"
  # An earlier relaunch worker of this home still holds the turn.
  # shellcheck disable=SC2016 # expanded by the holder shell.
  FM_HOME="$home" STATE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$STATE/.crew-cwd-relaunch.lock" || exit 1
    : > "$2/held"
    while [ ! -e "$2/release" ]; do sleep 0.1; done
    fm_lock_release "$STATE/.crew-cwd-relaunch.lock"' sh "$ROOT" "$case_dir" </dev/null >/dev/null 2>&1 &
  holder=$!
  while [ ! -e "$case_dir/held" ]; do
    [ "$tries" -lt 100 ] || fail "the relaunch lock holder never took the lock"
    sleep 0.1
    tries=$((tries + 1))
  done

  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" FM_TEST_PANE_PID_FILE="$pidfile")
  assert_contains "$out" "started relaunching it into that copy with a progress note in the background" \
    "a locked session did not report the background relaunch it started"
  # While this worker waits its turn, the earlier one moves the agent.
  printf '%s\n' "$moved_root" > "$pidfile"
  : > "$case_dir/release"
  wait "$holder" 2>/dev/null || true
  wait_crew_cwd_worker_gone "$home"
  stop_crew_cwd_tree "$root" "$agent"
  stop_crew_cwd_tree "$moved_root" "$moved_agent"
  [ ! -s "$log" ] || fail "an agent already back in its copy was relaunched again: $(cat "$log")"
  ! grep -qF "crew-cwd:$id" "$home/state/.wake-queue" 2>/dev/null \
    || fail "a skipped relaunch queued a wake: $(cat "$home/state/.wake-queue")"
  pass "crew working directory: a relaunch worker waits its turn and skips an agent already back in its copy"
}

test_crew_cwd_relaunch_under_way_is_not_repeated() {
  local rec case_dir home proj wt fakebin out id=cwd-busy-task log tree root agent holder tries=0

  rec=$(make_crew_cwd_case crew-cwd-busy)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$proj")
  read -r root agent <<EOF
$tree
EOF
  printf 'v1\ntask=%s\nphase=launching\n' "$id" > "$home/state/$id.control-relaunch"
  # shellcheck disable=SC2016 # expanded by the holder shell.
  FM_HOME="$home" STATE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$STATE/.control-$2.lock" || exit 1
    : > "$3"; sleep 30' sh "$ROOT" "$id" "$case_dir/held" </dev/null >/dev/null 2>&1 &
  holder=$!
  while [ ! -e "$case_dir/held" ]; do
    [ "$tries" -lt 100 ] || fail "the control lock holder never took the lock"
    sleep 0.1
    tries=$((tries + 1))
  done

  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log")
  pkill -P "$holder" 2>/dev/null || true
  kill "$holder" 2>/dev/null || true
  stop_crew_cwd_tree "$root" "$agent"
  assert_contains "$out" "CREW_CWD: task $id's agent is running in the primary checkout $proj instead of its recorded local copy $wt; a relaunch into that copy is already under way, so no second one was started" \
    "a relaunch already under way was not reported"
  assert_not_contains "$out" "started relaunching" "a second background relaunch was started"
  [ ! -s "$log" ] || fail "a task whose relaunch was under way was relaunched again: $(cat "$log")"
  pass "crew working directory: a relaunch already under way is reported, never started twice"
}

test_crew_cwd_elsewhere_is_reported_not_relaunched() {
  local rec case_dir home proj wt fakebin out id=cwd-elsewhere-task log tree root agent

  rec=$(make_crew_cwd_case crew-cwd-elsewhere)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  mkdir -p "$case_dir/elsewhere"
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$case_dir/elsewhere")
  read -r root agent <<EOF
$tree
EOF

  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log")
  stop_crew_cwd_tree "$root" "$agent"
  assert_contains "$out" "CREW_CWD: task $id's agent is running in $case_dir/elsewhere, not its recorded local copy $wt; relaunch it into that copy with FM_HOME=$home bin/fm-control.sh $id relaunch --note" \
    "an agent outside both its copy and the primary checkout was not reported"
  [ ! -s "$log" ] || fail "an agent in an unexpected directory was relaunched automatically: $(cat "$log")"
  pass "crew working directory: an agent anywhere else is reported for relaunch, never moved automatically"
}

test_crew_cwd_free_slot_is_reclaimed() {
  local rec case_dir home proj wt fakebin out id=cwd-slot-task log tree root agent holders tries

  rec=$(make_crew_cwd_case crew-cwd-slot)
  IFS='|' read -r case_dir home proj wt fakebin <<EOF
$rec
EOF
  write_crew_cwd_meta "$home" "$id" "$wt" "$proj"
  log="$case_dir/control.log"; : > "$log"
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$wt")
  read -r root agent <<EOF
$tree
EOF
  # shellcheck source=/dev/null
  . "$case_dir/procs-in.sh"

  # A Treehouse that cannot see the agent reads the slot free until another
  # process works inside it.
  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" \
    FM_FAKE_TREEHOUSE_SLOT_STATUS=count FM_TEST_AGENT_PID="$agent")
  holders=$(crew_cwd_procs_in "$wt" "$agent")
  assert_contains "$out" "BOOTSTRAP_INFO: task $id's local copy $wt read free to Treehouse while its agent works there; re-claimed it" \
    "a correctly placed worker's free slot was not re-claimed"
  assert_not_contains "$out" SLOT_RECONCILE "a re-claimed slot was still reported free"
  assert_not_contains "$out" CREW_CWD "a correctly placed worker was reported misplaced"
  [ -n "$holders" ] || fail "no process holds the re-claimed slot"
  [ ! -s "$log" ] || fail "re-claiming a slot relaunched the worker: $(cat "$log")"
  # shellcheck disable=SC2086 # one pid per word.
  kill $holders 2>/dev/null || true

  # A Treehouse that a held process does not move either keeps reporting the
  # slot free, and the useless holder is stopped rather than left behind.
  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" \
    FM_FAKE_TREEHOUSE_SLOT_STATUS=available)
  assert_not_contains "$out" "re-claimed" "a hold Treehouse ignored was reported as a re-claim"
  assert_contains "$out" "SLOT_RECONCILE: task $id's local copy $wt reads free" \
    "the free slot fell out of the drift report after a failed re-claim"
  tries=0
  holders=$(crew_cwd_procs_in "$wt" "$agent")
  while [ -n "$holders" ] && [ "$tries" -lt 30 ]; do
    sleep 0.1
    holders=$(crew_cwd_procs_in "$wt" "$agent")
    tries=$((tries + 1))
  done
  stop_crew_cwd_tree "$root" "$agent"
  if [ -n "$holders" ]; then
    # shellcheck disable=SC2086 # one pid per word.
    kill $holders 2>/dev/null || true
    fail "a hold that changed nothing was left running in the copy: $holders"
  fi

  # A read-only session never takes a claim.
  tree=$(start_crew_cwd_tree "$case_dir" "$proj" "$wt")
  read -r root agent <<EOF
$tree
EOF
  out=$(run_crew_cwd_bootstrap "$home" "$fakebin" "$id" "$root" "$log" \
    FM_FAKE_TREEHOUSE_SLOT_STATUS=count FM_TEST_AGENT_PID="$agent" FM_BOOTSTRAP_DETECT_ONLY=1)
  holders=$(crew_cwd_procs_in "$wt" "$agent")
  stop_crew_cwd_tree "$root" "$agent"
  if [ -n "$holders" ]; then
    # shellcheck disable=SC2086 # one pid per word.
    kill $holders 2>/dev/null || true
    fail "a read-only session re-claimed a slot"
  fi
  assert_contains "$out" "SLOT_RECONCILE: task $id's local copy $wt reads free" \
    "a read-only session did not report the free slot"
  pass "crew working directory: a correctly placed worker's free slot is re-claimed, and only when Treehouse then reads it taken"
}

test_bootstrap_reporting
test_recorded_slot_that_reads_free_is_reported
test_no_mistakes_target_readiness() {
  local home fakebin out support status
  home="$TMP_ROOT/nm-target-readiness/home"
  mkdir -p "$home/config"
  printf 'manual\n' > "$home/config/backlog-backend"
  fakebin=$(make_fake_toolchain "$TMP_ROOT/nm-target-readiness")
  for support in 0 1; do
    for status in 0 1; do
      out=$(PATH="$fakebin:$BASE_PATH" FM_HOME="$home" FM_ROOT_OVERRIDE="$home" \
        FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=off FM_FAKE_TREEHOUSE_LEASE_HELP=1 \
        FM_FAKE_NO_MISTAKES_VERSION='no-mistakes version v1.58.1-lila-target-branch-c02ebab' \
        FM_FAKE_NM_TARGET_SUPPORT="$support" FM_FAKE_NM_HELP_STATUS="$status" "$ROOT/bin/fm-bootstrap.sh")
      if [ "$support:$status" = 1:0 ]; then
        [ -z "$out" ] || fail "target-aware fork should be ready: $out"
      else
        [ "$out" = 'MISSING_MANUAL: no-mistakes (instructions: https://github.com/Lila-Games-Github/no-mistakes)' ] \
          || fail "unsupported or failed help probe was accepted: $out"
        assert_contains "$out" 'Lila-Games-Github/no-mistakes' "missing diagnostic must preserve fork"
        assert_not_contains "$out" 'kunchenguid/no-mistakes' "bootstrap must not suggest upstream install"
      fi
    done
  done
  pass "bootstrap requires a successful target-branch capability probe"
}


test_recorded_slot_is_identified_through_a_path_alias
test_recorded_slot_with_foreign_lease_is_reported
test_secondmate_home_with_foreign_lease_is_reported
test_slot_drift_survives_a_grep_without_bre_alternation
test_crew_cwd_inside_recorded_copy_is_silent
test_crew_cwd_in_primary_checkout_is_relaunched
test_crew_cwd_failed_relaunch_of_a_moved_agent_queues_no_failure
test_crew_cwd_worker_skips_an_agent_already_back_in_its_copy
test_crew_cwd_relaunch_under_way_is_not_repeated
test_crew_cwd_elsewhere_is_reported_not_relaunched
test_crew_cwd_free_slot_is_reclaimed

test_no_mistakes_target_readiness
test_no_mistakes_min_version
test_gh_axi_min_version
test_lavish_axi_min_version
test_tasks_axi_min_version
test_quota_axi_min_version
test_git_is_required_with_supported_install_instruction
test_python3_is_required_for_routing_ledger
test_orca_backend_gates_orca_tool_only_when_selected
test_session_provider_backends_do_not_require_tmux
test_session_provider_backends_gate_own_cli_not_tmux
test_herdr_install_requires_manual_action
test_no_mistakes_install_requires_manual_fork_build
test_cmux_bundled_cli_satisfies_dependency
test_unknown_backend_reports_invalid_configuration
test_json_backends_require_jq_not_tmux
test_treehouse_lease_check_follows_resolved_backend
test_fleet_sync_timeout_scales_with_origin_backed_project_count
test_fleet_sync_timeout_floor_preserves_small_fleets
test_fleet_sync_timeout_explicit_override_wins
test_fleet_sync_timeout_empty_override_uses_default
test_fleet_sync_timeout_is_computed_before_launch
test_routine_bootstrap_confirmations_are_silent
test_routine_bootstrap_contract_runs_under_system_bash
test_network_phase_partitions_the_run
test_network_sweeps_recheck_lock_ownership
test_network_phases_record_per_step_elapsed_times
test_tasks_axi_verdict_handoff_is_consumed_once
test_crew_dispatch_active_rules_are_verbose_bootstrap_info
test_crew_dispatch_validation
