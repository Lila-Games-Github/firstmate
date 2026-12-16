#!/usr/bin/env bash
# Read and account for the local startup-memory budget.
# Usage:
#   fm-startup-memory-budget.sh read
#   fm-startup-memory-budget.sh report
#   fm-startup-memory-budget.sh check
#
# `read` prints the one validated effective budget from
# config/startup-memory-budget. `report` counts the exact rendered inputs from
# fm-startup-memory-lib.sh, including the full sheet even when Claude's hook
# omits its body after a verified local import, and the index fallbacks.
# `check` additionally exits 1 when the rendered surface exceeds its budget.
# Bootstrap owns default materialization; this command never creates or repairs
# configuration, so an absent, malformed, symlinked, hardlinked, or otherwise
# unsafe value is a concrete error rather than an inferred default.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-startup-memory-budget-lib.sh
. "$SCRIPT_DIR/fm-startup-memory-budget-lib.sh"
# shellcheck source=bin/fm-startup-memory-lib.sh
. "$SCRIPT_DIR/fm-startup-memory-lib.sh"

usage() {
  sed -n '2,/^set -euo pipefail$/p' "$0" | sed 's/^# \{0,1\}//; $d'
}

print_error() {
  printf 'startup-memory-budget: %s\n' "$1" >&2
}

read_budget() {
  if ! fm_startup_memory_budget_read "$CONFIG" >/dev/null; then
    print_error "invalid config/$FM_STARTUP_MEMORY_BUDGET_FILE - $FM_STARTUP_MEMORY_BUDGET_ERROR"
    return 1
  fi
  printf '%s\n' "$FM_STARTUP_MEMORY_BUDGET_VALUE"
}

report() {
  local budget bytes tokens kind file total=0 shared_tokens=0 role=primary
  if ! budget=$(read_budget); then
    return 2
  fi

  if [ -e "$FM_HOME/.fm-secondmate-home" ] || [ -L "$FM_HOME/.fm-secondmate-home" ]; then
    role=secondmate
  fi

  printf 'estimator=ceil(UTF-8 bytes / 3) conservative-local-estimate\n'
  printf 'role=%s\n' "$role"
  printf 'effective_budget_tokens=%s\n' "$budget"
  while IFS="$(printf '\t')" read -r kind file; do
    if ! bytes=$(fm_startup_memory_render "$kind" "$DATA" "$file" | LC_ALL=C wc -c | tr -d '[:space:]'); then
      print_error "could not render $kind input: data/$file"
      return 2
    fi
    tokens=$(fm_startup_memory_estimated_tokens_for_bytes "$bytes") || return 2
    total=$((total + tokens))
    [ "$file" != captain-shared.md ] || shared_tokens=$tokens
    printf 'file=data/%s input=%s bytes=%s estimated_tokens=%s\n' \
      "$file" "$kind" "$bytes" "$tokens"
  done <<EOF
$(fm_startup_memory_inputs)
EOF
  printf 'injected_input_count=%s\n' "$(fm_startup_memory_inputs | wc -l | tr -d '[:space:]')"
  printf 'total_estimated_tokens=%s\n' "$total"
  printf 'sheet_estimated_tokens=%s\n' "$shared_tokens"
  if fm_startup_memory_decimal_le "$total" "$budget"; then
    printf 'budget_status=within-budget\n'
  else
    printf 'budget_status=over-budget\n'
  fi
  if [ "$role" = secondmate ] \
    && ! fm_startup_memory_decimal_le "$shared_tokens" "$budget"; then
    printf 'exception=primary-owned-shared-file-alone-exceeds-budget\n'
  fi
}

case "${1:-}" in
  read)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    read_budget
    ;;
  report)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    report
    ;;
  check)
    [ "$#" -eq 1 ] || { usage >&2; exit 2; }
    result=$(report) || exit $?
    printf '%s\n' "$result"
    case "$result" in *'budget_status=over-budget'*) exit 1 ;; esac
    ;;
  -h|--help)
    usage
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
