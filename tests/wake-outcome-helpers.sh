#!/usr/bin/env bash
# Existing delivery/recovery fixtures explicitly record their simulated handled
# work before acknowledgement. Gate/refusal tests must call the real ack raw.
# Does not claim rows, change ownership, or dispose an unpresented event.
dispose_claimed_wakes() { # <state> [main|branch]
  local state=$1 actor=${2:-main} claims sequence
  claims="$state/.main-eligible-rows"
  [ "$actor" != branch ] || claims="$state/.branch-eligible-rows"
  [ -s "$claims" ] || return 0
  while IFS= read -r sequence; do
    [ -n "$sequence" ] || continue
    awk -F '\t' -v sequence="$sequence" '$2 == sequence { found=1 } END { exit !found }' \
      "$state/.wake-queue" || continue
    FM_STATE_OVERRIDE="$state" FM_SUPERVISION_ACTOR="$actor" "$ROOT/bin/fm-wake-outcome.sh" record \
      --sequence "$sequence" --disposition 'done' --detail 'fixture consumer completed this simulated event' \
      >/dev/null || return 1
  done < "$claims"
}
