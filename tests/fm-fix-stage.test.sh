#!/usr/bin/env bash
# Exercise fm-fix-stage.py, fm-fix-stage.sh, fm-pr-check.sh, fm-pr-merge.sh,
# fm-merge-outcome-lib.sh and the real watcher/board consumer paths.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-fix-stage)
STAGE="$ROOT/bin/fm-fix-stage.py"
fm_git_identity fmtest fmtest@example.invalid
make_case() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/wt" "$home/fakebin"
  git -C "$home/wt" init -q
  git -C "$home/wt" checkout -qb fix
  printf 'initial\n' > "$home/wt/source"
  git -C "$home/wt" add source
  git -C "$home/wt" commit -qm initial
  printf 'worktree=%s\nspawn_gen=test-generation\n' "$home/wt" > "$home/state/fix.meta"
  printf 'approved the captures\n' > "$home/decision"
  printf 'PR body\n' > "$home/body"
  printf '%s\n' "$home"
}
call() { FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$STAGE" "$@"; }
reject() {
  if "$@" > "$home/rejected.log" 2>&1; then fail "unexpected acceptance: $*"; fi
}
start() { call start fix --repo test/project; }
capture() { call capture fix capture.html -- sh -c 'printf "<html>actual producer output</html>\n" > capture.html'; }
approve() { call approve fix --decision-file "$home/decision"; }
pr_receipt() { call record-pr fix https://github.com/test/project/pull/7 "$(git -C "$home/wt" rev-parse HEAD)"; }

home=$(make_case order)
start
reject approve
reject call guard-pr fix https://github.com/test/project/pull/7
reject call guard-merge fix https://github.com/test/project/pull/7
reject call merged fix https://github.com/test/project/pull/7
reject call pr fix --base main --title fix --body-file "$home/body"
assert_contains "$(cat "$home/rejected.log")" 'requires approval' 'PR create refuses before contacting forge'
capture
approve
reject call record-pr fix https://github.com/other/project/pull/7 "$(git -C "$home/wt" rev-parse HEAD)"
reject call record-pr fix https://github.com/test/project/pull/7 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
pr_receipt
call guard-merge fix https://github.com/test/project/pull/7
call merged fix https://github.com/test/project/pull/7
call merged fix https://github.com/test/project/pull/7
assert_equals '{"records": 1, "events": 5}' "$(call validate)" 'one journal and exactly five ordered events'
pass 'stage order and fix/head/repository evidence refuse invalid boundaries'

home=$(make_case retries)
start
capture
before=$(cat "$home/state/fix.stage")
capture
assert_equals "$before" "$(cat "$home/state/fix.stage")" 'capture retry preserves age and evidence'
approve & a=$!
approve & b=$!
wait "$a"
wait "$b"
assert_equals 3 "$(jq '.events | length' "$home/state/fix.stage")" 'concurrent approval records once'
printf 'a different answer\n' > "$home/decision"
reject approve
printf 'drift\n' >> "$home/wt/capture.html"
reject pr_receipt
call rebuild fix
assert_equals building "$(jq -r .stage "$home/state/fix.stage")" 'explicit rebuild clears approval'
assert_equals '{}' "$(jq -c .evidence "$home/state/fix.stage")" 'rebuild clears obsolete evidence'
pass 'atomic concurrent retries keep evidence and stage deadlines; explicit rebuild invalidates approval'

home=$(make_case failures)
start
reject call capture fix capture.html -- false
assert_equals building "$(jq -r .stage "$home/state/fix.stage")" 'producer failure does not advance'
capture
approve
printf 'change\n' >> "$home/wt/source"
reject pr_receipt
assert_equals approved "$(jq -r .stage "$home/state/fix.stage")" 'dirty HEAD cannot publish PR receipt'
pass 'failed capture and changed source do not advance stages'

home=$(make_case boundaries)
start
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
reject "$ROOT/bin/fm-pr-check.sh" fix https://github.com/test/project/pull/7
assert_no_grep 'pr=' "$home/state/fix.meta" 'PR registration refuses before metadata mutation'
reject "$ROOT/bin/fm-pr-merge.sh" fix https://github.com/test/project/pull/7
assert_contains "$(cat "$home/rejected.log")" 'requires approval' 'merge boundary reports missing approval'
call guard-pr legacy https://github.com/test/project/pull/7
call merged legacy https://github.com/test/project/pull/7
pass 'actual PR registration and merge entrypoints refuse early steps; unenrolled calls are no-ops'

home=$(make_case partial-pr)
start
capture
approve
cat > "$home/fakebin/gh-axi" <<'MOCK'
#!/usr/bin/env python3
import base64
import json
import os
from pathlib import Path
import sys
home = Path(os.environ["FM_HOME"])
pr = dict(url="https://github.com/test/project/pull/7", base="main", branch="fix", state="open", head=os.environ["FIX_HEAD"], repo="test/project", head_repo="test/project")
args = sys.argv[1:]
if args[:2] == ["pr", "create"]:
    with (home / "creates").open("a") as stream:
        stream.write("create\n")
    (home / "created").touch()
    print('created:\n  number: 7\n  url: "https://github.com/test/project/pull/7"')
elif args[0] == "api":
    assert "--jq" in args and args[-1].endswith("|tojson|@base64")
    if args[1].endswith("/7"):
        if (home / "fail-view").exists():
            sys.exit(1)
        value = pr
    else:
        assert "head=test%3Afix" in args[1] and "base=main" in args[1]
        value = [pr] if (home / "created").exists() else []
    encoded = base64.b64encode(json.dumps(value).encode()).decode()
    truncated = "true" if (home / "truncated").exists() else "false"
    print(f"api_response:\n  body: {encoded}\n  truncated: {truncated}")
else:
    sys.exit(2)
MOCK
chmod +x "$home/fakebin/gh-axi"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FIX_HEAD
FIX_HEAD=$(git -C "$home/wt" rev-parse HEAD)
touch "$home/fail-view"
PATH="$home/fakebin:$PATH" reject call pr fix --base main --title fix --body-file "$home/body"
assert_equals approved "$(jq -r .stage "$home/state/fix.stage")" 'partial PR success stays pending reconciliation'
rm "$home/fail-view"
PATH="$home/fakebin:$PATH" call pr fix --base main --title fix --body-file "$home/body" >/dev/null & a=$!
PATH="$home/fakebin:$PATH" call pr fix --base main --title fix --body-file "$home/body" >/dev/null & b=$!
wait "$a"
wait "$b"
touch "$home/truncated"
PATH="$home/fakebin:$PATH" reject call pr fix --base main --title fix --body-file "$home/body"
rm "$home/truncated"
reject call guard-merge fix https://github.com/test/project/pull/7 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
assert_equals 1 "$(wc -l < "$home/creates" | tr -d ' ')" 'partial creation retry never creates a second PR'
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '
  . "$1/bin/fm-pr-lib.sh"
  . "$1/bin/fm-merge-outcome-lib.sh"
  fm_merge_outcome_report "$FM_HOME" "$FM_STATE_OVERRIDE" fix https://github.com/test/project/pull/7 poll
' _ "$ROOT" > "$home/outcome.log" 2>&1
assert_equals merged "$(jq -r .stage "$home/state/fix.stage")" 'confirmed merge publication updates stage'
assert_grep 'merge landed' "$home/state/.wake-queue" 'confirmed merge still delivers original wake'
forge_fixture="$home/fakebin/gh-axi"
home=$(make_case successful-pr)
start
capture
approve
cp "$forge_fixture" "$home/fakebin/gh-axi"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
FIX_HEAD=$(git -C "$home/wt" rev-parse HEAD)
created_url=$(PATH="$home/fakebin:$PATH" call pr fix --base main --title fix --body-file "$home/body")
assert_equals https://github.com/test/project/pull/7 "$created_url" 'successful first creation decodes the actual quoted URL'
assert_equals pr_open "$(jq -r .stage "$home/state/fix.stage")" 'successful first creation records PR without recovery'
pass 'partial forge success reconciles without duplicate creation; shared merge owner records receipt'

home=$(make_case merge-drift)
start
capture
approve
pr_receipt
cat > "$home/fakebin/gh" <<'MOCK'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FM_HOME/forge.log"
case "$*" in
  *statusCheckRollup*)
    printf '{"state":"OPEN","isDraft":false,"mergeable":"MERGEABLE","mergeStateStatus":"CLEAN","headRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","baseRefName":"main","statusCheckRollup":[]}'
    ;;
  *headRefOid*) printf '%s\n' "$FIX_HEAD" ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$home/fakebin/gh"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
