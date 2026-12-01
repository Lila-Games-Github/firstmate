#!/usr/bin/env bash
# Exercise the local Addendum 4 check through its executable interface.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

validator="$ROOT/bin/fm-local-validation.py"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture"/{bin,tests,saves,fixtures}
git -C "$fixture" init -q
git -C "$fixture" config user.name Test
git -C "$fixture" config user.email test@example.invalid
cat > "$fixture/bin/docs-pr.sh" <<'EOF'
#!/usr/bin/env bash
test -f smoke.ok || exit 1
echo docs > docs.ok
EOF
cat > "$fixture/bin/tool.sh" <<'EOF'
#!/usr/bin/env bash
echo smoke > smoke.ok
EOF
cat > "$fixture/tests/game.test.sh" <<'EOF'
#!/usr/bin/env bash
# game.gd
test -f smoke.ok || exit 1
echo test > test.ok
EOF
cat > "$fixture/tests/node.test.sh" <<'EOF'
#!/usr/bin/env bash
# MainNode
test -f smoke.ok || exit 1
echo node > node.ok
EOF
cat > "$fixture/tests/symbol.test.sh" <<'EOF'
#!/usr/bin/env bash
# update_scene
test -f smoke.ok || exit 1
echo symbol > symbol.ok
EOF
chmod +x "$fixture/bin/"*.sh "$fixture/tests/"*.sh
printf 'baseline\n' > "$fixture/game.gd"
printf 'reference image\n' > "$fixture/ref.png"
printf 'frame\n' > "$fixture/ui.png"
printf '{"level":3}\n' > "$fixture/saves/player.json"
printf '{"saved_state":"../saves/player.json"}\n' > "$fixture/fixtures/phone.json"
git -C "$fixture" add .
git -C "$fixture" commit -qm baseline
base=$(git -C "$fixture" rev-parse HEAD)
printf 'changed\n' >> "$fixture/game.gd"
printf '# changed\n' >> "$fixture/bin/tool.sh"
printf 'new frame\n' >> "$fixture/ui.png"
printf 'new fixture\n' >> "$fixture/fixtures/phone.json"
git -C "$fixture" add .
git -C "$fixture" commit -qm change
cat > "$fixture/manifest.json" <<'EOF'
{
  "changes": {
    "game.gd": ["code"],
    "bin/tool.sh": ["tooling"],
    "ui.png": ["visible"],
    "fixtures/phone.json": ["phone-fixture"]
  },
  "nodes": ["MainNode"],
  "symbols": ["update_scene"],
  "docs_pr_script": "bin/docs-pr.sh",
  "visible_changes": [{"change":"ui.png", "rendered":"ui.png", "reference":"ref.png", "ticket":"UI-1", "comparison":"matches", "compared_at":"2026-11-30T10:00:00Z", "review_at":"2026-11-30T11:00:00Z"}],
  "tooling_changes": [{"path":"bin/tool.sh", "smoke":["bin/tool.sh"]}],
  "phone_fixtures": [{"path":"fixtures/phone.json", "saved_state":"saves/player.json", "origin":"real-player-save"}]
}
EOF
out=$($validator "$fixture" "$base" "$fixture/manifest.json" "$fixture/result.json") || fail "valid integrated local check failed"
test -f "$fixture/test.ok" && test -f "$fixture/node.ok" && test -f "$fixture/symbol.ok" && test -f "$fixture/docs.ok" || fail "selected tests and docs entry point did not run"
python3 - "$fixture/result.json" <<'PY' || fail "wrong observed record counts"
import json, sys
counts = json.load(open(sys.argv[1]))['counts']
assert counts == {'changed_paths': 4, 'selected_tests': 3, 'visible_comparisons': 1,
                  'tooling_smokes': 1, 'phone_saved_states': 1, 'docs_pr_checks': 1}, counts
PY
pass "real entry points selected and ran: $out"

python3 - "$fixture/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['visible_changes'][0]['compared_at'] = '2026-11-30T12:00:00Z'
open(p, 'w').write(json.dumps(d))
PY
if "$validator" "$fixture" "$base" "$fixture/manifest.json" "$fixture/bad.json" >"$fixture/error" 2>&1; then
  fail "review-before-comparison input was accepted"
fi
grep -q 'before review' "$fixture/error" || fail "wrong visual rejection"
pass "known-bad visual order rejected"

python3 - "$fixture/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['visible_changes'][0]['compared_at'] = '2026-11-30T10:00:00Z'
d['phone_fixtures'][0]['origin'] = 'constructed-fixture'
open(p, 'w').write(json.dumps(d))
PY
if "$validator" "$fixture" "$base" "$fixture/manifest.json" "$fixture/bad.json" >"$fixture/error" 2>&1; then
  fail "synthetic phone origin was accepted"
fi
grep -q 'real-player-save' "$fixture/error" || fail "wrong phone rejection"
pass "known-bad phone origin rejected"

python3 - "$fixture/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['phone_fixtures'][0]['origin'] = 'real-player-save'
del d['changes']['bin/tool.sh']
open(p, 'w').write(json.dumps(d))
PY
if "$validator" "$fixture" "$base" "$fixture/manifest.json" "$fixture/bad.json" >"$fixture/error" 2>&1; then
  fail "unclassified tooling change was accepted"
fi
grep -q 'classify every changed path' "$fixture/error" || fail "wrong changed-file rejection"
pass "known-bad unclassified change rejected"

python3 - "$fixture/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['changes']['bin/tool.sh'] = ['tooling']
open(p, 'w').write(json.dumps(d))
PY
printf '#!/usr/bin/env bash\nexit 7\n' > "$fixture/bin/tool.sh"
git -C "$fixture" add bin/tool.sh
git -C "$fixture" commit -qm bad-tool
if "$validator" "$fixture" "$base" "$fixture/manifest.json" "$fixture/bad.json" >"$fixture/error" 2>&1; then
  fail "failed tooling smoke was accepted"
fi
grep -q 'check failed (7)' "$fixture/error" || fail "wrong tooling rejection"
pass "known-bad tooling entry point rejected before downstream tests"

printf '#!/usr/bin/env bash\necho smoke > smoke.ok\n# changed\n' > "$fixture/bin/tool.sh"
printf '#!/usr/bin/env bash\nexit 8\n' > "$fixture/bin/docs-pr.sh"
git -C "$fixture" add bin/tool.sh bin/docs-pr.sh
git -C "$fixture" commit -qm bad-docs
python3 - "$fixture/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['changes']['bin/docs-pr.sh'] = ['code']
open(p, 'w').write(json.dumps(d))
PY
if "$validator" "$fixture" "$base" "$fixture/manifest.json" "$fixture/bad.json" >"$fixture/error" 2>&1; then
  fail "failed docs/PR script was accepted"
fi
grep -q 'check failed (8)' "$fixture/error" || { cat "$fixture/error"; fail "wrong docs rejection"; }
pass "known-bad docs/PR entry point rejected"
