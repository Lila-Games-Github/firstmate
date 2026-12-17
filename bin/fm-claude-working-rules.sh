#!/usr/bin/env bash
# Guarded Claude primary-home working-rules import.
# Usage: fm-claude-working-rules.sh install|valid [sheet-path]
# install is called only by the locked local bootstrap mutation pass.
# valid is read-only and succeeds only when Claude can load an approved sheet
# through exactly one safe local import in the verified primary home.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
LOCAL="$FM_HOME/CLAUDE.local.md"
IMPORT='@data/captain-shared.md'
MARKER='<!-- fm-claude-working-rules-import v1 -->'

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-startup-memory-budget-lib.sh
. "$SCRIPT_DIR/fm-startup-memory-budget-lib.sh"

fail() { printf 'CLAUDE_WORKING_RULES: %s\n' "$1" >&2; return 1; }

primary_claude() {
  [ "$FM_HOME" = "$FM_ROOT" ] || return 1
  [ "$DATA" = "$FM_HOME/data" ] || return 1
  [ ! -e "$FM_HOME/.fm-secondmate-home" ] && [ ! -L "$FM_HOME/.fm-secondmate-home" ] || return 1
  fm_primary_scope_matches "$FM_ROOT" "$STATE" || return 1
  [ "$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null)" = claude ]
}

local_safe() {
  local links last
  [ ! -L "$LOCAL" ] && [ -f "$LOCAL" ] || { fail 'CLAUDE.local.md is not a regular non-symlink file'; return 1; }
  links=$(fm_startup_memory_budget_link_count "$LOCAL") || { fail 'cannot inspect CLAUDE.local.md links'; return 1; }
  [ "$links" = 1 ] || { fail 'CLAUDE.local.md is hardlinked'; return 1; }
  # Appending to a file without a terminating newline can corrupt its final
  # instruction. Treat it as unrecognized rather than inserting a separator.
  if [ -s "$LOCAL" ]; then
    last=$(tail -c 1 "$LOCAL" | od -An -tu1 | tr -d '[:space:]')
    [ "$last" = 10 ] || { fail 'CLAUDE.local.md lacks a final newline'; return 1; }
  fi
  if grep -Eq '(^|[[:space:]])(```|~~~)' "$LOCAL" \
    || grep -E '(^|[[:space:]])(<!--|-->)' "$LOCAL" | grep -Fvx "$MARKER" >/dev/null; then
    fail 'CLAUDE.local.md has Markdown context unsafe for an appended import'
    return 1
  fi
  return 0
}

local_valid() {
  local count
  local_safe || return 1
  count=$(grep -Fxc "$IMPORT" "$LOCAL" 2>/dev/null || true)
  [ "$count" = 1 ] && [ "$(tail -n 2 "$LOCAL")" = "$(printf '%s\n%s' "$MARKER" "$IMPORT")" ] \
    || { fail 'CLAUDE.local.md import is absent, duplicated, or unrecognized'; return 1; }
  return 0
}

sheet_valid() {
  local sheet=$1
  [ ! -L "$DATA" ] && [ -d "$DATA" ] && [ ! -L "$sheet" ] && [ -f "$sheet" ] || return 1
  "$SCRIPT_DIR/fm-memory-rule.py" sheet "$sheet" >/dev/null 2>&1
}

case "${1:-}" in
  valid)
    [ "$#" -le 2 ] || exit 2
    primary_claude && local_valid && sheet_valid "${2:-$DATA/captain-shared.md}"
    ;;
  install)
    [ "$#" -eq 1 ] || exit 2
    [ "${FM_BOOTSTRAP_LOCKED:-0}" = 1 ] && primary_claude || exit 0
    if [ -e "$LOCAL" ] || [ -L "$LOCAL" ]; then
      local_safe || exit 1
      if grep -Fxq "$IMPORT" "$LOCAL"; then
        local_valid
        exit $?
      fi
      # A different import of this target could behave unpredictably. Refuse
      # to modify it; only a plain file with no target mention is appendable.
      if grep -Fq 'captain-shared.md' "$LOCAL"; then
        fail 'CLAUDE.local.md has an unrecognized working-rules reference'
        exit 1
      fi
      printf '%s\n%s\n' "$MARKER" "$IMPORT" >> "$LOCAL" || exit 1
    else
      (umask 077; printf '%s\n%s\n' "$MARKER" "$IMPORT" > "$LOCAL") || exit 1
    fi
    local_valid
    ;;
  *)
    printf 'usage: fm-claude-working-rules.sh install|valid [sheet-path]\n' >&2
    exit 2
    ;;
esac
