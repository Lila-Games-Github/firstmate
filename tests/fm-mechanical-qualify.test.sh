#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
LAB=$(mktemp -d)
trap 'rm -rf "$LAB"' EXIT
SUITE="$ROOT/docs/mechanical-qualification.json"
SCRIPT="$ROOT/bin/fm-mechanical-qualify.py"
SCANNER="$ROOT/bin/fm_openrouter_secret_scan.py"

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
    --provider openrouter \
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

printf '%s\n' 'Contact maintainer@example.org about private code.' > "$LAB/clean-brief.md"
python3 "$SCANNER" "$LAB/clean-brief.md" || fail 'clean brief with email was refused'
printf '%s\n' 'API_TOKEN=ghp_FAKEEXAMPLE1234567890' > "$LAB/bad-brief.md"
if python3 "$SCANNER" "$LAB/bad-brief.md" 2> "$LAB/scan.err"; then
  fail 'credential brief was accepted'
fi
grep -q 'bad-brief.md:1: ' "$LAB/scan.err" || fail 'credential brief location was missing'
if grep -q 'ghp_FAKE' "$LAB/scan.err"; then
  fail 'credential value was printed in refusal'
fi
for secret_line in \
  'Authorization: Bearer fakeBearerCredential123' \
  'AWS_KEY=AKIAFAKEFAKEFAKEFAKE' \
  'DATABASE_DSN=postgres://fake:password@localhost/db' \
  '-----BEGIN RSA PRIVATE KEY-----'; do
  printf '%s\n' "$secret_line" > "$LAB/credential-variant.md"
  if python3 "$SCANNER" "$LAB/credential-variant.md" 2> "$LAB/variant.err"; then
    fail "credential variant was accepted"
  fi
done
printf '%s\n' '```dotenv' 'NORMAL_VALUE=private' '```' > "$LAB/dotenv-brief.md"
if python3 "$SCANNER" "$LAB/dotenv-brief.md" 2> "$LAB/dotenv.err"; then
  fail '.env contents were accepted'
fi
grep -q 'dotenv-brief.md:2: .env content' "$LAB/dotenv.err" || fail '.env content location was missing'
printf '%s\n' '# .env.local' 'NORMAL_VALUE=private' > "$LAB/dotenv-heading.md"
if python3 "$SCANNER" "$LAB/dotenv-heading.md" 2> "$LAB/dotenv-heading.err"; then
  fail 'labeled .env contents were accepted'
fi

python3 - "$SUITE" "$LAB/openrouter-bad.json" "$LAB/openrouter-clean.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
s["cases"][0]["input"] += " API_TOKEN=ghp_FAKEEXAMPLE1234567890. Contact maintainer@example.org."
json.dump(s, open(sys.argv[2], "w", encoding="utf-8"))
s["cases"][0]["input"] = s["cases"][0]["input"].replace(" API_TOKEN=ghp_FAKEEXAMPLE1234567890.", "")
json.dump(s, open(sys.argv[3], "w", encoding="utf-8"))
PY
cat > "$LAB/no-call-transport" <<SH
#!/usr/bin/env bash
touch '$LAB/transport-called'
exit 1
SH
chmod +x "$LAB/no-call-transport"
if python3 "$SCRIPT" run --cases "$LAB/openrouter-bad.json" --transport "$LAB/no-call-transport" \
  --incumbent incumbent --candidate openrouter/deepseek/deepseek-v4.1-flash \
  --max-usd .6 --max-call-usd .05 --max-seconds 60 --min-improvement 20 --min-sample 6 \
  --output "$LAB/openrouter-bad-result.json" 2> "$LAB/openrouter-bad.err"; then
  fail 'credential trial case was accepted'
fi
grep -q 'count-events input line 1: OpenRouter credential scan refused' "$LAB/openrouter-bad.err" || fail 'credential trial refusal omitted case and line'
[ ! -e "$LAB/transport-called" ] || fail 'credential trial called transport before refusal'
python3 "$SCRIPT" run --cases "$LAB/openrouter-clean.json" --transport "$LAB/transport" \
  --incumbent incumbent --candidate openrouter/deepseek/deepseek-v4.1-flash \
  --max-usd .6 --max-call-usd .05 --max-seconds 60 --min-improvement 20 --min-sample 6 \
  --output "$LAB/openrouter-clean-result.json" > "$LAB/openrouter-clean.stdout"
