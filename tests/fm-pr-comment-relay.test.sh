#!/usr/bin/env bash
# tests/fm-pr-comment-relay.test.sh - new PR comments reach the worker without a supervisor turn.
#
# Drives the real bin/fm-pr-comment-relay.py with a stand-in `gh api` and the
# real bin/fm-send.sh (shell inbox and Playbot lane planes), and pins:
#   1. A new human comment, review and inline comment on a registered PR each
#      reach the task once, naming URL, author, file and line, and a repeat
#      sweep sends nothing more.
#   2. Bot, empty-review, worker-reply-marker and this home's own posted review
#      bodies are skipped.
#   3. The cursor survives a restart: a later process sends only what is new,
#      and a PR first seen without a cursor is baselined, not replayed.
#   4. A merged PR stops relaying and is never read again; a torn-down task's
#      cursor is removed.
#   5. Known-bad input is rejected: a non-GitHub pr= is never read, and a
#      doctored cursor is refused with one wake per failure episode.
#   6. A failed delivery is retried next sweep and surfaced as one wake.
#   7. A lane task receives the comment through its lane chat.
#   8. fm-pr-check.sh registration writes the cursor so the first comment after
#      registration is relayed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_test_require_node "fm-pr-comment-relay"

RELAY="$ROOT/bin/fm-pr-comment-relay.py"
TMP_ROOT=$(fm_test_tmproot fm-pr-comment-relay)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
URL=https://github.com/acme/widget/pull/7

FAKE_TOOL="$TMP_ROOT/fake-lanes.mjs"
cat >"$FAKE_TOOL" <<'JS'
import fs from "node:fs";
const input = fs.readFileSync(0, "utf8");
fs.appendFileSync(process.env.FAKE_LANES_LOG, JSON.stringify(JSON.parse(input)) + "\n");
const value = { thread: {}, delivery: { state: "delivered" } };
console.log(JSON.stringify({ content: [{ type: "text", text: JSON.stringify(value) }], structuredContent: value }));
JS

setup_case() { # <name> -> case dir with shell task t1 recording $URL and an empty forge
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fakebin" "$dir/forge"
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude" "pr=$URL"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$dir/fakebin/tmux"
  # gh api [--paginate] <path>: serves forge/<path with / and ? as _>.json and logs each call.
  cat >"$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
[ "$1" = api ] || exit 9
shift
[ "$1" != --paginate ] || shift
printf '%s\n' "$1" >>"$FAKE_GH_LOG"
[ -z "${FAKE_GH_EXIT:-}" ] || { echo "gh: simulated outage" >&2; exit "$FAKE_GH_EXIT"; }
key=$(printf '%s' "${1%%\?*}" | tr '/' '_')
if [ -f "$FAKE_FORGE/$key.json" ]; then cat "$FAKE_FORGE/$key.json"; else printf '[]\n'; fi
SH
  chmod +x "$dir/fakebin/tmux" "$dir/fakebin/gh"
  [ -z "${FM_STOCK_BASH_BIN:-}" ] || ln -s "$FM_STOCK_BASH_BIN" "$dir/fakebin/bash"
  pr_state "$dir" open
  : >"$dir/gh.log"
  : >"$dir/lanes.log"
  printf '%s\n' "$dir"
}

pr_state() { # <case-dir> <open|merged|closed>
  case "$2" in
    open) printf '{"state":"open","merged":false}\n' ;;
    merged) printf '{"state":"closed","merged":true,"merged_at":"2026-12-15T00:00:00Z"}\n' ;;
    closed) printf '{"state":"closed","merged":false}\n' ;;
  esac >"$1/forge/repos_acme_widget_pulls_7.json"
}

forge() { # <case-dir> <comments|reviews|inline> <json-array>
  local name
  case "$2" in
    comments) name=repos_acme_widget_issues_7_comments ;;
    reviews) name=repos_acme_widget_pulls_7_reviews ;;
    inline) name=repos_acme_widget_pulls_7_comments ;;
  esac
  printf '%s\n' "$3" >"$1/forge/$name.json"
}

