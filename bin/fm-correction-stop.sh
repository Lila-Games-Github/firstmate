#!/usr/bin/env bash
# Async Claude Stop command hook: scan only the owning primary's transcript.
# This hook is record-only. It never blocks a Stop decision or emits feedback.
# Usage: fm-correction-stop.sh < Claude Stop JSON payload
set -u
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_ROOT=${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
payload=$(cat 2>/dev/null || true)
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
command -v jq >/dev/null 2>&1 || exit 0
transcript=$(printf '%s' "$payload" | jq -r '.transcript_path // empty' 2>/dev/null) || exit 0
[ -n "$transcript" ] || exit 0
[ -f "$transcript" ] && [ ! -L "$transcript" ] || exit 0
"$SCRIPT_DIR/fm-correction-scan.py" --transcript "$transcript" --state "$STATE" >/dev/null 2>&1 || true
