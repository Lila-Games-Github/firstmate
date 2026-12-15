#!/usr/bin/env bash
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
export FM_HOME="$TMP/home"
mkdir -p "$FM_HOME/state" "$FM_HOME/data/et-72" "$FM_HOME/config"
TOOL="$ROOT/bin/fm-high-ticket-sweep.py"
"$TOOL" arm --project frogpile --owner owner --repository /repo/frogpile --interval 86400 > "$TMP/arm.out"
[ -f "$FM_HOME/state/high-ticket-sweep.check-trust" ]
"$FM_HOME/state/high-ticket-sweep.check.sh" > "$TMP/first"
"$FM_HOME/state/high-ticket-sweep.check.sh" > "$TMP/second"
[ "$(wc -l < "$TMP/first")" -eq 1 ]
[ ! -s "$TMP/second" ]
"$TOOL" request > "$TMP/ondemand"
[ "$(wc -l < "$TMP/ondemand")" -eq 1 ]
cat > "$FM_HOME/state/et-72.meta" <<'EOF'
kind=ship
project=/repo/frogpile
EOF
cat > "$FM_HOME/data/et-72/brief.md" <<'EOF'
Implement ET-72.
EOF
cat > "$TMP/pages.json" <<'EOF'
{"project":"frogpile","source_count":9,"pages":[{"project":"frogpile","requested_cursor":null,"next_cursor":"b","cards":[{"id":"ET-72","assignee":"owner","priority":"High","completed":false},{"id":"ET-720","assignee":"owner","priority":"High","completed":false},{"id":"ET-721","assignee":"owner","priority":"Urgent","completed":false},{"id":"ET-722","assignee":"owner","priority":"High","completed":true}]},{"project":"frogpile","requested_cursor":"b","next_cursor":null,"cards":[{"id":"ET-723","assignee":"other","priority":"High","completed":false},{"id":"ET-724","assignee":"owner","priority":"High","completed":false},{"id":"ET-725","assignee":"owner","priority":"High","completed":false},{"id":"ET-726","assignee":"owner","priority":"High","completed":false},{"id":"ET-727","assignee":"owner","priority":"High","completed":false,"reopened":true},{"id":"ET-720","assignee":"owner","priority":"High","completed":false}]}]}
EOF
cat > "$TMP/evidence.json" <<'EOF'
{"prs_complete":true,"handoffs_complete":true,"prs":[{"state":"open","title":"Fix ET-721","body":""},{"state":"stale","title":"Old ET-726 work","body":""}],"handoffs":[{"ticket_id":"ET-725","state":"queued"}]}
EOF
"$TOOL" analyze --pages "$TMP/pages.json" --evidence "$TMP/evidence.json" > "$TMP/result"
python3 - "$TMP/result" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]))
assert r['pages']==2 and r['cards']==9 and r['task_records']==1,r
assert r['covered']==['ET-72','ET-721','ET-725'],r
assert r['uncovered']==['ET-720','ET-724','ET-727'],r
assert r['uncertain']==['ET-726'],r
PY
python3 - "$TMP/pages.json" "$TMP/truncated.json" <<'PY'
import json,sys
p=json.load(open(sys.argv[1]))
p['pages'].pop()
json.dump(p,open(sys.argv[2],'w'))
PY
if "$TOOL" analyze --pages "$TMP/truncated.json" --evidence "$TMP/evidence.json" > "$TMP/bad.out" 2> "$TMP/bad.err"; then
  echo 'truncated page accepted' >&2; exit 1
fi
grep -q 'unfinished pagination' "$TMP/bad.err"
python3 - "$TMP/pages.json" "$TMP/discontinuous.json" "$TMP/connector-failure.json" <<'PY'
import json,sys
p=json.load(open(sys.argv[1]));p['pages'][1]['requested_cursor']='wrong'
json.dump(p,open(sys.argv[2],'w'))
open(sys.argv[3],'w').write('{"error":"connector unavailable"}\n')
PY
for bad in discontinuous connector-failure; do
  if "$TOOL" analyze --pages "$TMP/$bad.json" --evidence "$TMP/evidence.json" > "$TMP/$bad.out" 2> "$TMP/$bad.err"; then
    echo "$bad input accepted" >&2; exit 1
  fi
done
python3 - "$TMP/evidence.json" "$TMP/incomplete.json" <<'PY'
import json,sys
p=json.load(open(sys.argv[1]));p['handoffs_complete']=False
json.dump(p,open(sys.argv[2],'w'))
PY
"$TOOL" analyze --pages "$TMP/pages.json" --evidence "$TMP/incomplete.json" > "$TMP/incomplete.out"
python3 - "$TMP/incomplete.out" <<'PY'
import json,sys
r=json.load(open(sys.argv[1]));assert not r['uncovered'] and len(r['uncertain'])==4,r
PY
"$TOOL" disarm > "$TMP/disarm"
[ ! -e "$FM_HOME/state/high-ticket-sweep.check-trust" ]