human() { # <id> <body> -> one human comment row
  printf '{"id":%s,"user":{"login":"owner","type":"User"},"body":"%s","html_url":"https://github.com/acme/widget/pull/7#c%s"}' "$1" "$2" "$1"
}

run_relay() { # <case-dir> <args...> [env via RELAY_ENV array]
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    FM_DATA_OVERRIDE="$dir/home/data" FAKE_FORGE="$dir/forge" FAKE_GH_LOG="$dir/gh.log" \
    FM_PLAYBOT_LANES_TOOL="$FAKE_TOOL" FAKE_LANES_LOG="$dir/lanes.log" FM_SEND_SETTLE=0 \
    "${RELAY_ENV[@]}" python3 "$RELAY" "$@" >"$dir/out" 2>"$dir/err"
}
RELAY_ENV=()

register() { run_relay "$1" register t1 "$URL"; }

records() { # <case-dir> <task>
  find "$1/home/state/$2.inbox" -name '*.msg' -type f 2>/dev/null | wc -l | tr -d ' '
}

all_bodies() { # <case-dir> <task>
  local f
  for f in "$1/home/state/$2.inbox"/*.msg; do
    [ -f "$f" ] || continue
    bash -c '. "$1" && fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$f"
    printf '\n----\n'
  done
}

wakes() { # <case-dir>: count of pr-comment-relay wake rows
  if [ -f "$1/home/state/.wake-queue" ]; then
    grep -c 'pr-comment-relay' "$1/home/state/.wake-queue" || true
  else
    echo 0
  fi
}

test_new_items_delivered_once() {
  local dir bodies
  dir=$(setup_case once)
  register "$dir" || fail "register failed: $(cat "$dir/err")"
  forge "$dir" comments "[$(human 101 'Please rename the helper')]"
  forge "$dir" reviews '[{"id":202,"user":{"login":"owner","type":"User"},"state":"CHANGES_REQUESTED","body":"Two problems below"}]'
  forge "$dir" inline '[{"id":303,"user":{"login":"owner","type":"User"},"path":"src/a.py","line":12,"body":"Off by one here"}]'
  run_relay "$dir" sweep || fail "sweep failed: $(cat "$dir/err")"
  assert_equals 3 "$(records "$dir" t1)" "each new human item should reach the task once"
  bodies=$(all_bodies "$dir" t1)
  assert_contains "$bodies" "$URL" "the relayed text should name the PR URL"
  assert_contains "$bodies" "by owner" "the relayed text should name the author"
  assert_contains "$bodies" "File: src/a.py line 12" "an inline comment should name its file and line"
  assert_contains "$bodies" "Off by one here" "the relayed text should carry the comment body"
  assert_contains "$bodies" "Act on this now" "the worker should be told to act now"
  assert_contains "$bodies" "<!-- firstmate-pr-reply -->" "the worker should be told the reply marker"
  run_relay "$dir" sweep
  assert_equals 3 "$(records "$dir" t1)" "a repeat sweep must not resend anything"
  assert_equals 0 "$(wakes "$dir")" "successful relays must not wake the supervisor"
  pass "fm-pr-comment-relay: new comment, review and inline comment each reach the worker once"
}

test_bot_and_own_items_skipped() {
  local dir bodies
  dir=$(setup_case skips)
  register "$dir"
  mkdir -p "$dir/home/data/review-task"
  printf 'Review of the branch:\n\n  blocking problem   here\n' >"$dir/home/data/review-task/pr-7-post.md"
  printf '[{"path":"a.py","line":3,"body":"Own inline note"}]\n' >"$dir/home/data/review-task/pr-7-inline.json"
  mkdir -p "$dir/home/data/rereview-task"
  printf 'Review at head 0123456789abcdef: minor problems only.\n\n1. The queue re-ranks every frame; cache the order.\n' \
    >"$dir/home/data/rereview-task/pr-7-post.md"
  forge "$dir" comments "[{\"id\":1,\"user\":{\"login\":\"ci-helper[bot]\",\"type\":\"Bot\"},\"body\":\"coverage 90%\"},
    {\"id\":2,\"user\":{\"login\":\"owner\",\"type\":\"User\"},\"body\":\"Fixed in abc.\\n<!-- firstmate-pr-reply -->\"},
    $(human 3 'Real owner ask')]"
  forge "$dir" reviews '[{"id":4,"user":{"login":"owner","type":"User"},"state":"COMMENTED","body":"Review of the branch: blocking problem here"},
    {"id":5,"user":{"login":"owner","type":"User"},"state":"COMMENTED","body":""},
    {"id":6,"user":{"login":"owner","type":"User"},"state":"PENDING","body":"draft"},
    {"id":8,"user":{"login":"owner","type":"User"},"state":"COMMENTED","body":"Review at head 0123456: MINOR\n\n1. The queue re-ranks every frame;   cache the order."}]'
  forge "$dir" inline '[{"id":7,"user":{"login":"owner","type":"User"},"path":"a.py","line":3,"body":"Own inline note"}]'
  run_relay "$dir" sweep || fail "sweep failed: $(cat "$dir/err")"
  assert_equals 1 "$(records "$dir" t1)" "only the human, non-own item should be relayed"
  bodies=$(all_bodies "$dir" t1)
  assert_contains "$bodies" "Real owner ask" "the human owner comment should be relayed"
  pass "fm-pr-comment-relay: bot, worker-reply, own-review, empty and pending items are skipped"
}

test_cursor_survives_restart_and_baseline() {
  local dir
  dir=$(setup_case restart)
  forge "$dir" comments "[$(human 11 'Old thread before the relay existed')]"
  run_relay "$dir" sweep || fail "sweep failed: $(cat "$dir/err")"
  assert_equals 0 "$(records "$dir" t1)" "a PR first seen without a cursor must be baselined, not replayed"
  assert_present "$dir/home/state/t1.pr-comment-relay" "the baseline should persist a cursor"
  forge "$dir" comments "[$(human 11 'Old thread before the relay existed'),$(human 12 'Fresh ask')]"
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "a new process should send only the comment newer than the cursor"
  assert_contains "$(all_bodies "$dir" t1)" "Fresh ask" "the new comment should be the one relayed"
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "a further restart must not resend"
  pass "fm-pr-comment-relay: the cursor survives restarts and a first sight is baselined"
}

test_merged_pr_stops_relaying() {
  local dir calls
  dir=$(setup_case merged)
  register "$dir"
  forge "$dir" comments "[$(human 21 'Last word before merge')]"
  pr_state "$dir" merged
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "a comment found on the final read is still relayed"
  forge "$dir" comments "[$(human 21 'Last word before merge'),$(human 22 'After merge')]"
  : >"$dir/gh.log"
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "a merged PR must stop relaying"
  calls=$(wc -l <"$dir/gh.log" | tr -d ' ')
  assert_equals 0 "$calls" "a merged PR must never be read again"
  rm -f "$dir/home/state/t1.meta"
  run_relay "$dir" sweep
  assert_absent "$dir/home/state/t1.pr-comment-relay" "a torn-down task's cursor should be removed"
  pass "fm-pr-comment-relay: a merged PR stops relaying and a torn-down task's cursor is removed"
}

test_known_bad_inputs_rejected() {
  local dir
  dir=$(setup_case bad)
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "pr=https://evil.example/acme/widget/pull/7"
  forge "$dir" comments "[$(human 31 'Should never be read')]"
  run_relay "$dir" sweep
  assert_equals 0 "$(wc -l <"$dir/gh.log" | tr -d ' ')" "a non-GitHub pr= must never be read from a forge"
  assert_equals 0 "$(records "$dir" t1)" "a non-GitHub pr= must never relay"
  run_relay "$dir" sweep --dry-run
  assert_contains "$(cat "$dir/out")" '"rejected": "not a canonical GitHub PR URL"' "the dry run should report the rejection"

  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "pr=$URL"
  printf '{"schema":"fm-pr-comment-relay.v1","task":"other","url":"%s","seen":[],"final":null}\n' "$URL" \
    >"$dir/home/state/t1.pr-comment-relay"
  run_relay "$dir" sweep
  assert_equals 0 "$(records "$dir" t1)" "a doctored cursor must be refused, not trusted or replaced"
  assert_equals 1 "$(wakes "$dir")" "a refused cursor should wake the supervisor once"
  run_relay "$dir" sweep
  assert_equals 1 "$(wakes "$dir")" "the same failure episode must not wake again"
  register "$dir" && fail "register must refuse a doctored cursor"
  rm -f "$dir/home/state/t1.pr-comment-relay"
  register "$dir" || fail "register failed: $(cat "$dir/err")"
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "after repair the pending comment should be relayed"
  assert_absent "$dir/home/state/.pr-comment-relay-failed" "a clean sweep should close the failure episode"
  pass "fm-pr-comment-relay: a non-GitHub pr= and a doctored cursor are rejected with one wake"
}

test_failed_delivery_retried_with_one_wake() {
  local dir
  dir=$(setup_case retry)
  register "$dir"
  forge "$dir" comments "[$(human 41 'Needs a retry')]"
  printf '#!/usr/bin/env bash\necho "endpoint gone" >&2\nexit 1\n' >"$dir/fakebin/failsend"
  chmod +x "$dir/fakebin/failsend"
  RELAY_ENV=(FM_PR_COMMENT_RELAY_SEND_BIN="$dir/fakebin/failsend")
  run_relay "$dir" sweep
  run_relay "$dir" sweep
  RELAY_ENV=()
  assert_equals 1 "$(wakes "$dir")" "a failing delivery should wake exactly once per episode"
  assert_contains "$(cat "$dir/home/state/.wake-queue")" "comment-41" "the wake should name the undelivered item"
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "the item should be delivered on the next working sweep"
  pass "fm-pr-comment-relay: a failed delivery is retried and surfaced as one wake"
}

test_lane_delivery() {
  local dir
  dir=$(setup_case lane)
  rm -f "$dir/home/state/t1.meta"
  fm_write_meta "$dir/home/state/lane1.meta" "kind=lane" "playbot_project=project_abc" \
    "playbot_workspace=ws_123" "playbot_thread=chat-lane-1" "mode=direct-PR" "pr=$URL"
  run_relay "$dir" register lane1 "$URL" || fail "register failed: $(cat "$dir/err")"
  forge "$dir" comments "[$(human 51 'Lane ask')]"
  run_relay "$dir" sweep || fail "sweep failed: $(cat "$dir/err")"
  assert_equals 1 "$(wc -l <"$dir/lanes.log" | tr -d ' ')" "the lane chat should receive the comment once"
  assert_contains "$(cat "$dir/lanes.log")" "Lane ask" "the lane message should carry the comment"
  run_relay "$dir" sweep
  assert_equals 1 "$(wc -l <"$dir/lanes.log" | tr -d ' ')" "a repeat sweep must not resend into the lane"
  pass "fm-pr-comment-relay: a lane task receives relayed comments in its chat"
}

test_pr_check_registers_cursor() {
  local dir
  dir=$(setup_case prcheck)
  rm -f "$dir/home/state/t1.meta"
  fm_write_meta "$dir/home/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude"
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    "$ROOT/bin/fm-pr-check.sh" t1 "$URL" >"$dir/out" 2>"$dir/err" || fail "fm-pr-check failed: $(cat "$dir/err")"
  assert_present "$dir/home/state/t1.pr-comment-relay" "registering a PR should write its relay cursor"
  forge "$dir" comments "[$(human 61 'First comment after registration')]"
  run_relay "$dir" sweep
  assert_equals 1 "$(records "$dir" t1)" "the first comment after registration should be relayed"
  pass "fm-pr-comment-relay: PR registration arms the relay for every later comment"
}

test_new_items_delivered_once
test_bot_and_own_items_skipped
test_cursor_survives_restart_and_baseline
test_merged_pr_stops_relaying
test_known_bad_inputs_rejected
test_failed_delivery_retried_with_one_wake
test_lane_delivery
test_pr_check_registers_cursor
