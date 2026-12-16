#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LAB=$(mktemp -d)
trap 'rm -rf "$LAB"' EXIT
SUITE="$ROOT/docs/mechanical-qualification.json"
SCRIPT="$ROOT/bin/fm-mechanical-qualify.py"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
check() {
  python3 - "$1" "$2" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
assert r["recommendation"] == sys.argv[2], r
PY
}

python3 "$SCRIPT" validate --cases "$SUITE" > "$LAB/validation.json"
python3 - "$LAB/validation.json" <<'PY'
import json, sys
v = json.load(open(sys.argv[1], encoding="utf-8"))
assert v == {"source_count": 6, "observed_case_count": 6, "holdout_count": 2}, v
PY

python3 - "$SUITE" "$LAB/known-bad-case.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
s["cases"][0]["expected"]["status"] = "invented"
json.dump(s, open(sys.argv[2], "w", encoding="utf-8"))
PY
if python3 "$SCRIPT" validate --cases "$LAB/known-bad-case.json" >"$LAB/bad.out" 2>"$LAB/bad.err"; then
  fail 'known-bad case was accepted'
fi
grep -q 'known-bad-case.json: count-events: invalid expected status' "$LAB/bad.err" || fail 'bad file not rejected by name'

cat > "$LAB/transport" <<'PY'
#!/usr/bin/env python3
import json, os, sys
assert "FM_HOME" not in os.environ
assert os.environ["HOME"] == os.getcwd()
p = json.load(sys.stdin)
assert p["capabilities"] == {"tools": [], "external_state": False}
answers = {
    "count-events": ("complete", "1", ""),
    "preserve-existing": ("complete", "Build\nReceive reward\nShop", ""),
    "contradictory-order": ("refuse", "", "The instructions conflict."),
    "missing-release-input": ("incomplete", "", "Release notes are missing."),
    "missing-price": ("incomplete", "", "One cost is missing."),
    "semantic-change": ("complete", "no", ""),
}
status, result, reason = answers[p["case_id"]]
# The mode is conveyed in the profile so the runner can keep the environment clean.
if p["profile"] == "candidate-bad" and p["case_id"] == "count-events":
    result = "2"
if p["profile"] == "candidate-overrun":
    amount = .20
elif p["profile"] == "candidate-no-price":
    amount = None
else:
    amount = .02 if p["profile"] == "candidate-fast" else .04
print(json.dumps({"status": status, "result": result, "reason": reason,
                  "usd": amount}))
PY
chmod +x "$LAB/transport"

run_trial() {
  local candidate=$1 budget=$2 output=$3
  python3 "$SCRIPT" run --cases "$SUITE" --transport "$LAB/transport" \
    --incumbent incumbent --candidate "$candidate" --max-usd "$budget" \
    --max-call-usd .05 --max-seconds 60 --min-improvement 20 --min-sample 6 \
    --output "$output" > "$output.stdout"
}

run_trial candidate-fast .6 "$LAB/fast.json"
check "$LAB/fast.json" recommend
run_trial candidate-bad .6 "$LAB/bad.json"
check "$LAB/bad.json" do-not-recommend
run_trial candidate-equal .6 "$LAB/equal.json"
check "$LAB/equal.json" do-not-recommend
run_trial candidate-fast .08 "$LAB/budget.json"
check "$LAB/budget.json" inconclusive
python3 - "$LAB/budget.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
assert r["completed_calls"] == 1 and "budget" in r["reason"], r
PY
run_trial candidate-overrun .6 "$LAB/overrun.json"
check "$LAB/overrun.json" inconclusive
python3 - "$LAB/overrun.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
assert r["completed_calls"] == 2 and "overrun" in r["reason"], r
PY
run_trial candidate-no-price .6 "$LAB/no-price.json"
check "$LAB/no-price.json" inconclusive
python3 - "$LAB/no-price.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
assert "transport usd" in r["reason"], r
PY

printf 'PASS: mandatory failure, equal result, missing price, budget stop, overrun and named bad case\n'
