#!/usr/bin/env bash
# Read-only startup-memory delivery.
# Usage: fm-startup-memory.sh emit|holds|replay|inventory
# emit prints fm_startup_memory_inputs, retaining the sheet marker but omitting
# its body when a verified Claude primary local import loads the approved sheet.
# The budget command still counts the full sheet. inventory prints the list.
# replay emits current memory once, then holds; holds reads the current question
# register, explicit owner authority, and tasks-axi's held rows. Manual or
# unavailable tasks-axi falls back to backlog title lines, preserving every
# hold/blocked marker outside Done without inferring release or authority.
# This command never locks, drains wakes, starts workers, or runs startup sweeps.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=bin/fm-startup-memory-lib.sh
. "$SCRIPT_DIR/fm-startup-memory-lib.sh"

emit_memory() {
  local kind file
  while IFS="$(printf '\t')" read -r kind file; do
    if [ "$kind" = sheet ] && FM_HOME="$FM_HOME" FM_ROOT_OVERRIDE="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}" \
      "$SCRIPT_DIR/fm-claude-working-rules.sh" valid "$DATA/$file" 2>/dev/null; then
      fm_startup_memory_render sheet-marker "$DATA" "$file" || return 1
    else
      fm_startup_memory_render "$kind" "$DATA" "$file" || return 1
    fi
  done <<EOF
$(fm_startup_memory_inputs)
EOF
}

emit_holds() {
  printf 'CURRENT HOLDS (read-only)\n'
  if [ -L "$DATA" ] || [ -L "$DATA/captain-questions.md" ] \
    || { [ -e "$DATA/captain-questions.md" ] && [ ! -f "$DATA/captain-questions.md" ]; }; then
    printf 'HOLD VIEW INVALID: unsafe question register\n'
    return 1
  fi
  printf 'data/captain-questions.md\n'
  if [ -f "$DATA/captain-questions.md" ]; then
    cat "$DATA/captain-questions.md"
  else
    printf 'ABSENT\n'
  fi
  if ! "$SCRIPT_DIR/fm-owner-authority.py" --data "$DATA" render 2>&1; then
    printf 'OWNER AUTHORITY INVALID: reconcile the original source evidence before acting.\n'
    return 1
  fi
  # shellcheck source=bin/fm-tasks-axi-lib.sh
  . "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
  if [ -L "$DATA/backlog.md" ] || { [ -e "$DATA/backlog.md" ] && [ ! -f "$DATA/backlog.md" ]; }; then
    printf 'HOLD VIEW INVALID: unsafe backlog\n'
    return 1
  fi
  if fm_tasks_axi_backend_available "$CONFIG"; then
    tasks-axi list --file "$DATA/backlog.md" --state held --fields blocked_by,hold_kind,hold_reason
  elif [ -f "$DATA/backlog.md" ]; then
    printf 'Manual hold/blocked title lines (full records: data/backlog.md)\n'
    awk '
      /^## / { done = ($0 == "## Done"); next }
      !done && /^[-*] / && /[(]hold|blocked-by:/ { print }
    ' "$DATA/backlog.md"
  else
    printf 'data/backlog.md: ABSENT\n'
  fi
}

[ "$#" -eq 1 ] || { printf 'usage: fm-startup-memory.sh emit|holds|replay|inventory\n' >&2; exit 2; }
case "$1" in
  emit) emit_memory ;;
  holds) emit_holds ;;
  replay) emit_memory; emit_holds ;;
  inventory) fm_startup_memory_inputs ;;
  -h|--help) sed -n '2,/^set -eu$/p' "$0" | sed 's/^# \{0,1\}//; $d' ;;
  *) printf 'unknown startup memory command: %s\n' "$1" >&2; exit 2 ;;
esac
