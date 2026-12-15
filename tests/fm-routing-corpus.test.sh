#!/usr/bin/env bash
# Exercise the routing corpus evaluator through its public CLI.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$ROOT/bin/fm-routing-corpus.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
cp "$ROOT/tests/fixtures/routing-corpus-rules.json" "$TMP/rules.json"
cp "$ROOT/tests/fixtures/routing-corpus.json" "$TMP/corpus.json"

"$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" > "$TMP/out"
grep -q 'fixture result: source_cases=12 observed_cases=12 accurate=12 ambiguous=0 errors=0' "$TMP/out"

python3 - "$TMP/rules.json" <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p));d['rules'][0]['when'] += ' Revised.'
open(p,'w').write(json.dumps(d))
PY
if "$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" > "$TMP/out" 2> "$TMP/err"; then
  echo 'FAIL: changed rule wording passed' >&2; exit 1
fi
grep -q 'rule wording changed' "$TMP/err"
cp "$ROOT/tests/fixtures/routing-corpus-rules.json" "$TMP/rules.json"
python3 - "$TMP/corpus.json" <<'PY'
import json,sys
p=sys.argv[1];d=json.load(open(p));d['cases'][0]['expected_rule']='unknown-rule'
open(p,'w').write(json.dumps(d))
PY
if "$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" > "$TMP/out" 2> "$TMP/err"; then
  echo 'FAIL: unknown rule passed' >&2; exit 1
fi
grep -q 'unknown expected rule id' "$TMP/err"
cp "$ROOT/tests/fixtures/routing-corpus.json" "$TMP/corpus.json"
if env -u TYPESAFE_API_KEY "$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" --live > "$TMP/out" 2> "$TMP/err"; then
  echo 'FAIL: live mode ran without key' >&2; exit 1
fi
grep -q 'LIVE COST BEFORE REQUESTS: 12 briefs' "$TMP/out"
grep -q 'live evaluation requires TYPESAFE_API_KEY' "$TMP/err"

# A controlled live transport proves the opt-in path reports actual choices and ambiguity.
mkdir "$TMP/bin"
cat > "$TMP/bin/curl" <<'PY'
#!/usr/bin/env python3
import json,sys
args=sys.argv[1:]; out=args[args.index('-o')+1]
request=json.load(sys.stdin)
choices=list(request['questions']['rule']['criteria'])
choice=choices[0]
probs={key:(1 if key==choice else 0) for key in choices}
response={'model':'jev-controlled-live','answers':{'rule':{'choice':choice,'confidence':0.4,'probabilities':probs}},'usage':{'input_tokens':3000,'output_tokens':60}}
with open(out,'w') as f: json.dump(response,f)
print('200',end='')
PY
chmod +x "$TMP/bin/curl"
cat > "$TMP/bin/quota-axi" <<'SHQ'
#!/bin/sh
printf '%s\n' '{"schemaVersion":5,"generatedAt":"2030-01-01T00:00:00Z","providers":[{"provider":"claude","state":{"status":"fresh"},"quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":80,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.5}}]}}]}'
SHQ
chmod +x "$TMP/bin/quota-axi"
PATH="$TMP/bin:$PATH" TYPESAFE_API_KEY=controlled-test-key "$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" --live > "$TMP/out"
grep -q 'live observation: source_cases=12 observed_cases=12 accurate=1 ambiguous=12 errors=0' "$TMP/out"
PATH="$TMP/bin:$PATH" TYPESAFE_API_KEY=controlled-test-key "$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" --live --record-live "$TMP/recorded.json" > "$TMP/out"
grep -q 'recorded live Choice answers:' "$TMP/out"
python3 - "$TMP/recorded.json" <<'PYREC'
import json,sys
cases=json.load(open(sys.argv[1]))['cases']
assert len(cases)==12
assert all(case['recorded']['confidence']==0.4 for case in cases)
PYREC
python3 - "$TMP/rules.json" <<'PYRULE'
import json,sys
p=sys.argv[1]; d=json.load(open(p)); d['rules'][0]['when'] += ' Changed for live review.'
open(p,'w').write(json.dumps(d))
PYRULE
PATH="$TMP/bin:$PATH" TYPESAFE_API_KEY=controlled-test-key "$TOOL" --config "$TMP/rules.json" --corpus "$TMP/corpus.json" --live --record-live "$TMP/reworded.json" > "$TMP/out" 2> "$TMP/err"
grep -q 'rule wording changed' "$TMP/err"
python3 - "$TMP/rules.json" "$TMP/reworded.json" <<'PYHASH'
import hashlib,json,sys
rules=json.load(open(sys.argv[1]))['rules']; corpus=json.load(open(sys.argv[2]))['cases']
assert corpus[0]['when_sha256']==hashlib.sha256(rules[0]['when'].encode()).hexdigest()
PYHASH
echo 'PASS routing corpus offline, changed wording, unknown ID, and controlled live opt in'
