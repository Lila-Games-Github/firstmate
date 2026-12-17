#!/usr/bin/env bash
# Exercise the real watcher and guard with an isolated home and a controlled
# farm transport that holds one cycle stage open.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-watch-stage-timing)
home="$tmp/home"
mkdir -p "$home/state" "$home/config" "$tmp/fakebin" "$tmp/root"
fm_write_meta "$home/state/task.meta" "window=firstmate:fm-task" "kind=ship"
real_python=$(command -v python3)

cat > "$tmp/fakebin/python3" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  */fm-farm-results.py)
    sleep 12
    exit 0
    ;;
esac
exec "$FM_TEST_REAL_PYTHON" "$@"
SH
chmod +x "$tmp/fakebin/python3"

PATH="$tmp/fakebin:$PATH" FM_TEST_REAL_PYTHON="$real_python" FM_HOME="$home" FM_POLL=1 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  "$ROOT/bin/fm-watch.sh" > "$tmp/watch.out" 2>&1 &
watch_pid=$!
cleanup() {
  kill -TERM "$watch_pid" 2>/dev/null || true
  wait "$watch_pid" 2>/dev/null || true
  fm_test_cleanup
}
trap cleanup EXIT

i=0
while [ "$i" -lt 150 ]; do
  if [ -f "$home/state/.watch-stage-timing" ] \
    && "$ROOT/bin/fm-watch-stage.sh" diagnose "$home/state" "$watch_pid" | grep -F ':sleep' >/dev/null; then
    break
  fi
  kill -0 "$watch_pid" 2>/dev/null || fail "watcher exited before the controlled stage: $(cat "$tmp/watch.out")"
  sleep 0.1
  i=$((i + 1))
done
[ "$i" -lt 150 ] || fail "watcher never reached the blocked farm-results child: $(cat "$tmp/watch.out")"

# The controlled child remains blocked beyond the guard's two-second grace.
sleep 3
out=$(FM_ROOT_OVERRIDE="$tmp/root" FM_HOME="$home" FM_GUARD_GRACE=2 \
  FM_SUPERVISION_MODEL=persistent "$ROOT/bin/fm-guard.sh" 2>&1)
case "$out" in *'stage=farm-results elapsed='*'children='*) : ;; *) fail "stale guard omitted the running stage: $out" ;; esac
case "$out" in *':sleep'*) : ;; *) fail "stale guard omitted the waiting child: $out" ;; esac
pass 'stale guard names the running stage and child without command arguments'

retry_out=$(FM_HOME="$home" FM_GUARD_GRACE=2 "$ROOT/bin/fm-watch.sh" 2>&1) && \
  fail 'a second watcher silently accepted the stale live lock'
case "$retry_out" in *'stage=farm-results elapsed='*':sleep'*) : ;; *) fail "stale lock diagnostic omitted the stage and child: $retry_out" ;; esac
pass 'stale lock refusal names the same running stage and child'

# A previous watcher's record and an interrupted final append must not be
# mistaken for the current watcher's active stage.
printf 'start\tother:1\t99\tcheck-sweep\t1\n' >> "$home/state/.watch-stage-timing"
printf 'start\t%s\t99\tcheck-sweep\t1' "$(cat "$home/state/.watch.lock/stage-token")" >> "$home/state/.watch-stage-timing"
out=$("$ROOT/bin/fm-watch-stage.sh" diagnose "$home/state" "$watch_pid")
case "$out" in *'stage=farm-results '*) : ;; *) fail "stale or partial event displaced the current stage: $out" ;; esac
pass 'previous-owner events and interrupted writes are ignored'

kill -TERM "$watch_pid" 2>/dev/null || true
wait "$watch_pid" 2>/dev/null || true

many="$tmp/many"
mkdir -p "$many/state" "$many/config"
FM_HOME="$many" FM_POLL=0 FM_SIGNAL_GRACE=0 \
  FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  "$ROOT/bin/fm-watch.sh" > "$tmp/many.out" 2>&1 &
watch_pid=$!
i=0
while [ "$i" -lt 600 ]; do
  cycles=0
  if [ -f "$many/state/.watch-stage-timing" ]; then
    cycles=$(awk -F '\t' '$1 == "start" && $4 == "cycle-setup" { last=$3 } END { print last+0 }' "$many/state/.watch-stage-timing")
  fi
  [ "$cycles" -ge 24 ] && break
  kill -0 "$watch_pid" 2>/dev/null || fail "many-cycle watcher exited: $(cat "$tmp/many.out")"
  sleep 0.1
  i=$((i + 1))
done
[ "$cycles" -ge 24 ] || fail "many-cycle watcher reached only $cycles cycles"
bytes=$(wc -c < "$many/state/.watch-stage-timing")
[ "$bytes" -le 12000 ] || fail "stage record grew to $bytes bytes"
pass "stage record stays capped after $cycles cycles ($bytes bytes)"
