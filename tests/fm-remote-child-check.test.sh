#!/usr/bin/env bash
# Parent heartbeat reads a fake remote home's live child records over fm-on.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TMP=$(fm_test_tmproot fm-remote-child-check)
PARENT="$TMP/parent"
REMOTE="$TMP/remote"
FAKEBIN=$(fm_fakebin "$TMP/fake")
mkdir -p "$PARENT/data" "$PARENT/state" "$REMOTE/state"
trap 'rm -rf -- "$TMP"' EXIT
cat > "$PARENT/data/secondmates.md" <<EOF
- ios - iOS work (host: fake-host; root: $ROOT; home: $REMOTE; scope: iOS; projects: alpha; added 2026-11-14)
EOF
cat > "$FAKEBIN/fake-ssh" <<'SH'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
[ "$1" = fake-host ] && [ "$2" = fm-remote-entrypoint.sh ] || exit 91
shift 3
root=$(printf '%s' "$1" | base64 -d)
home=$(printf '%s' "$2" | base64 -d)
encoded=$3
args=()
while IFS= read -r -d '' arg; do args+=("$arg"); done < <(printf '%s' "$encoded" | base64 -d)
if [ "${args[0]}" = fm-remote-child-inventory.sh ] && [ -f "$FM_FAKE_REMOTE_DOWN" ]; then exit 255; fi
if [ "${args[0]}" = fm-remote-child-inventory.sh ] && [ -f "$FM_FAKE_OLD_SCHEMA" ]; then
  FM_HOME="$home" "$root/bin/fm-remote-child-inventory.sh" | jq '.schema = "fm-remote-child-inventory.v1" | del(.queue)'
  exit
fi
if [ "${args[0]}" = fm-remote-parent-ack.sh ] && [ -f "$FM_FAKE_DROP_ACK" ]; then
  rm -f "$FM_FAKE_DROP_ACK"
  exit 255
fi
FM_HOME="$home" exec "$root/bin/${args[0]}" "${args[@]:1}"
SH
chmod +x "$FAKEBIN/fake-ssh"
check() {
  FM_HOME="$PARENT" FM_ROOT_OVERRIDE="$ROOT" FM_SSH_BIN="$FAKEBIN/fake-ssh" \
    FM_FAKE_DROP_ACK="$TMP/drop-ack" FM_FAKE_REMOTE_DOWN="$TMP/remote-down" \
    FM_FAKE_OLD_SCHEMA="$TMP/old-schema" FM_REMOTE_CHILD_STALL_SECS=60 \
    FM_SECONDMATE_WAKE_STALL_SECS=1 FM_BUSY_TURN_MAX_SECS=3 \
    FM_REMOTE_CHILD_GH_AXI_BIN="$FAKEBIN/fake-gh-axi" \
    "$ROOT/bin/fm-remote-child-check.sh" scan
}
cat > "$FAKEBIN/fake-gh-axi" <<'SH'
#!/usr/bin/env bash
printf 'summary: 1 passed, 1 failed, 2 total\n'
SH
chmod +x "$FAKEBIN/fake-gh-axi"

out=$(check)
[ -z "$out" ] || fail "healthy idle remote mate produced a notice: $out"
touch "$TMP/remote-down"
out=$(check)
assert_contains "$out" 'unknown: live child inventory unavailable' 'unreachable host was not reported unknown'
rm -f "$TMP/remote-down"
out=$(check)
[ -z "$out" ] || fail "recovered idle mate did not clear the unknown notice: $out"

cat > "$REMOTE/state/stuck.meta" <<EOF
kind=ship
harness=codex
worktree=$TMP/nonexistent
spawn_gen=abc
pr=https://example.test/owner/repo/pull/7
EOF
printf 'working: waiting on checks\n' > "$REMOTE/state/stuck.status"
perl -e 'utime(time-7200, time-7200, $ARGV[0]) or die $!' "$REMOTE/state/stuck.status"
out=$(check)
assert_contains "$out" 'child=stuck' 'stuck child did not reach parent'
assert_contains "$out" 'reason=stalled' 'stuck child was not classified by status age'
assert_contains "$out" 'pr=https://example.test/owner/repo/pull/7' 'recorded PR was omitted'
assert_grep 'remote secondmate ios: child=stuck' "$PARENT/state/.wake-queue" \
  'stalled child did not create a durable parent check wake'