check "$LAB/openrouter-clean-result.json" do-not-recommend

cat > "$LAB/token-transport" <<EOF
#!/usr/bin/env python3
import json, sys
request = json.load(sys.stdin)
provider, side = request["profile"].split(":")
fixture = json.load(open("$ROOT/tests/fixtures/mechanical-token-usage.json", encoding="utf-8"))
suite = json.load(open("$SUITE", encoding="utf-8"))
expected = next(case["expected"] for case in suite["cases"] if case["id"] == request["case_id"])
record = fixture["providers"][provider]
response = {"status": expected["status"], "result": expected.get("result", ""),
            "reason": expected.get("reason_contains", ""), "model": record["model"],
            "usage": record[side] if side in record else record["candidate"]}
if side == "missing-price":
    response["model"] = fixture["missing_price_model"]
if side == "missing-tokens":
    response["usage"] = {"input_tokens": 1000}
print(json.dumps(response))
EOF
chmod +x "$LAB/token-transport"

python3 - "$ROOT/tests/fixtures/mechanical-token-usage.json" <<'PY'
import json, sys
fixture = json.load(open(sys.argv[1], encoding="utf-8"))
assert fixture["source_count"] == len(fixture["providers"]) == 3
PY
for provider in codex claude playbot; do
  python3 "$SCRIPT" run --cases "$SUITE" --transport "$LAB/token-transport" \
    --incumbent "$provider:incumbent" --candidate "$provider:candidate" \
    --provider "$provider" --account fixture --max-usd 1 --max-call-usd .1 \
    --max-seconds 60 --min-improvement 20 --min-sample 6 \
    --output "$LAB/$provider.json" > "$LAB/$provider.stdout"
  python3 - "$LAB/$provider.json" "$provider" <<'PY'
import json, math, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
provider = sys.argv[2]
assert r["recommendation"] == "recommend" and r["completed_calls"] == 12, r
assert r["source_count"] == r["observed_case_count"] == len(r["cases"]) == 6, r
per_call = {"codex": (0.00805, 0.004025), "claude": (0.0704, 0.0352),
            "playbot": (0.009175, 0.0045875)}[provider]
for row in r["cases"]:
    for side, expected_usd in zip(("incumbent", "candidate"), per_call):
        call = row[side]
        assert call["price_as_of"] == "2026-12-08" and call["model"] and call["usage"]
        assert math.isclose(call["usd"], expected_usd) and call["usd"] <= r["criteria"]["max_call_usd"]
assert math.isclose(r["spent_usd"], sum(row[side]["usd"] for row in r["cases"] for side in ("incumbent", "candidate")))
PY
done

python3 "$SCRIPT" run --cases "$SUITE" --transport "$LAB/token-transport" \
  --incumbent claude:incumbent --candidate claude:candidate \
  --provider claude --account fixture --max-usd 1 --max-call-usd .06 \
  --max-seconds 60 --min-improvement 20 --min-sample 6 \
  --output "$LAB/priced-overrun.json" > "$LAB/priced-overrun.stdout"
python3 - "$LAB/priced-overrun.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1], encoding="utf-8"))
assert r["recommendation"] == "inconclusive" and r["completed_calls"] == 1
assert "overrun" in r["reason"] and r["cases"][0]["incumbent"]["usd"] == 0.0704
PY

for bad in missing-price missing-tokens; do
  python3 "$SCRIPT" run --cases "$SUITE" --transport "$LAB/token-transport" \
    --incumbent codex:incumbent --candidate "codex:$bad" \
    --provider codex --account fixture --max-usd 1 --max-call-usd .1 \
    --max-seconds 60 --min-improvement 20 --min-sample 6 \
    --output "$LAB/$bad.json" > "$LAB/$bad.stdout"
done
python3 - "$LAB/missing-price.json" "$LAB/missing-tokens.json" <<'PY'
import json, sys
price, tokens = (json.load(open(path, encoding="utf-8")) for path in sys.argv[1:])
assert price["recommendation"] == tokens["recommendation"] == "inconclusive"
assert "unpriced-model: price entry unavailable" in price["reason"]
assert "cached_input_tokens token count unavailable" in tokens["reason"]
assert price["completed_calls"] == tokens["completed_calls"] == 1
PY

printf 'PASS: six authoritative cases, three token fixtures, OpenRouter credential preflight, missing price and usage refusals, budget and overrun\n'
