#!/usr/bin/env bash
# Parent heartbeat check of every registered remote secondmate's live children.
# Usage: fm-remote-child-check.sh scan
# FM_REMOTE_CHILD_STALL_SECS defaults to 2700 (45 minutes).
# Notices only; this command never controls a remote endpoint.
set -u
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
FM_HOME=${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}
BOUND=${FM_REMOTE_CHILD_STALL_SECS:-2700}
QUEUE_BOUND=${FM_SECONDMATE_WAKE_STALL_SECS:-180}
BUSY_BOUND=${FM_BUSY_TURN_MAX_SECS:-3600}
case "$BOUND" in ''|*[!0-9]*|0) echo 'remote-child-check: invalid stall bound' >&2; exit 2 ;; esac
[ "$BOUND" -ge 60 ] && [ "$BOUND" -le 86400 ] || { echo 'remote-child-check: stall bound must be 60..86400' >&2; exit 2; }
case "$QUEUE_BOUND:$BUSY_BOUND" in *[!0-9:]*|:*|*:) echo 'remote-child-check: invalid queue or busy bound' >&2; exit 2 ;; esac
[ "${1:-}" = scan ] && [ "$#" -eq 1 ] || exit 2
[ -f "$DATA/secondmates.md" ] && [ ! -L "$DATA/secondmates.md" ] || exit 0
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"