out=$(check)
[ -z "$out" ] || fail "unchanged stalled child repeated its notice: $out"

perl -e 'utime(time, time, $ARGV[0]) or die $!' "$REMOTE/state/stuck.status"
sed 's@example.test@github.com@' "$REMOTE/state/stuck.meta" > "$REMOTE/state/stuck.meta.tmp"
mv "$REMOTE/state/stuck.meta.tmp" "$REMOTE/state/stuck.meta"
out=$(check)
assert_contains "$out" 'reason=pr-red' 'red PR checks did not wake the parent'

rm -f "$REMOTE/state/stuck.meta" "$REMOTE/state/stuck.status"
printf 'failed [key=child-outcome]: child build failed\n' > "$REMOTE/state/parent-replies.status"
out=$(check)
assert_contains "$out" 'awaiting acknowledgement' 'dropped parent-channel delivery was invisible'
assert_grep 'parent channel awaiting acknowledgement' "$PARENT/state/.wake-queue" \
  'unacknowledged parent-channel bytes did not create a durable parent check wake'
bytes=$(wc -c < "$REMOTE/state/parent-replies.status" | tr -d ' ')
if command -v shasum >/dev/null 2>&1; then
  hash=$(shasum -a 256 "$REMOTE/state/parent-replies.status" | awk '{print $1}')
else
  hash=$(sha256sum "$REMOTE/state/parent-replies.status" | awk '{print $1}')
fi
mkdir -p "$PARENT/state/remote-replies"
cat > "$PARENT/state/remote-replies/ios.cursor" <<EOF
schema=fm-remote-reply-cursor.v1
offset=$bytes
prefix_sha256=$hash
EOF
touch "$TMP/drop-ack"
out=$(check)
[ ! -e "$REMOTE/state/parent-replies.ack" ] || fail 'failed acknowledgement was recorded on remote'
out=$(check)
[ -z "$out" ] || fail "retry did not settle the parent acknowledgement: $out"
[ "$(cat "$REMOTE/state/parent-replies.ack")" = "$bytes" ] || fail 'remote ack did not advance'
pass 'remote child heartbeat and parent-channel acknowledgement retry'

