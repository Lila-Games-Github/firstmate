#!/usr/bin/env bash
# PreToolUse transport for bin/fm-one-way-gate.py's fixed action classifier.
# Usage: <hook JSON> | bin/fm-one-way-pretool-check.sh [--claude|--cursor]
#        bin/fm-one-way-pretool-check.sh --command '<shell command>'
# A recognized raw action consumes one exact grant before execution. In-repo
# action scripts consume at their own irreversible call site; do not run those
# scripts as raw shell actions through this classifier.
set -u

mode=""
command_text=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --claude|--cursor) mode=$1; shift ;;
    --command) [ "$#" -gt 1 ] || exit 2; command_text=$2; shift 2 ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
if [ -z "$command_text" ]; then
  payload=$(cat 2>/dev/null || true)
  [ -n "$payload" ] || exit 0
  command -v jq >/dev/null 2>&1 || exit 2
  # shellcheck source=bin/fm-hook-host-lib.sh
  . "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/fm-hook-host-lib.sh"
  if [ "$mode" != --cursor ] && fm_hook_payload_is_foreign_host "$payload"; then
    exit 0
  fi
  command_text=$(printf '%s' "$payload" | jq -r '.toolInput.command // .tool_input.command // empty') || exit 2
fi
[ -n "$command_text" ] || exit 0
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || exit 2
gate_home=${FM_HOME:-${FM_ROOT_OVERRIDE:-$script_dir/..}}
if result=$(FM_HOME="$gate_home" python3 "$script_dir/fm-one-way-gate.py" shell --command "$command_text" 2>&1); then
  exit 0
fi
reason=${result//$'\n'/ }
escaped=$(printf '%s' "$reason" | jq -Rs .)
if [ "$mode" = --cursor ]; then
  printf '{"permission":"deny","user_message":%s}\n' "$escaped"
  exit 0
fi
printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny"},"systemMessage":%s}\n' "$escaped" >&2
[ "$mode" = --claude ] || printf '{"decision":"deny","reason":%s}\n' "$escaped"
exit 2
