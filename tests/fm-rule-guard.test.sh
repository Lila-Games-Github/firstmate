#!/usr/bin/env bash
# Exercise real reminder entrypoints against captured and malformed records.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
git -C "$TMP" init -q
mkdir -p "$TMP/bin" "$TMP/state"
touch "$TMP/AGENTS.md"
export FM_ROOT_OVERRIDE=$TMP FM_STATE_OVERRIDE=$TMP/state FM_HOME=$TMP
cat > "$TMP/state/corrections.jsonl" <<'JSON'
{"source_id":"merge-1","quote":"Use the checked merge helper.","action":"merge","repeat_rule":""}
{"source_id":"send-1","quote":"Check whether the steer landed.","action":"send","repeat_rule":""}
{"source_id":"repeat-1","quote":"Route the repeated failure to a fix.","action":"repeat-failure","repeat_rule":""}
{"source_id":"review-1","quote":"Inspect the screenshot.","action":"review","repeat_rule":""}
{"source_id":"merge-2","quote":"Read every green check.","action":"merge","repeat_rule":""}
{"source_id":"merge-3","quote":"Confirm the merged state.","action":"merge","repeat_rule":""}
JSON
test "$("$ROOT/bin/fm-rule-guard.sh" --validate)" = 'records=6 checked=6 invalid=0'
out=$("$ROOT/bin/fm-rule-guard.sh" --command 'gh-axi pr merge 42')
test "$out" = $'Correction for merge: Confirm the merged state.\nCorrection for merge: Read every green check.'
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'gh-axi pr merge 42')"
out=$("$ROOT/bin/fm-rule-guard.sh" --command 'bin/fm-send.sh task hello')
test "$out" = 'Correction for send: Check whether the steer landed.'
out=$("$ROOT/bin/fm-rule-guard.sh" --command 'bin/fm-learning-candidate.sh capture')
test "$out" = 'Correction for repeat-failure: Route the repeated failure to a fix.'
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'git status --short')"
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'echo gh pr merge 42')"
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'printf "%s" bin/fm-send.sh')"
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'bin/fm-review-lessons.py validate')"
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'bin/fm-learning-candidate.sh list')"
rm -f "$TMP/state/.correction-reminders.json"
if "$ROOT/bin/fm-pr-merge.sh" invalid > "$TMP/merge.out" 2> "$TMP/merge.err"; then
  echo 'expected invalid merge request rejection' >&2
  exit 1
fi
grep -q 'Correction for merge: Confirm the merged state.' "$TMP/merge.err"
if "$ROOT/bin/fm-send.sh" > "$TMP/send.out" 2> "$TMP/send.err"; then
  echo 'expected missing send target rejection' >&2
  exit 1
fi
grep -q 'Correction for send: Check whether the steer landed.' "$TMP/send.err"
if "$ROOT/bin/fm-learning-candidate.sh" capture > "$TMP/repeat.out" 2> "$TMP/repeat.err"; then
  echo 'expected invalid candidate request rejection' >&2
  exit 1
fi
grep -q 'Correction for repeat-failure: Route the repeated failure to a fix.' "$TMP/repeat.err"
rm -f "$TMP/state/.correction-reminders.json"
printf '%s\n' '{"tool_name":"Bash","tool_input":{"command":"gh pr merge 42"}}' \
  | "$ROOT/bin/fm-rule-guard.sh" --claude > "$TMP/hook.json"
jq -e '.hookSpecificOutput.hookEventName == "PreToolUse" and (.hookSpecificOutput.additionalContext | contains("Confirm the merged state."))' "$TMP/hook.json" >/dev/null
printf '%s\n' '{"tool_name":"mcp__some_service__send_message","tool_input":{"text":"hello"}}' \
  | "$ROOT/bin/fm-rule-guard.sh" --claude > "$TMP/hook.json"
jq -e '.hookSpecificOutput.additionalContext | contains("Check whether the steer landed.")' "$TMP/hook.json" >/dev/null
printf '%s\n' '{"tool_name":"Bash","tool_input":{"command":"git status --short"}}' \
  | "$ROOT/bin/fm-rule-guard.sh" --claude > "$TMP/hook.json"
test ! -s "$TMP/hook.json"
printf '%s\n' 'invalid json' >> "$TMP/state/corrections.jsonl"
if "$ROOT/bin/fm-rule-guard.sh" --validate > "$TMP/bad.out" 2> "$TMP/bad.err"; then
  echo 'expected malformed capture rejection' >&2
  exit 1
fi
test "$(cat "$TMP/bad.out")" = 'records=6 checked=7 invalid=1'
printf '%s\n' '{"source_id":"empty","quote":"bad","action":"  "}' >> "$TMP/state/corrections.jsonl"
"$ROOT/bin/fm-rule-guard.sh" --startup-stats --advance-start > "$TMP/first-start.out"
grep -Eq '^correction reminders: checked=8 invalid=2 matched=[0-9]+ shown=[0-9]+ since last start$' "$TMP/first-start.out"
rm -f "$TMP/state/.correction-reminders.json"
out=$("$ROOT/bin/fm-rule-guard.sh" --command 'gh pr merge 42')
test "$out" = $'Correction for merge: Confirm the merged state.\nCorrection for merge: Read every green check.'
test "$("$ROOT/bin/fm-rule-guard.sh" --startup-stats)" = \
  'correction reminders: checked=8 invalid=2 matched=3 shown=2 since last start'
test "$("$ROOT/bin/fm-rule-guard.sh" --startup-stats)" = \
  'correction reminders: checked=8 invalid=2 matched=3 shown=2 since last start'
test "$("$ROOT/bin/fm-rule-guard.sh" --startup-stats --advance-start)" = \
  'correction reminders: checked=8 invalid=2 matched=3 shown=2 since last start'
test "$("$ROOT/bin/fm-rule-guard.sh" --startup-stats --advance-start)" = \
  'correction reminders: checked=8 invalid=2 matched=0 shown=0 since last start'
mv "$TMP/state/corrections.jsonl" "$TMP/state/corrections.saved"
mkdir "$TMP/state/corrections.jsonl"
test -z "$("$ROOT/bin/fm-rule-guard.sh" --command 'gh pr merge 42')"
grep -q 'correction reminder unavailable:' "$TMP/state/correction-reminder-errors.log"
echo 'ok - reminder guard retains valid rows, counts bad rows and emissions, and logs unreadable input'
