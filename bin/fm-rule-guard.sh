#!/usr/bin/env bash
# Advisory PreToolUse reminder from state/corrections.jsonl.
# Usage: <hook JSON> | fm-rule-guard.sh [--claude|--cursor]
#        fm-rule-guard.sh --command '<shell command>' [--tool <name>]
#        fm-rule-guard.sh --validate
# Only a genuine primary home emits reminders. The Python owner validates the
# capture schema and rate-limits each source id to once per thirty minutes.
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
FM_ROOT=${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd -P)}
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
mode='' command_text='' tool='' validate=false startup_stats=false advance_start=false
while [ "$#" -gt 0 ]; do
  case "$1" in
    --claude|--cursor) mode=$1; shift ;;
    --command) [ "$#" -gt 1 ] || exit 2; command_text=$2; shift 2 ;;
    --tool) [ "$#" -gt 1 ] || exit 2; tool=$2; shift 2 ;;
    --validate) validate=true; shift ;;
    --startup-stats) startup_stats=true; shift ;;
    --advance-start) advance_start=true; shift ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
if [ "$validate" = true ]; then
  exec python3 "$SCRIPT_DIR/fm-rule-guard.py" --state "$STATE" --validate
fi
if [ "$startup_stats" = true ]; then
  if [ "$advance_start" = true ]; then
    exec python3 "$SCRIPT_DIR/fm-rule-guard.py" --state "$STATE" --startup-stats --advance-start
  fi
  exec python3 "$SCRIPT_DIR/fm-rule-guard.py" --state "$STATE" --startup-stats
fi
[ -e "$STATE/corrections.jsonl" ] || [ -L "$STATE/corrections.jsonl" ] || exit 0
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
if [ -z "$command_text" ] && [ -z "$tool" ]; then
  payload=$(cat 2>/dev/null || true)
  [ -n "$payload" ] || exit 0
  command -v jq >/dev/null 2>&1 || exit 0
  # shellcheck source=bin/fm-hook-host-lib.sh
  . "$SCRIPT_DIR/fm-hook-host-lib.sh"
  if [ "$mode" != --cursor ] && fm_hook_payload_is_foreign_host "$payload"; then
    exit 0
  fi
  command_text=$(printf '%s' "$payload" | jq -r '.toolInput.command // .tool_input.command // empty' 2>/dev/null) || exit 0
  tool=$(printf '%s' "$payload" | jq -r '.tool_name // .toolName // empty' 2>/dev/null) || exit 0
fi
[ -n "$command_text$tool" ] || exit 0
message=$(python3 "$SCRIPT_DIR/fm-rule-guard.py" --state "$STATE" --command "$command_text" --tool "$tool" 2>>"$STATE/correction-reminder-errors.log") || exit 0
[ -n "$message" ] || exit 0
if [ "$mode" = --claude ]; then
  escaped=$(printf '%s' "$message" | jq -Rs .) || exit 0
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":%s}}\n' "$escaped"
elif [ "$mode" = --cursor ]; then
  escaped=$(printf '%s' "$message" | jq -Rs .) || exit 0
  printf '{"additional_context":%s}\n' "$escaped"
else
  printf '%s\n' "$message"
fi
