#!/usr/bin/env bash
# Resolve and steer by a PR URL through the real commands in isolated homes.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-pr-owner)
home="$tmp/home"
mkdir -p "$home/state" "$tmp/fakebin"
url=https://github.com/example/repo/pull/411
owner="$ROOT/bin/fm-pr-owner.sh"
send="$ROOT/bin/fm-send.sh"
export FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_ROOT_OVERRIDE="$home"
export FM_SEND_PROOF_WAIT_SECS=0 FM_SEND_SETTLE=0
export FM_TMUX_LOG="$tmp/tmux.log" FM_PLAYBOT_LANES_TOOL="$tmp/lane.mjs" FM_LANE_LOG="$tmp/lane.log"
export PATH="$tmp/fakebin:$PATH"

cat >"$tmp/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$1" in
send-keys) printf '%s\n' "$*" >>"$FM_TMUX_LOG" ;;
display-message) printf '%%1\n' ;;
capture-pane) printf '╭────╮\n│    │\n╰────╯\n' ;;
esac
SH
chmod +x "$tmp/fakebin/tmux"
cat >"$tmp/lane.mjs" <<'JS'
import fs from 'node:fs';
fs.appendFileSync(process.env.FM_LANE_LOG, fs.readFileSync(0, 'utf8') + '\n');
console.log(JSON.stringify({structuredContent:{delivery:{state:'delivered'}}}));
JS

reject() { # <expected-error> <command...>
  local wanted=$1; shift
  "$@" >"$tmp/out" 2>"$tmp/err" && fail "accepted $wanted"
  grep -qiF "$wanted" "$tmp/err" || fail "missing '$wanted' refusal: $(cat "$tmp/err")"
}

reject 'no local task' "$owner" "$url"
reject 'no local task' "$send" "$url" hello
fm_write_meta "$home/state/t1.meta" 'kind=ship' 'window=sess:fm-t1' "pr=$url"
[ "$("$owner" "$url")" = t1 ] || fail 'one owner did not resolve'
"$send" "$url" 'ordinary steer' >"$tmp/out" 2>"$tmp/err"
[ "$?" -eq 3 ] || fail "ordinary steer did not queue: $(cat "$tmp/err")"
grep -qF 'ordinary steer' "$home/state/t1.inbox/001.msg" || fail 'ordinary steer missing from inbox'
pass 'PR owner: one owner resolves and ordinary fm-send records a real inbox dispatch'

fm_write_meta "$home/state/t2.meta" 'kind=ship' "pr=$url"
reject 'ambiguous' "$owner" "$url"
reject 'ambiguous' "$send" "$url" duplicate
rm "$home/state/t2.meta"
reject 'non-canonical' "$owner" "$url/"
reject 'non-canonical' "$send" "$url/" wrong
reject 'changed' "$owner" "$url" t2
printf 'pr=%s\n' "$url" >>"$home/state/t1.meta"
reject 'unsafe' "$owner" "$url"
fm_write_meta "$home/state/t1.meta" 'kind=ship' 'window=sess:fm-t1' "pr=$url"
pass 'PR owner: missing, duplicate, non-canonical and stale selections refuse'

mv "$home/state/t1.meta" "$home/state/real.meta"
ln -s real.meta "$home/state/t1.meta"
reject 'unsafe' "$owner" "$url"
rm "$home/state/t1.meta" "$home/state/real.meta"
fm_write_meta "$home/state/bad+id.meta" "pr=$url"
reject 'unsafe' "$owner" "$url"
rm "$home/state/bad+id.meta"
pass 'PR owner: symlinked metadata and invalid task IDs refuse'

fm_write_meta "$home/state/lane1.meta" 'kind=lane' 'playbot_project=project' \
  'playbot_thread=thread' "pr=$url"
[ "$("$owner" "$url")" = lane1 ] || fail 'lane did not resolve'
"$send" "$url" 'lane steer' >"$tmp/out" 2>"$tmp/err" || fail "lane send failed: $(cat "$tmp/err")"
grep -qF 'lane steer' "$tmp/lane.log" || fail 'lane transport did not receive message'
reject 'plain text' "$send" "$url" --key Enter
reject 'plain text' "$send" "$url" /command
reject 'nonempty' "$send" "$url" '   '
pass 'PR owner: URL steer reaches a lane through Playbot; typed control refuses'
