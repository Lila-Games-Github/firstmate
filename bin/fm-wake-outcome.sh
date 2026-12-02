#!/usr/bin/env bash
# Record a disposition for an actor-owned wake after its presentation.
# Usage:
#   fm-wake-outcome.sh record --sequence N --disposition done|stale --detail TEXT
#   fm-wake-outcome.sh record --sequence N --disposition waiting --detail REASON \
#     --owner OWNER --next-check UNIX_EPOCH --tracking BACKLOG_OR_HOLD_REFERENCE
#   fm-wake-outcome.sh validate
# FM_HOME/FM_STATE_OVERRIDE select the existing home and queue namespace.
# The queue lock serializes records, acknowledgements and waiting receipts.
# docs/wake-outcomes.md owns the fields; this command never grants approval.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-lease-lib.sh
. "$SCRIPT_DIR/fm-lease-lib.sh"
ACTOR=$(fm_lease_actor)
case "${1:-}" in
  record|validate) COMMAND=$1; shift ;;
  *) echo 'usage: fm-wake-outcome.sh record|validate (see script header)' >&2; exit 2 ;;
esac
LOCK_HELD=false
cleanup() {
  trap '' HUP INT TERM
  if [ "$LOCK_HELD" = true ]; then fm_lock_release "$FM_WAKE_QUEUE_LOCK"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK"
LOCK_HELD=true
if [ "$COMMAND" = record ]; then
  CLAIMS="$STATE/.main-eligible-rows"
  if [ "$ACTOR" = branch ]; then
    fm_wake_branch_grant_live "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner" \
      || { echo 'wake outcome: no live branch grant' >&2; exit 2; }
    CLAIMS="$STATE/.branch-eligible-rows"
  fi
  # The main claim is disjoint from a live branch grant. Refuse corrupt overlap
  # rather than letting a disposition become an alternate ownership channel.
  if [ "$ACTOR" = main ] && fm_wake_branch_grant_live \
    "$STATE/.branch-eligible-rows" "$STATE/.branch-eligible-owner"; then
    if awk 'FILENAME == ARGV[1] { b[$1]=1; next } $1 in b { found=1 } END { exit !found }' \
      "$STATE/.branch-eligible-rows" "$CLAIMS"; then
      echo 'wake outcome: actor claims overlap' >&2
      exit 2
    fi
  fi
  python3 "$SCRIPT_DIR/fm-wake-outcome.py" --state "$STATE" --queue "$FM_WAKE_QUEUE" \
    record --claims "$CLAIMS" --actor "$ACTOR" "$@"
else
  python3 "$SCRIPT_DIR/fm-wake-outcome.py" --state "$STATE" --queue "$FM_WAKE_QUEUE" validate "$@"
fi
