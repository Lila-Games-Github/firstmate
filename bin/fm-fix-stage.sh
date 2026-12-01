#!/usr/bin/env bash
# Deliver overdue per-fix stages to the durable wake queue.
# Usage: fm-fix-stage.sh scan
# Journal schema and stage mechanics: bin/fm-fix-stage.py --help.
# Queue publication precedes the journal's notified token. Retrying a failed
# acknowledgement reuses the same queue key; queue-lock dedup prevents doubles.
set -eu
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
[ "$#" -eq 1 ] && [ "$1" = scan ] || exit 2
records=$("$SCRIPT_DIR/fm-fix-stage.py" stale) || exit 1
while IFS=$'\t' read -r id token message; do
  [ -n "$id" ] || continue
  key="fix-stage:$id:$token"
  fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
  result=0
  if ! fm_wake_queued_keys_locked check | grep -Fqx -- "$key"; then
    fm_wake_append_locked check "$key" "check: $message" || result=$?
  fi
  if [ "$result" -eq 0 ]; then
    "$SCRIPT_DIR/fm-fix-stage.py" notified "$id" "$token" || result=$?
  fi
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || exit 1
  [ "$result" -eq 0 ] || exit "$result"
done <<< "$records"
