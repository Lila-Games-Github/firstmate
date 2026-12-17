# shellcheck shell=bash
# One inventory and renderer for the prompt-memory surface.
# Usage: . bin/fm-startup-memory-lib.sh
# fm_startup_memory_inputs emits <kind><TAB><data-relative path>.
# fm_startup_memory_render <kind> <data-dir> <relative> emits the counted payload.
# sheet-marker validates an approved sheet and emits only its revision marker.
# The shared file becomes a sheet only with exactly one standalone marker:
# <!-- fm-working-rules revision=REV approved=YYYY-MM-DD -->
# REV is 1-80 ASCII letters, digits, dots, underscores or dashes.
# Publishing that marker is the primary owner's approval step, never migration
# or a loader inference. Unmarked legacy content stays on demand, untouched.
# The built-in placeholder contains no approved rules and requires no writes.
# An approved sheet must pass fm-memory-rule.py sheet validation before render.
# A local memory-index.md is optional; its fallback points to preserved sources,
# and quoted entries in captain.md and captain-shared.md append source-derived
# index lines through fm-memory-rule.py.
# Present inputs must be regular non-symlink files. Nothing here mutates a home.

fm_startup_memory_inputs() {
  printf 'sheet\tcaptain-shared.md\nindex\tmemory-index.md\n'
}

fm_startup_memory_render() {
  local kind=$1 data=$2 path="$2/$3" marker
  case "$kind" in
    sheet|sheet-marker|index) ;;
    *) printf 'unknown startup memory input: %s\n' "$kind" >&2; return 1 ;;
  esac
  if [ -L "$data" ] || { [ -e "$data" ] && [ ! -d "$data" ]; } \
    || [ -L "$path" ] || { [ -e "$path" ] && [ ! -f "$path" ]; }; then
    printf 'unsafe startup memory input: %s\n' "$path" >&2
    return 1
  fi
  case "$kind" in
    sheet|sheet-marker)
      marker=
      if [ -f "$path" ]; then
        marker=$(LC_ALL=C sed -n 's/^<!-- fm-working-rules revision=\([A-Za-z0-9._-]\{1,80\}\) approved=\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\) -->$/\1/p' "$path") || return 1
      fi
      case "$marker" in
        ''|*'
'*)
          printf '%s\n' 'WORKING_RULES_REVISION=pending-d4-v1'
          if [ -f "$path" ]; then
            printf '%s\n' 'Working-rules sheet: placeholder pending D4 owner review.' \
              'Approved rules on this placeholder: 0.'
          else
            printf '%s\n' 'Working-rules sheet: ABSENT.'
          fi
          ;;
        *)
          "$SCRIPT_DIR/fm-memory-rule.py" sheet "$path" >/dev/null || return 1
          printf 'WORKING_RULES_REVISION=%s\n' "$marker"
          [ "$kind" = sheet-marker ] || cat "$path" || return 1
          ;;
      esac
      ;;
    index)
      printf 'MEMORY INDEX\n'
      if [ -f "$path" ]; then
        cat "$path" || return 1
      else
        printf '%s\n' \
          'data/captain.md: preserved local preferences; retrieve the relevant subject with its source on demand.' \
          'data/captain-shared.md: primary-owned shared preferences; read-only in secondmate homes.' \
          'data/learnings.md: preserved local operational knowledge; retrieve the relevant subject on demand.' \
          'No subject migration has been performed; source files remain authoritative.'
      fi
      local sources=()
      if [ -L "$data/captain.md" ] || { [ -e "$data/captain.md" ] && [ ! -f "$data/captain.md" ]; }; then
        printf 'unsafe source memory input: %s\n' "$data/captain.md" >&2
        return 1
      fi
      [ ! -f "$data/captain.md" ] || sources+=("$data/captain.md")
      [ ! -f "$data/captain-shared.md" ] || sources+=("$data/captain-shared.md")
      if [ "${#sources[@]}" -gt 0 ]; then
        "$SCRIPT_DIR/fm-memory-rule.py" index "${sources[@]}" || return 1
      fi
      ;;
  esac
}
