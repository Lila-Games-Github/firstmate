#!/usr/bin/env bash
# Exercise public rule registration, cross-verb holds, decisions, and signal attribution.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
tool="$ROOT/bin/fm-rule-tradeoffs.py"
cat > "$TMP/old.json" <<'JSON'
{"id":"limit-parallel","verb":"spawn","instruction":"Limit concurrent local suites","prevents":"workstation overload","signal":"local_overload","spends":[],"protects":["workstation_load"]}
JSON
cat > "$TMP/new.json" <<'JSON'
{"id":"full-before-push","verb":"push","instruction":"Run full suite before each push","prevents":"slow pull requests","signal":"slow_pr","spends":["workstation_load"],"protects":["landing_time"]}
JSON
python3 "$tool" --home "$TMP/home" propose --input "$TMP/old.json" > "$TMP/old.out"
python3 "$tool" --home "$TMP/home" propose --input "$TMP/new.json" > "$TMP/held.out"
python3 - "$TMP/held.out" "$TMP/home/data/rules/registry.json" <<'PY'
import json,sys
held=json.load(open(sys.argv[1]))
registry=json.load(open(sys.argv[2]))
assert held['status']=='held' and held['rule']['verb']=='push'
assert len(held['older_rules'])==1 and held['older_rules'][0]['verb']=='spawn'
assert len(registry['rules'])==1 and len(registry['proposals'])==1
PY
python3 "$tool" --home "$TMP/home" decide --id full-before-push --choice approve --source 'owner-answer:2026-12-01:tradeoff-1' > "$TMP/approved.out"
if python3 "$tool" --home "$TMP/home" decide --id full-before-push --choice approve --source 'owner-answer:2026-12-01:tradeoff-1' > "$TMP/repeat.out" 2> "$TMP/repeat.err"; then
  echo 'duplicate product-owner decision accepted' >&2; exit 1
fi
grep -q 'no pending proposal' "$TMP/repeat.err"
python3 "$tool" --home "$TMP/home" observe --id overload-1 --signal local_overload --source 'suite-monitor:seven-local-suites' > "$TMP/report.out"
python3 "$tool" --home "$TMP/home" observe --id overload-1 --signal local_overload --source 'suite-monitor:seven-local-suites' > "$TMP/no-repeat.out"
python3 - "$TMP/report.out" "$TMP/no-repeat.out" <<'PY'
import json,sys
first=json.load(open(sys.argv[1]))
again=json.load(open(sys.argv[2]))
assert first['observations']==1 and first['watches']==1 and len(first['reports'])==1
assert first['reports'][0]['change']=='full-before-push'
assert first['reports'][0]['older_rule']=='limit-parallel'
assert again['reports']==[]
PY
python3 - "$TMP/home/data/rules/registry.json" "$TMP/events.jsonl" <<'PY'
import datetime as dt,json,sys
registry=json.load(open(sys.argv[1]))
watch=registry['watches'][0]
start=dt.datetime.fromisoformat(watch['start'])
with open(sys.argv[2],'w') as out:
    for ident,when in [('within',start+dt.timedelta(days=6)),('expired',start+dt.timedelta(days=7))]:
        out.write(json.dumps({'id':ident,'signal':'local_overload','at':when.isoformat(),'source':'monitor'})+'\n')
PY
python3 "$tool" --home "$TMP/home" check --observations "$TMP/events.jsonl" > "$TMP/batch.out"
python3 - "$TMP/batch.out" <<'PY'
import json,sys
data=json.load(open(sys.argv[1]))
assert data['observations']==2 and len(data['reports'])==1
assert data['reports'][0]['observation']['id']=='within'
PY
python3 "$tool" --home "$TMP/home" list > "$TMP/list.out"
python3 - "$TMP/list.out" <<'PY'
import json,sys
data=json.load(open(sys.argv[1]))
assert len(data['reports'])==2 and len(data['decisions'])==1
PY
python3 "$tool" --home "$TMP/rejected" propose --input "$TMP/old.json" > /dev/null
python3 "$tool" --home "$TMP/rejected" propose --input "$TMP/new.json" > /dev/null
python3 "$tool" --home "$TMP/rejected" decide --id full-before-push --choice reject --source 'owner-answer:reject' > "$TMP/rejected.out"
if python3 "$tool" --home "$TMP/rejected" propose --input "$TMP/new.json" > /dev/null 2> "$TMP/repropose.err"; then
  echo 'rejected rule id was reused for a second decision' >&2; exit 1
fi
grep -q 'rule id already used' "$TMP/repropose.err"
cat > "$TMP/bad.json" <<'JSON'
{"id":"bad","verb":"push","instruction":"Bad","prevents":"bad","signal":"bad","spends":["unbounded_ram"],"protects":[]}
JSON
if python3 "$tool" --home "$TMP/home" propose --input "$TMP/bad.json" > "$TMP/bad.out" 2> "$TMP/bad.err"; then
  echo 'unknown shared limit accepted' >&2; exit 1
fi
grep -q 'fixed shared limits' "$TMP/bad.err"
printf '%s\n' '{"id":"bad-event","signal":"local_overload","at":"not-a-time","source":"monitor"}' > "$TMP/bad-events.jsonl"
if python3 "$tool" --home "$TMP/home" check --observations "$TMP/bad-events.jsonl" > "$TMP/bad-events.out" 2> "$TMP/bad-events.err"; then
  echo 'bad signal timestamp accepted' >&2; exit 1
fi
grep -q 'invalid observation line 1' "$TMP/bad-events.err"
mkdir -p "$TMP/bad-home/data/rules"
printf '%s\n' '{"rules":[]}' > "$TMP/bad-home/data/rules/registry.json"
if python3 "$tool" --home "$TMP/bad-home" list > "$TMP/bad-registry.out" 2> "$TMP/bad-registry.err"; then
  echo 'bad registry accepted' >&2; exit 1
fi
grep -q 'invalid registry shape' "$TMP/bad-registry.err"
test "$(python3 - "$TMP/home/data/rules/registry.json" <<'PY'
import json,sys
data=json.load(open(sys.argv[1]))
print(len(data['rules']),len(data['proposals']),len(data['decisions']),len(data['watches']),len(data['reported']),len(data['reports']))
PY
)" = '2 0 1 1 2 2'
echo 'ok - 2 rules, 1 decision, 1 watch, 2 returning-signal reports; bad rule, event, and registry rejected'