FIX_HEAD=$(git -C "$home/wt" rev-parse HEAD)
PATH="$home/fakebin:$PATH" reject "$ROOT/bin/fm-pr-merge.sh" fix https://github.com/test/project/pull/7
assert_contains "$(cat "$home/rejected.log")" 'forge head differs from approved head' 'live merge gate compares approval to current forge head'
assert_no_grep '^pr merge ' "$home/forge.log" 'head drift refuses before forge merge side effect'
pass 'actual merge boundary rejects a live head change after PR registration'

home=$(make_case busy-stale)
call start fix --repo test/project --stale-after 1
sleep 1
call capture fix capture.html -- sh -c 'touch producing; while [ ! -f release ]; do sleep 0.1; done; printf proof > capture.html' & producer=$!
for _try in $(seq 1 150); do
  [ ! -f "$home/wt/producing" ] || break
  sleep 0.1
done
[ -f "$home/wt/producing" ] || fail 'capture producer never acquired its journal'
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state"
python3 - "$ROOT/bin/fm-fix-stage.sh" <<'PY'
import subprocess
import sys
for attempt in range(2):
    subprocess.run([sys.argv[1], "scan"], check=True, timeout=5)
PY
assert_equals 1 "$(wc -l < "$home/state/.wake-queue" | tr -d ' ')" 'busy producer leaves one durable stale wake'
touch "$home/wt/release"
wait "$producer"
assert_equals captures_ready "$(jq -r .stage "$home/state/fix.stage")" 'producer completes after concurrent stale scans'
pass 'stale scanning neither blocks an active producer nor duplicates its queued alarm'

