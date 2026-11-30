#!/usr/bin/env bash
# Record-only scanner interface regression, including cursor and bad input.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/state"
cat > "$TMP/bin/claude" <<'SH'
#!/usr/bin/env bash
printf 'call\n' >> "$FM_TEST_MODEL_LOG"
printf '%s\n' '[{"id":0,"action":"merge","repeat_rule":"use helper"},{"id":1,"action":"review","repeat_rule":""}]'
SH
chmod +x "$TMP/bin/claude"
cat > "$TMP/transcript.jsonl" <<'JSON'
{"type":"user","origin":{"kind":"human"},"uuid":"human-1","timestamp":"2026-11-27T10:00:00Z","message":{"content":"You merged raw again. Use the helper."}}
{"type":"user","timestamp":"2026-11-27T10:01:00Z","message":{"content":[{"type":"tool_result","content":"=== BEGIN ARTIFACT COMMENTS abcd1234\n  [the user (owner), sent to you — 2026-11-27T10:01]\n      abcd1234| The border is missing\n  [Claude (via the user) — 2026-11-27T10:02]\n      abcd1234| Okay"}]}}
{"type":"user","timestamp":"2026-11-27T10:02:00Z","message":{"content":[{"type":"tool_result","content":"some ordinary tool output"}]}}
JSON
export FM_TEST_MODEL_LOG="$TMP/model.log"
PATH="$TMP/bin:$PATH" "$ROOT/bin/fm-correction-scan.py" \
  --transcript "$TMP/transcript.jsonl" --state "$TMP/state" > "$TMP/result"
python3 - "$TMP/state/corrections.jsonl" <<'PY'
import json,sys
records=[json.loads(x) for x in open(sys.argv[1])]
assert len(records)==2,records
assert [x['quote'] for x in records]==['You merged raw again. Use the helper.','The border is missing'],records
assert records[0]['repeat_rule']=='use helper',records
PY
test "$(wc -l < "$TMP/model.log")" -eq 1
PATH="$TMP/bin:$PATH" "$ROOT/bin/fm-correction-scan.py" \
  --transcript "$TMP/transcript.jsonl" --state "$TMP/state" > "$TMP/repeat"
test "$(wc -l < "$TMP/model.log")" -eq 1
test "$(wc -l < "$TMP/state/corrections.jsonl")" -eq 2
printf '%s\n' 'this is not JSON' >> "$TMP/transcript.jsonl"
if PATH="$TMP/bin:$PATH" "$ROOT/bin/fm-correction-scan.py" \
  --transcript "$TMP/transcript.jsonl" --state "$TMP/state" > "$TMP/bad.out" 2> "$TMP/bad.err"; then
  echo 'expected malformed transcript rejection' >&2
  exit 1
fi
grep -q 'invalid transcript row at byte' "$TMP/bad.err"
test "$(wc -l < "$TMP/state/corrections.jsonl")" -eq 2
echo 'ok - correction scanner records verbatim attributed text, resumes, and rejects malformed input'
