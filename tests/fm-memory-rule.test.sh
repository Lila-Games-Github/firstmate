#!/usr/bin/env bash
# Quoted memory rule validation through the public commands and startup renderer.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

scratch=$(fm_test_tmproot fm-memory-rule)
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/data" "$scratch/config"
printf '7500\n' > "$scratch/config/startup-memory-budget"
cat > "$scratch/data/captain.md" <<'MEMORY'
## Owner instruction: urgent-staging-play-build
Original words (2026-12-01; transcript line 10055): "Hey can we make it like after the Urgent tasks are merged to staging, you trigger an Play Console build, then tell the testfarm-focused worker to update the farm?"
Session interpretation: The word "then" gives an order; treating a Play Console build failure as a blocker for telling the farm worker is the session's assumption.
Application: Track the build and farm notification separately after the Urgent merges; verify any actual prerequisite before holding either one.

## Memory note: unquoted-observation
This observation has no owner quote and supplies no standing rule.
MEMORY

out=$("$ROOT/bin/fm-memory-rule.py" check "$scratch/data/captain.md")
assert_contains "$out" 'observed_rules=1' 'T7.1 quoted rule was not counted'
out=$("$ROOT/bin/fm-memory-rule.py" index "$scratch/data/captain.md")
assert_contains "$out" 'then tell the testfarm-focused worker' 'T7.1 original words absent from index'
assert_not_contains "$out" "session's assumption" 'interpretation leaked into source-derived index'
assert_not_contains "$out" 'unquoted-observation' 'unquoted note entered index'
out=$(FM_HOME="$scratch" "$ROOT/bin/fm-startup-memory.sh" emit)
assert_contains "$out" 'then tell the testfarm-focused worker' 'startup did not load source-derived index'
assert_not_contains "$out" "session's assumption" 'startup index loaded interpretation'

cat > "$scratch/data/bad.md" <<'BAD'
## Owner instruction: invented-rule
Session interpretation: Treat this as the owner's rule.
Application: Apply the unsupported claim.
BAD
if "$ROOT/bin/fm-memory-rule.py" check "$scratch/data/bad.md" > "$scratch/bad.log" 2>&1; then
  fail 'T7.2 unquoted claimed rule passed validation'
fi
assert_contains "$(cat "$scratch/bad.log")" 'three labelled parts' 'T7.2 rejection lacked a reason'

cat > "$scratch/data/captain-shared.md" <<'SHEET'
<!-- fm-working-rules revision=bad-v1 approved=2026-12-02 -->
## Memory note: unsupported
An unquoted observation cannot be a sheet rule.
SHEET
if FM_HOME="$scratch" "$ROOT/bin/fm-startup-memory.sh" emit > "$scratch/sheet.log" 2>&1; then
  fail 'T7.2 unquoted note entered approved sheet'
fi
assert_contains "$(cat "$scratch/sheet.log")" 'notes cannot enter the sheet' 'sheet rejection lacked a reason'

cat > "$scratch/data/captain-shared.md" <<'SHEET'
<!-- fm-working-rules revision=good-v1 approved=2026-12-02 -->
## Owner instruction: quoted-shared
Original words (2026-12-02; transcript line 1): "Keep the quoted rule."
Session interpretation: This reading applies to the test case.
Application: Keep the quoted rule.
SHEET
out=$(FM_HOME="$scratch" "$ROOT/bin/fm-startup-memory.sh" emit)
assert_contains "$out" 'WORKING_RULES_REVISION=good-v1' 'valid approved sheet did not load'
out=$(FM_HOME="$scratch" "$ROOT/bin/fm-startup-memory-budget.sh" report)
assert_contains "$out" 'injected_input_count=2' 'budget and loader inventories diverged'
pass 'T7.1 and T7.2 quoted rule, index, sheet, and budget integration'
