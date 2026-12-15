#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
home=$work/home
mkdir -p "$home/config"
cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"id":"mechanical","when":"bounded text edits","use":[{"harness":"codex","model":"old","provider":"openai"},{"harness":"codex","model":"old","provider":"openai"}]},{"id":"judgement","when":"diagnosis","use":{"harness":"codex","model":"old","provider":"openai"}}]}
JSON
cat > "$work/transport" <<EOF
#!/usr/bin/env python3
import json, sys
request=json.load(sys.stdin)
suite=json.load(open("$root/docs/mechanical-qualification.json"))
case=next(row for row in suite["cases"] if row["id"]==request["case_id"])
expected=case["expected"]
print(json.dumps({"status":expected["status"],"result":expected.get("result",""),"reason":expected.get("reason_contains",""),"usd":0.05 if request["profile"]=="old" else 0.025}))
EOF
chmod +x "$work/transport"
python3 "$root/bin/fm-mechanical-qualify.py" run --cases "$root/docs/mechanical-qualification.json" --transport "$work/transport" --incumbent old --candidate new --provider openai --account approved --max-usd 1 --max-call-usd 0.1 --max-seconds 20 --min-improvement 10 --min-sample 6 --output "$work/result.json" | grep -q '"recommendation": "recommend"'
tool=$root/bin/fm-model-adopt.py
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "disabled"'
python3 - "$home" <<'PY'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1])/"config/model-adoption.json"
p.write_text(json.dumps({"schema":1,"enabled":True,"mechanical_profiles":[{"rule_id":"mechanical","profile_index":0,"scope":"mechanical-only"}],"eligible":[{"provider":"openai","account":"approved"}],"max_evaluation_usd":1,"min_interval_days":1,"probation_days":7}))
PY
python3 "$tool" review --home "$home" --result "$work/result.json" --rule judgement | grep -q '"status": "recommendation"'
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "frequency-limit"'
python3 - "$work/result.json" <<'PY'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1]); r=json.loads(p.read_text()); r["candidate"]="newer"; p.write_text(json.dumps(r))
PY
# The review frequency applies to both recommendations and automatic changes.
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "frequency-limit"'
python3 - "$home" <<'PY'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1])/"data/model-adoption/state.json"
s=json.loads(p.read_text()); s["last_reviewed_at"]="2000-01-01T00:00:00+00:00"; p.write_text(json.dumps(s))
PY
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "adopted"'
python3 - "$home" "$work" <<'PY'
import json, pathlib, sys
h=pathlib.Path(sys.argv[1]); w=pathlib.Path(sys.argv[2])
c=json.loads((h/"config/crew-dispatch.json").read_text())
assert c["rules"][0]["use"][0]["model"]=="newer"
assert c["rules"][0]["use"][1]["model"]=="old"
assert c["rules"][1]["use"]["model"]=="old"
s=json.loads((h/"data/model-adoption/state.json").read_text())
(w/"event.json").write_text(json.dumps({"revision":s["active"]["adopted_revision"],"kind":"infrastructure","verified":True,"model_attributable":False}))
PY
python3 "$tool" event --home "$home" --event "$work/event.json" | grep -q '"status": "suspended"'
cat > "$work/reconciled.json" <<'JSON'
{"kind":"reconciled","verified":true}
JSON
python3 "$tool" event --home "$home" --event "$work/reconciled.json" | grep -q '"status": "reconciled"'
python3 - "$home" "$work" <<'PY'
import json, pathlib, sys
h=pathlib.Path(sys.argv[1]); w=pathlib.Path(sys.argv[2]); s=json.loads((h/"data/model-adoption/state.json").read_text())
assert json.loads((h/"config/crew-dispatch.json").read_text())["rules"][0]["use"][0]["model"]=="newer"
(w/"event.json").write_text(json.dumps({"revision":s["active"]["adopted_revision"],"kind":"correctness","verified":True,"model_attributable":True}))
PY
python3 "$tool" event --home "$home" --event "$work/event.json" | grep -q '"status": "rolled-back"'
python3 - "$home" <<'PY'
import json, pathlib, sys
h=pathlib.Path(sys.argv[1]); s=json.loads((h/"data/model-adoption/state.json").read_text())
assert json.loads((h/"config/crew-dispatch.json").read_text())["rules"][0]["use"][0]["model"]=="old"
assert s["quarantine"]
s["suspended"]=False; s["last_reviewed_at"]="2000-01-01T00:00:00+00:00"; s["seen"]={}
(h/"data/model-adoption/state.json").write_text(json.dumps(s))
PY
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "quarantined"'
python3 - "$work/result.json" <<'PY'
import json, pathlib, sys
p=pathlib.Path(sys.argv[1]); r=json.loads(p.read_text()); r["new_evidence"]="repeat trial"; p.write_text(json.dumps(r))
PY
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "adopted"'
python3 - "$home" "$work" <<'PY'
import json, pathlib, sys
h=pathlib.Path(sys.argv[1]); w=pathlib.Path(sys.argv[2]); p=h/"config/crew-dispatch.json"
c=json.loads(p.read_text()); c["manual_note"]="later edit"; p.write_text(json.dumps(c))
s=json.loads((h/"data/model-adoption/state.json").read_text())
(w/"event.json").write_text(json.dumps({"revision":s["active"]["adopted_revision"],"kind":"capability","verified":True,"model_attributable":True}))
PY
python3 "$tool" event --home "$home" --event "$work/event.json" | grep -q '"status": "manual-change-preserved"'
python3 - "$home" <<'PY'
import json, pathlib, sys
c=json.loads((pathlib.Path(sys.argv[1])/"config/crew-dispatch.json").read_text())
assert c["manual_note"]=="later edit" and c["rules"][0]["use"][0]["model"]=="newer"
PY
python3 "$tool" event --home "$home" --event "$work/reconciled.json" | grep -q '"status": "reconciled"'
python3 - "$home" "$work/result.json" <<'PY'
import json, pathlib, sys
h=pathlib.Path(sys.argv[1]); p=pathlib.Path(sys.argv[2]); c=json.loads((h/"config/crew-dispatch.json").read_text())
c["rules"][0]["use"][0]["model"]="old"; (h/"config/crew-dispatch.json").write_text(json.dumps(c))
r=json.loads(p.read_text()); r["recommendation"]="do-not-recommend"; r["candidate"]="rejected"; r["cases"][0]["candidate"]["pass"]=False; p.write_text(json.dumps(r))
s=json.loads((h/"data/model-adoption/state.json").read_text()); s["last_reviewed_at"]="2000-01-01T00:00:00+00:00"; (h/"data/model-adoption/state.json").write_text(json.dumps(s))
PY
python3 "$tool" review --home "$home" --result "$work/result.json" --rule mechanical | grep -q '"status": "rejected"'
python3 - "$home" <<'PY'
import json, pathlib, sys
h=pathlib.Path(sys.argv[1]); c=json.loads((h/"config/crew-dispatch.json").read_text()); s=json.loads((h/"data/model-adoption/state.json").read_text())
assert c["rules"][0]["use"][0]["model"]=="old" and any("rejected" in k for k in s["quarantine"])
PY
echo 'fm-model-adopt: pass'
