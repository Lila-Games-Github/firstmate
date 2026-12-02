#!/usr/bin/env bash
# Decide one GitHub PR candidate through the WP5 action gate.
# Usage and policy/adapter/outcome formats: fm-pr-decide.py --help.
# Uses the same Python 3 runtime as Firstmate's other state tools.
set -eu
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$SCRIPT_DIR/fm-pr-decide.py" "$@"
