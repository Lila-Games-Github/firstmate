#!/usr/bin/env bash
# Behavioral checks for merged PR ticket leads.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-ticket-pr-check)
mkdir -p "$TMP_ROOT/bin"
cat > "$TMP_ROOT/bin/gh-axi" <<'STUB'
#!/usr/bin/env bash
[ "$1" = api ] || exit 2
case "$2" in
  /repos/o/r/pulls/369) file="$FM_TICKET_PR_FIXTURE/369.json" ;;
  /repos/o/r/pulls/370) file="$FM_TICKET_PR_FIXTURE/370.json" ;;
  /repos/o/r/pulls/371) file="$FM_TICKET_PR_FIXTURE/371.json" ;;
  *) exit 2 ;;
esac
[ "$3" = --jq ] || exit 2
jq -r "$4" "$file"
STUB
chmod +x "$TMP_ROOT/bin/gh-axi"
cat > "$TMP_ROOT/369.json" <<'JSON'
{"html_url":"https://github.com/o/r/pull/369","merged_at":"2026-12-14T03:32:52Z","base":{"ref":"development"},"title":"ET-794: Keep size consistent","body":"Tickets: ET-794\nProof: E5 to E6 regression."}
JSON
cat > "$TMP_ROOT/370.json" <<'JSON'
{"html_url":"https://github.com/o/r/pull/370","merged_at":"2026-12-14T04:00:00Z","base":{"ref":"development"},"title":"ET-811 partial batch","body":"Tickets: ET-811\nTwo of three cards completed."}
JSON
cat > "$TMP_ROOT/371.json" <<'JSON'
{"html_url":"https://github.com/o/r/pull/371","merged_at":null,"base":{"ref":"development"},"title":"ET-794 pending","body":"Tickets: ET-794"}
JSON
SCRIPT="$ROOT/bin/fm-ticket-pr-check.sh"
run_check() { FM_TICKET_PR_FIXTURE="$TMP_ROOT" PATH="$TMP_ROOT/bin:$PATH" "$SCRIPT" "$@"; }

out=$(run_check o/r development ET-794 https://github.com/o/r/pull/369)
assert_contains "$out" 'PRs observed: 1 / 1 supplied' 'verified merged fixture was not counted'
assert_contains "$out" 'Ticket leads: 1 / 1 requested' 'exact ticket lead was lost'
assert_contains "$out" 'Scope and Main ownership: unverified' 'the check claimed delivery from a mention'
pass 'merged PR on the landing branch yields a lead without claiming delivery'

if out=$(run_check o/r main ET-794 https://github.com/o/r/pull/369 2>&1); then
  fail 'wrong landing branch was accepted'
fi
assert_contains "$out" 'another branch' 'wrong-branch refusal was unclear'
pass 'known-bad wrong-branch PR is rejected'

if out=$(run_check o/r development ET-794 https://github.com/o/r/pull/371 2>&1); then
  fail 'unmerged PR was accepted'
fi
assert_contains "$out" 'unmerged' 'unmerged refusal was unclear'
pass 'known-bad unmerged PR is rejected'

if out=$(run_check o/r development ET-811,ET-812 https://github.com/o/r/pull/370 2>&1); then
  fail 'partial multi-card coverage was accepted'
fi
assert_contains "$out" 'Ticket absent: ET-812' 'partial batch did not name the missing card'
pass 'known-bad partial multi-card coverage is rejected'

if out=$(run_check o/r development ET-794 https://github.com/o/r/pull/999 2>&1); then
  fail 'unknown PR was accepted'
fi
assert_contains "$out" 'could not read' 'unknown PR refusal was unclear'
pass 'unknown PR data fails closed'