# Advance the parent's clock without changing a remote wake's creation time.
real_date=$(command -v date)
cat > "$FAKEBIN/date" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = +%s ] && [ -f "$TMP/now" ]; then cat "$TMP/now"; else exec "$real_date" "\$@"; fi
SH
chmod +x "$FAKEBIN/date"
PATH="$FAKEBIN:$PATH"
printf '1000\n' > "$TMP/now"
printf '100\t7\tcheck\told\tcheck: old row\n' > "$REMOTE/state/.wake-queue"
queue_before="$TMP/queue-before"
cp "$REMOTE/state/.wake-queue" "$queue_before"
out=$(check)
[ -z "$out" ] || fail "old row alerted on first observation: $out"
printf '1002\n' > "$TMP/now"
printf '101\t8\tcheck\tadvance\tcheck: new row\n' > "$REMOTE/state/.wake-queue"
out=$(check)
[ -z "$out" ] || fail "advancing queue alerted: $out"
printf '1004\n' > "$TMP/now"
out=$(check)
assert_contains "$out" 'secondmate wake-loop stalled: mate=ios row=8' 'frozen remote queue did not alert parent'
assert_grep 'secondmate-wake-loop-ios-101-8' "$PARENT/state/.wake-queue" 'remote queue alert did not reach durable parent queue'
out=$(check)
[ -z "$out" ] || fail "repeated scan or restarted parent duplicated queue alert: $out"
printf '1005\n' > "$TMP/now"
touch "$TMP/remote-down"
out=$(check)
assert_contains "$out" 'unknown: live child inventory unavailable' 'unreachable host was not unknown'
printf '2000\n' > "$TMP/now"
rm -f "$TMP/remote-down"
out=$(check)
[ -z "$out" ] || fail "first observation after unavailable inventory inherited stale time: $out"
printf '2002\n' > "$TMP/now"
out=$(check)
[ -z "$out" ] || fail "already reported episode repeated after outage: $out"
printf '2003\n' > "$TMP/now"
printf '102\t9\tcheck\tnext\tcheck: another row\n' > "$REMOTE/state/.wake-queue"
out=$(check)
[ -z "$out" ] || fail "replacement alerted on first observation: $out"
printf '2005\n' > "$TMP/now"
out=$(check)
assert_contains "$out" 'secondmate wake-loop stalled: mate=ios row=9' 'second freeze did not alert'
cmp -s "$queue_before" "$REMOTE/state/.wake-queue" && fail 'test did not advance the remote queue'
[ "$(wc -l < "$REMOTE/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail 'parent changed remote queue row count'
pass 'remote queue progress and successive freezes produce independent durable wakes'

# A declared external wait never becomes the oldest actionable queue row.
printf '2006\n' > "$TMP/now"
printf '100\t10\tstale\twait\tstale: mate (paused 600s, awaiting external - declared pause, build)\n' > "$REMOTE/state/.wake-queue"
out=$(check)
[ -z "$out" ] || fail "declared external wait produced notice: $out"
printf '2010\n' > "$TMP/now"
out=$(check)
[ -z "$out" ] || fail "declared external wait stalled: $out"
touch "$TMP/old-schema"
printf '100\t11\tcheck\told-schema\tcheck: row\n' > "$REMOTE/state/.wake-queue"
out=$(check)
[ -z "$out" ] || fail "old inventory schema established queue progress: $out"
printf '2020\n' > "$TMP/now"
rm -f "$TMP/old-schema"
out=$(check)
[ -z "$out" ] || fail "new inventory inherited an old-schema interval: $out"
pass 'external waits and old inventory schema do not create queue stalls'

# A trusted busy record defers only until the no-progress interval crosses its
# own bound. Child transitions remain on their separate signature path.
printf '2021\n' > "$TMP/now"
: > "$REMOTE/state/.wake-queue"
check >/dev/null
printf 'kind=secondmate\nharness=claude\n' > "$PARENT/state/ios.meta"
"$ROOT/bin/fm-busy-event.sh" arm "$PARENT/state" ios >/dev/null || fail 'could not arm busy mate fixture'
"$ROOT/bin/fm-busy-event.sh" apply "$PARENT/state" ios busy --current-gen \
  --source claude-hook --event submit >/dev/null || fail 'could not mark mate busy'
printf '103\t12\tcheck\tbusy\tcheck: work\n' > "$REMOTE/state/.wake-queue"
cp "$REMOTE/state/.wake-queue" "$queue_before"
check >/dev/null
printf '2023\n' > "$TMP/now"
out=$(check)
[ -z "$out" ] || fail "trusted busy turn was not exempt: $out"
printf '2025\n' > "$TMP/now"
out=$(check)
assert_contains "$out" 'secondmate wake-loop stalled: mate=ios row=12' 'unbounded busy exemption hid a stalled queue'
cat > "$REMOTE/state/changed.meta" <<EOF
kind=ship
harness=codex
worktree=$TMP/nonexistent
spawn_gen=abc
EOF
printf 'failed: child changed\n' > "$REMOTE/state/changed.status"
perl -e 'utime(time-7200, time-7200, $ARGV[0]) or die $!' "$REMOTE/state/changed.status"
out=$(check)
assert_contains "$out" 'child=changed' 'changing child state lost its independent notice'
! printf '%s' "$out" | grep -F 'secondmate wake-loop stalled' >/dev/null \
  || fail 'child change repeated the supervisor queue alert'
cmp -s "$queue_before" "$REMOTE/state/.wake-queue" || fail 'parent mutated the remote queue'
pass 'bounded busy exemption and child changes preserve queue alert independence'
