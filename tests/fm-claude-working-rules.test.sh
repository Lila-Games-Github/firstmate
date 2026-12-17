#!/usr/bin/env bash
# Guarded Claude local import, fallback, budget, and worktree isolation.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

tmp=$(fm_test_tmproot fm-claude-working-rules)
trap 'rm -rf "$tmp"' EXIT
root="$tmp/home"
mkdir -p "$root/bin" "$root/data" "$root/state" "$root/config"
git init -q -b main "$root"
printf '%s\n' '# Test home' > "$root/AGENTS.md"
printf '%s\n' 'CLAUDE.local.md' > "$root/.gitignore"
git -C "$root" add AGENTS.md .gitignore
git -C "$root" -c user.name=test -c user.email=test@example.invalid commit -qm init
for file in fm-claude-working-rules.sh fm-startup-memory.sh fm-startup-memory-lib.sh fm-startup-memory-budget.sh fm-startup-memory-budget-lib.sh fm-primary-scope-lib.sh fm-memory-rule.py; do
  cp "$ROOT/bin/$file" "$root/bin/$file"
done
printf '%s\n' '#!/usr/bin/env bash' 'printf "claude\n"' > "$root/bin/fm-harness.sh"
chmod +x "$root/bin/fm-harness.sh"
cat > "$root/data/captain-shared.md" <<'SHEET'
<!-- fm-working-rules revision=probe-v1 approved=2026-12-16 -->
## Owner instruction: final-rule
Original words (2026-12-16; transcript line 1): "The amber sextant rests beneath four moons."
Session interpretation: Apply the rule as written.
Application: Use the final rule.
SHEET
printf '7500\n' > "$root/config/startup-memory-budget"

installer="$root/bin/fm-claude-working-rules.sh"
memory="$root/bin/fm-startup-memory.sh"
out=$(FM_HOME="$root" "$memory" emit)
assert_contains "$out" 'The amber sextant rests beneath four moons.' 'uninstalled fallback omitted sheet'
FM_HOME="$root" "$installer" install
[ ! -e "$root/CLAUDE.local.md" ] || fail 'unlocked install changed the home'
FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install
[ "$(tail -n 1 "$root/CLAUDE.local.md")" = '@data/captain-shared.md' ] || fail 'import not installed'
out=$(FM_HOME="$root" "$memory" emit)
assert_contains "$out" 'WORKING_RULES_REVISION=probe-v1' 'marker missing with import'
assert_not_contains "$out" '## Owner instruction: final-rule' 'valid import duplicated sheet body in hook'
printf '%s\n' '#!/usr/bin/env bash' 'printf "codex\n"' > "$root/bin/fm-harness.sh"
out=$(FM_HOME="$root" "$memory" emit)
assert_contains "$out" '## Owner instruction: final-rule' 'other harness lost sheet body'
printf '%s\n' '#!/usr/bin/env bash' 'printf "claude\n"' > "$root/bin/fm-harness.sh"

printf 'Local preference.\n' > "$root/CLAUDE.local.md"
cp "$root/CLAUDE.local.md" "$tmp/before"
FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install
head -n 1 "$root/CLAUDE.local.md" | cmp -s "$tmp/before" - || fail 'existing local bytes changed'
cp "$root/CLAUDE.local.md" "$tmp/once"
FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install
cmp -s "$tmp/once" "$root/CLAUDE.local.md" || fail 'install not idempotent'

printf 'unrecognized @data/captain-shared.md\n' > "$root/CLAUDE.local.md"
if FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install >"$tmp/refusal" 2>&1; then fail 'unrecognized file accepted'; fi
assert_contains "$(cat "$tmp/refusal")" 'unrecognized' 'unrecognized refusal not named'
printf '```md\n' > "$root/CLAUDE.local.md"
if FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install >"$tmp/refusal" 2>&1; then fail 'open code fence accepted'; fi
assert_contains "$(cat "$tmp/refusal")" 'unsafe' 'code-fence refusal not named'
rm "$root/CLAUDE.local.md"
ln -s "$tmp/before" "$root/CLAUDE.local.md"
if FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install >"$tmp/refusal" 2>&1; then fail 'symlink accepted'; fi
assert_contains "$(cat "$tmp/refusal")" 'symlink' 'symlink refusal not named'
rm "$root/CLAUDE.local.md"
FM_HOME="$root" FM_BOOTSTRAP_LOCKED=1 "$installer" install
git -C "$root" worktree add -q -b worker "$tmp/worktree"
printf 'Local worker file.\n' > "$tmp/worktree/CLAUDE.local.md"
[ -z "$(git -C "$tmp/worktree" status --short)" ] || fail 'local file is not ignored in worktree'

printf '1\n' > "$root/config/startup-memory-budget"
out=$(FM_HOME="$root" "$root/bin/fm-startup-memory-budget.sh" report)
assert_contains "$out" 'budget_status=over-budget' 'over-budget sheet did not warn'
assert_contains "$out" 'sheet_estimated_tokens=' 'sheet contribution missing'
out=$(FM_HOME="$root" FM_ROOT_OVERRIDE="$root" FM_BOOTSTRAP_DETECT_ONLY=1 "$ROOT/bin/fm-bootstrap.sh" 2>&1)
assert_contains "$out" 'STARTUP_MEMORY_BUDGET: over budget' 'startup diagnostic omitted over-budget warning'
printf 'bad sheet\n' > "$root/data/captain-shared.md"
if FM_HOME="$root" "$root/bin/fm-memory-rule.py" sheet "$root/data/captain-shared.md" >"$tmp/bad" 2>&1; then fail 'known-bad sheet accepted'; fi
out=$(FM_HOME="$root" "$memory" emit)
assert_not_contains "$out" 'bad sheet' 'invalid sheet bypassed fallback'
rm "$root/data/captain-shared.md"
out=$(FM_HOME="$root" "$memory" emit)
assert_contains "$out" 'Working-rules sheet: ABSENT.' 'missing sheet was not stated'
printf 'ok - Claude primary import, fallback, budget, and isolation\n'
