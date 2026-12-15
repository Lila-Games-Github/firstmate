#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -r "$tmp"' EXIT
mkdir -p "$tmp/home/config" "$tmp/codex" "$tmp/bin"
cat > "$tmp/home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"fixture","use":{"harness":"codex","model":"old","effort":"medium"}},{"when":"other","use":{"harness":"claude","model":"sonnet","effort":"medium"}}],"default":{"harness":"codex","model":"old"},"routing_exceptions":[{"id":"codex-limit","tool":"codex","tested_version":"1.0","limitation":"missing feature","recheck_condition":"tool-version-change"},{"id":"claude-limit","tool":"claude","tested_version":"1.0","limitation":"other missing feature","recheck_condition":"tool-version-change"},{"id":"unversioned","tool":"codex","tested_version":null,"limitation":"unverified behavior","recheck_condition":"tool-version-change"}]}
JSON
cat > "$tmp/codex/models_cache.json" <<'JSON'
{"models":[{"slug":"old","supported_reasoning_levels":[{"effort":"medium"}]}]}
JSON
cat > "$tmp/bin/codex" <<'SHIM'
#!/usr/bin/env bash
cat "$CODEX_TEST_VERSION"
SHIM
chmod +x "$tmp/bin/codex"
cat > "$tmp/bin/claude" <<'SHIM'
#!/usr/bin/env bash
printf '1.0\n'
SHIM
chmod +x "$tmp/bin/claude"
printf '1.0\n' > "$tmp/version"
export FM_HOME="$tmp/home" CODEX_HOME="$tmp/codex" CODEX_TEST_VERSION="$tmp/version" PATH="$tmp/bin:$PATH"
run() { python3 bin/fm-routing-discover.py >/dev/null; }
report="$FM_HOME/data/routing-discovery/report.json"
note="$FM_HOME/data/routing-discovery/note.txt"
run
[ ! -e "$note" ] || { echo 'baseline should have no note' >&2; exit 1; }
jq -e '.sources.codex.observed_count == 1 and .sources.claude.status == "unsupported-discovery" and (.findings | length) == 0 and (.pending_rechecks | keys) == ["unversioned"]' "$report" >/dev/null
python3 - "$CODEX_HOME/models_cache.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data['models'].append({'slug': 'new', 'supported_reasoning_levels': [{'effort': 'medium'}, {'effort': 'high'}]})
data['models'][0]['supported_reasoning_levels'].append({'effort': 'high'})
open(path, 'w').write(json.dumps(data))
PY
run
jq -e '[.findings[] | select(.fact == "new-model" and .model == "new")] | length == 1' "$report" >/dev/null
jq -e '[.findings[] | select(.fact == "new-effort:high" and .model == "old")] | length == 1' "$report" >/dev/null
[ ! -e "$note" ] || { echo 'new model alone should not notify' >&2; exit 1; }
run
jq -e '(.findings | length) == 0' "$report" >/dev/null
[ ! -e "$note" ] || exit 1
printf '2.0\n' > "$tmp/version"
run
jq -e '(.new_rechecks | keys) == ["codex-limit"] and (.pending_rechecks | keys) == ["codex-limit", "unversioned"]' "$report" >/dev/null
[ -e "$note" ] || exit 1
run
jq -e '(.new_rechecks | length) == 0' "$report" >/dev/null
[ ! -e "$note" ] || { echo 'unresolved recheck notified again' >&2; exit 1; }
python3 - "$CODEX_HOME/models_cache.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data['models'] = [m for m in data['models'] if m['slug'] != 'old']
open(path, 'w').write(json.dumps(data))
PY
run
jq -e '[.findings[] | select(.fact == "configured-model-absent" and .model == "old")] | length == 1' "$report" >/dev/null
[ -e "$note" ] || exit 1
cp "$FM_HOME/data/routing-discovery/codex.snapshot.json" "$tmp/last-good.json"
printf '{bad\n' > "$CODEX_HOME/models_cache.json"
run
jq -e '.sources.codex.status == "unknown" and .sources.codex.last_good == true' "$report" >/dev/null
cmp "$tmp/last-good.json" "$FM_HOME/data/routing-discovery/codex.snapshot.json"
python3 - "$FM_HOME/config/crew-dispatch.json" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data['routing_exceptions'][0]['recheck_condition'] = 'never'
open(path, 'w').write(json.dumps(data))
PY
if python3 bin/fm-routing-discover.py >"$tmp/out" 2>"$tmp/err"; then
  echo 'bad exception fixture accepted' >&2
  exit 1
fi
grep -q 'recheck_condition' "$tmp/err"
echo 'PASS routing discovery baseline, delta, recheck, unknown catalog, bad fixture'
