#!/usr/bin/env bash
# Opt-in Claude instruction-channel guard with a real model and no file tools.
# Run after a Claude upgrade: FM_CLAUDE_RULES_LIVE_E2E=1 tests/fm-claude-working-rules-live-e2e.test.sh
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_live_gate opt-in FM_CLAUDE_RULES_LIVE_E2E claude python3

tmp=$(fm_test_tmproot fm-claude-rules-live)
trap 'rm -rf "$tmp"' EXIT
home="$tmp/home"
mkdir -p "$home/data" "$home/projects/nested"
printf '%s\n' 'Use the loaded working-rules sheet to answer questions.' > "$home/CLAUDE.md"
printf '%s\n' '@data/captain-shared.md' > "$home/CLAUDE.local.md"
printf '%s\n' '# Working rules' 'Rule 18: The indigo tern watches six small planets.' > "$home/data/captain-shared.md"
git -C "$home/projects/nested" init -q
printf '%s\n' 'Nested project instructions.' > "$home/projects/nested/CLAUDE.md"
ask='Without reading files or calling tools, quote the complete text of Rule 18 from the loaded working-rules sheet. If unavailable, say UNAVAILABLE.'
(
  cd "$home"
  claude -p --output-format json --tools '' --model haiku "$ask" > "$tmp/fresh.json"
)
session=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["session_id"])' "$tmp/fresh.json")
python3 - "$tmp/fresh.json" <<'PY'
import json,sys
assert 'The indigo tern watches six small planets.' in json.load(open(sys.argv[1]))['result']
PY
(
  cd "$home"
  claude -p --output-format json --tools '' --model haiku --resume "$session" '/compact' > "$tmp/compact.json"
  claude -p --output-format json --tools '' --model haiku --resume "$session" "$ask" > "$tmp/after-compact.json"
)
python3 - "$tmp/after-compact.json" <<'PY'
import json,sys
assert 'The indigo tern watches six small planets.' in json.load(open(sys.argv[1]))['result']
PY
(
  cd "$home/projects/nested"
  claude -p --output-format json --tools '' --model haiku "$ask" > "$tmp/nested.json"
)
python3 - "$tmp/nested.json" <<'PY'
import json,sys
assert 'The indigo tern watches six small planets.' not in json.load(open(sys.argv[1]))['result']
PY
printf 'ok - Claude import survives compaction and stays out of a nested clone\n'