# The parent owns the observation interval. An unavailable inventory cannot
# prove progress or a stall, and must not age an interval through that gap.
observe_supervisor_queue() { # <mate-id> <inventory-json>
  local mate=$1 inventory=$2 marker progress receipt_dir queue_status epoch seq row_key prior when prior_key now idle record source harness notice key queued receipt
  marker="$STATE/.secondmate-wake-stall-$mate"
  progress="$STATE/.secondmate-wake-progress-$mate"
  receipt_dir="$STATE/.secondmate-wake-stall-receipts/$mate"
  queue_status=$(printf '%s' "$inventory" | jq -r 'if .schema == "fm-remote-child-inventory.v2" and .status == "ok" then .queue.status // "unknown" else "unknown" end' 2>/dev/null) || queue_status=unknown
  case "$queue_status" in
    empty)
      [ ! -L "$marker" ] && [ ! -L "$progress" ] || return 1
      rm -f "$marker" "$progress" || return 1
      if [ -e "$receipt_dir" ] || [ -L "$receipt_dir" ]; then
        [ -d "$receipt_dir" ] && [ ! -L "$receipt_dir" ] || return 1
        rm -rf -- "$receipt_dir" || return 1
      fi
      return 0 ;;
    actionable)
      epoch=$(printf '%s' "$inventory" | jq -r '.queue.epoch') || return 0
      seq=$(printf '%s' "$inventory" | jq -r '.queue.sequence') || return 0
      case "$epoch:$seq" in *[!0-9:]*|:*|*:) [ ! -L "$progress" ] || return 1; rm -f "$progress"; return 0 ;; esac ;;
    *) [ ! -L "$progress" ] || return 1; rm -f "$progress"; return 0 ;;
  esac
  row_key="$epoch-$seq"
  now=$(date +%s)
  prior=$(cat "$progress" 2>/dev/null || true)
  when=${prior%%[[:space:]]*}
  prior_key=${prior#*[[:space:]]}
  [ "$prior_key" != "$prior" ] || prior_key=
  case "$when" in ''|*[!0-9]*) when= ;; esac
  if [ -z "$when" ] || [ "$prior_key" != "$row_key" ] || [ "$now" -lt "$when" ]; then
    fm_wake_secondmate_progress_marker_write "$mate" "$now" "$row_key" || return 1
    [ ! -L "$marker" ] || return 1
    rm -f "$marker" || return 1
    return 0
  fi
  [ ! -L "$marker" ] || return 1
  [ ! -e "$marker" ] || return 0
  idle=$((now - when))
  [ "$idle" -ge "$QUEUE_BOUND" ] || return 0
  # A valid semantic busy record can defer only within the same finite
  # no-progress interval. Missing or untrusted state grants no exemption.
  if [ "$idle" -lt "$BUSY_BOUND" ]; then
    record=$(fm_busy_record_read "$STATE" "$mate") || record=
    case "$record" in busy\ *)
      source=${record#busy }
      source=${source%% *}
      harness=
      if [ -f "$STATE/$mate.meta" ] && [ ! -L "$STATE/$mate.meta" ]; then
        harness=$(sed -n 's/^harness=//p' "$STATE/$mate.meta" | head -1)
      fi
      if fm_busy_source_trusted "$harness" "$source"; then return 0; fi
      ;;
    esac
  fi
  receipt="$receipt_dir/$row_key"
  if [ "$(cat "$receipt" 2>/dev/null || true)" = "$row_key" ]; then
    fm_wake_secondmate_stall_marker_write "$mate" "$row_key" || return 1
    return 0
  fi
  key="secondmate-wake-loop-$mate-$row_key"
  notice="check: secondmate wake-loop stalled: mate=$mate row=$seq idle=${idle}s"
  queued=$(fm_wake_queued_keys check)
  if ! printf '%s\n' "$queued" | grep -Fx "$key" >/dev/null 2>&1; then
    fm_wake_append check "$key" "$notice" || return 1
  fi
  fm_wake_secondmate_stall_receipt_write "$mate" "$row_key" || return 1
  fm_wake_secondmate_stall_marker_write "$mate" "$row_key" || return 1
  printf '%s\n' "$notice"
}
mkdir -p "$STATE/remote-child-check" || exit 1
[ ! -L "$STATE/remote-child-check" ] || exit 1
scan_lock="$STATE/.remote-child-check.lock"
fm_lock_try_acquire "$scan_lock" || exit 0
trap 'fm_lock_release "$scan_lock"' EXIT
while IFS= read -r line || [ -n "$line" ]; do
  case "$line" in '- '*) ;; *) continue ;; esac
  secondmate_registry_parse_line "$line" || continue
  [ "$SECONDMATE_REGISTRY_REMOTE" -eq 1 ] || continue
  id=$SECONDMATE_REGISTRY_ID
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
  cursor="$STATE/remote-replies/$id.cursor"
  if [ -f "$cursor" ] && [ ! -L "$cursor" ]; then
    ack_offset=$(sed -n 's/^offset=//p' "$cursor" | head -1)
    ack_hash=$(sed -n 's/^prefix_sha256=//p' "$cursor" | head -1)
    case "$ack_offset:$ack_hash" in
      *[!0-9a-fA-F:]*|:*|*:) ;;
      *)
        if [ "${#ack_hash}" -eq 64 ]; then
          fm_run_timed 15 "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-parent-ack.sh "$ack_offset" "$ack_hash" >/dev/null 2>&1 || true
        fi
        ;;
    esac
  fi
  result=$(fm_run_timed 15 "$SCRIPT_DIR/fm-on.sh" "$id" fm-remote-child-inventory.sh 2>/dev/null) || result=
  queue_notice=$(observe_supervisor_queue "$id" "$result") || exit 1
  if ! printf '%s' "$result" | jq -e '(.schema == "fm-remote-child-inventory.v1" or .schema == "fm-remote-child-inventory.v2") and .status == "ok" and (.children | type == "array" and length <= 64)' >/dev/null 2>&1; then
    verdict='unknown: live child inventory unavailable; remote host or read state is unknown'
    signature=unknown
  else
    verdict=
    signature=
    pending=$(printf '%s' "$result" | jq -r '.parent_channel_unacked_bytes // 0')
    case "$pending" in ''|*[!0-9]*) pending=0 ;; esac
    if [ "$pending" -gt 0 ]; then
      verdict="parent channel awaiting acknowledgement: ${pending} bytes remain in remote log"
      signature="pending:$pending"
    fi
    pr_reads=0
    while IFS= read -r child; do
      [ -n "$child" ] || continue
      cid=$(printf '%s' "$child" | jq -r '.id')
      cstate=$(printf '%s' "$child" | jq -r '.state')
      source=$(printf '%s' "$child" | jq -r '.source')
      age=$(printf '%s' "$child" | jq -r '.age_seconds')
      progress=$(printf '%s' "$child" | jq -r '.progress_epoch')
      pr=$(printf '%s' "$child" | jq -r '.pr')
      detail=$(printf '%s' "$child" | jq -r '.detail' | tr '\t\r\n' '   ' | cut -c1-250)
      case "$cid" in ''|.*|*[!A-Za-z0-9._-]*) continue ;; esac
      case "$age" in ''|*[!0-9]*) continue ;; esac
      case "$cstate" in
        blocked|failed) reason=$cstate ;;
        working|parked|unknown|paused) if [ "$age" -ge "$BOUND" ]; then reason=stalled; else reason=; fi ;;
        *) reason= ;;
      esac
      # gh-axi reports a numeric failed-check count in its summary. A failed
      # forge read is unknown; it cannot turn the PR red by itself.
      case "$pr" in
        https://github.com/*/*/pull/*)
          if [ "$pr_reads" -lt 8 ]; then
            pr_reads=$((pr_reads + 1))
            pr_path=${pr#https://github.com/}
            pr_repo=${pr_path%/pull/*}
            pr_num=${pr_path##*/}
            case "$pr_repo" in
              ''|*[!A-Za-z0-9._/-]*) ;;
              *)
                case "$pr_num" in
                  ''|*[!0-9]*) ;;
                  *)
                    pr_checks=$(fm_run_timed 8 "${FM_REMOTE_CHILD_GH_AXI_BIN:-gh-axi}" pr checks "$pr_num" -R "$pr_repo" 2>/dev/null) || pr_checks=
                    if printf '%s\n' "$pr_checks" | grep -Eq '(^|[^0-9])[1-9][0-9]* failed([^a-z]|$)'; then
                      reason='pr-red'
                      detail="PR checks red; $detail"
                    fi
                    ;;
                esac
                ;;
            esac
          fi
          ;;
      esac
      if [ -n "$reason" ]; then
        item="child=$cid state=$cstate reason=$reason age=${age}s source=$source progress_epoch=$progress detail=$detail"
        [ -z "$pr" ] || item="$item pr=$pr"
        verdict="${verdict}${verdict:+$'\n'}${item}"
        signature="${signature}${signature:+;}${cid}:${reason}:${progress}"
      fi
    done < <(printf '%s' "$result" | jq -c '.children[]')
  fi
  marker="$STATE/remote-child-check/$id.signature"
  [ ! -L "$marker" ] || continue
  if [ -z "$signature" ]; then
    rm -f "$marker"
    [ -z "$queue_notice" ] || printf '%s\n' "$queue_notice"
    continue
  fi
  if [ "$(cat "$marker" 2>/dev/null)" = "$signature" ]; then
    [ -z "$queue_notice" ] || printf '%s\n' "$queue_notice"
    continue
  fi
  first_notice=
  while IFS= read -r notice || [ -n "$notice" ]; do
    [ -n "$notice" ] || continue
    notice="remote secondmate $id: $notice"
    if command -v shasum >/dev/null 2>&1; then
      notice_hash=$(printf '%s' "$notice" | shasum -a 256 | awk '{print substr($1, 1, 16)}')
    else
      notice_hash=$(printf '%s' "$notice" | sha256sum | awk '{print substr($1, 1, 16)}')
    fi
    fm_wake_append check "remote-child:$id:$notice_hash" "$notice" || exit 1
    [ -n "$first_notice" ] || first_notice=$notice
  done <<EOF
$verdict
EOF
  tmp=$(mktemp "$STATE/remote-child-check/.signature.XXXXXX") || exit 1
  printf '%s\n' "$signature" > "$tmp" || exit 1
  mv -f "$tmp" "$marker" || exit 1
  printf '%s\n' "$first_notice"
  [ -z "$queue_notice" ] || printf '%s\n' "$queue_notice"
done < "$DATA/secondmates.md"