home=$(make_case stale)
call start fix --repo test/project --stale-after 1
# Cross a real persisted deadline; retries must not reset it.
sleep 1
start
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-fix-stage.sh" scan
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-fix-stage.sh" scan
assert_equals 1 "$(wc -l < "$home/state/.wake-queue" | tr -d ' ')" 'stale stage queues once across scans'
FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_POLL=1 FM_HEARTBEAT=999999 \
  "$ROOT/bin/fm-watch.sh" > "$home/watch.log" 2>&1 & watcher=$!
for _try in $(seq 1 150); do
  if ! kill -0 "$watcher" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$watcher" 2>/dev/null; then kill "$watcher"; fail 'watcher did not surface queued stage'; fi
wait "$watcher"
assert_grep 'fix stage stale' "$home/watch.log" 'real watcher surfaces stage independently of status events'
rm "$home/state/fix.meta"
FM_STATE_OVERRIDE="$home/state" bash -c '
  . "$1/bin/fm-supervision-lib.sh"
  fm_supervision_needed "$FM_STATE_OVERRIDE"
' _ "$ROOT" || fail 'unfinished journal lost supervision after metadata retirement'
pass 'stale-stage deadline survives retries; durable queue is deduplicated and watcher delivers it'

# A deliberately corrupt authoritative record must fail every reader.
cp "$home/state/fix.stage" "$home/valid.stage"
printf '{"schema":"fm-fix-stage.v1","id":"fix","stage":"approved"}\n' > "$home/state/fix.stage"
reject call validate
reject call rows
reject call stale
cp "$home/valid.stage" "$home/state/fix.stage"
pass 'known-bad journal is rejected by validator, review rows and stale scan'

printf 'worktree=%s\nspawn_gen=test-generation\n' "$home/wt" > "$home/state/fix.meta"
capture
approve
# A real rendered board consumes these stage rows even if composed rows omit fix.
# The existing board suite provides the Lavish transport fixture and renderer.
FM_STAGE_BOARD_HOME="$home" bash "$ROOT/tests/fm-bearings-board-render.test.sh" > "$home/board-test.log" 2>&1
assert_grep 'stage journal review rows' "$home/board-test.log" 'board renders authoritative stage row'
pass 'review board draws enrolled fix state and capture path from journal'
