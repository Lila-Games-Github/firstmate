#!/usr/bin/env bash
# Exact-value, single-use and raw-command behavior for the one-way gate.
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
TEST_HOME=$(mktemp -d "$ROOT/.one-way-test.XXXXXX")
trap 'python3 -c '\''import shutil,sys; shutil.rmtree(sys.argv[1])'\'' "$TEST_HOME"' EXIT
export FM_HOME=$TEST_HOME
GATE="$ROOT/bin/fm-one-way-gate.py"
HOOK="$ROOT/bin/fm-one-way-pretool-check.sh"

expect_refusal() {
  local result
  if result=$("$@" 2>&1); then
    printf 'expected refusal: %s\n' "$*" >&2
    exit 1
  fi
  case "$result" in
    *'one-way-gate'*'permanent'*|*'one-way-gate'*'public'*|*'one-way-gate'*'removed'*|*'one-way-gate'*'visible'*) ;;
    *) printf 'refusal lacked consequence: %s\n' "$result" >&2; exit 1 ;;
  esac
}

expect_pass() {
  if ! "$@"; then
    printf 'expected pass: %s\n' "$*" >&2
    exit 1
  fi
}

case_gate() {
  local kind=$1 values=$2 other=$3 command=$4
  expect_refusal "$HOOK" --command "$command"
  "$GATE" record --kind "$kind" --values "$other" --words "Owner go for different values" \
    --source "captain-message:test-other-$kind" --permanent "$(printf '%s' "$kind") consequence" >/dev/null
  expect_refusal "$HOOK" --command "$command"
  "$GATE" record --kind "$kind" --values "$values" --words "Owner go for these exact values" \
    --source "captain-message:test-exact-$kind" --permanent "$(printf '%s' "$kind") consequence" >/dev/null
  "$HOOK" --command "$command"
  expect_refusal "$HOOK" --command "$command"
}

case_gate store-upload \
  '{"app":"frogpile","track":"production","version_name":"1.0","build_number":"217911095"}' \
  '{"app":"frogpile","track":"production","version_name":"1.0","build_number":"217911101"}' \
  'gh-axi workflow run production-upload.yml --repo org/frogpile -f app=frogpile -f track=production -f version_name=1.0 -f build_number=217911095'

# FrogPile's two real workflow-dispatch entrypoints calculate identity only
# after dispatch; the raw guard must refuse both with unresolved values.
expect_refusal "$HOOK" --command 'gh-axi workflow run production.yml --repo Lila-Games-Github/frogpile'
expect_refusal "$HOOK" --command 'gh-axi workflow run godot.yml --repo Lila-Games-Github/frogpile'
expect_pass "$HOOK" --command 'gh-axi run rerun 217911095 --repo Lila-Games-Github/frogpile'
expect_pass "$HOOK" --command 'gh run rerun 46379557691 --failed -R Lila-Games-Github/frogpile'
expect_pass "$HOOK" --command 'gh run cancel 46379557691 -R Lila-Games-Github/frogpile'
expect_pass "$HOOK" --command 'sort -u /tmp/frogpile-runs | xargs -I{} gh run rerun {} --failed -R Lila-Games-Github/frogpile'
# shellcheck disable=SC2016 # The raw command must retain the unexpanded variable.
expect_pass "$HOOK" --command 'for id in 46379557691 46379557692; do gh api -X POST repos/Lila-Games-Github/frogpile/actions/runs/$id/rerun-failed-jobs; done'
expect_pass "$HOOK" --command 'bin/fm-send.sh task "The note has a semicolon; publish the result after the post lands."'
expect_pass "$HOOK" --command 'bin/fm-tasks-axi.sh add --title "Investigate store upload refusal"'
expect_pass "$HOOK" --command 'bin/fm-one-way-gate.py record-standing --scope frogpile-landed-workspace --permanent "A workspace is removed; the audit record remains."'
expect_pass "$HOOK" --command "cat > /tmp/one-way-fixture.json <<'JSON'
{\"action\": \"upload\", \"message\": \"post; publishes\"}
JSON"
expect_pass "$HOOK" --command 'gh api -X POST repos/Lila-Games-Github/frogpile/actions/runs/46379557691/rerun-failed-jobs'
expect_pass "$HOOK" --command 'gh api -X POST repos/Lila-Games-Github/frogpile/actions/workflows/ci.yml/dispatches'
expect_pass "$HOOK" --command 'gh-axi workflow run play-tests.yml --repo Lila-Games-Github/frogpile'
expect_pass "$HOOK" --command 'python3 -c "print(\"upload; post\")"'
expect_refusal "$HOOK" --command 'gh api -X POST repos/Lila-Games-Github/frogpile/actions/workflows/production.yml/dispatches'
expect_refusal "$HOOK" --command 'gh-axi workflow run _deploy-ios.yml --repo Lila-Games-Github/frogpile'

case_gate release-promotion \
  '{"repository":"org/frogpile","tag":"v1.0","target":"public"}' \
  '{"repository":"org/frogpile","tag":"v1.1","target":"public"}' \
  'gh-axi release create v1.0 --repo org/frogpile'

case_gate public-post \
  '{"platform":"github","destination":"org/frogpile/issue/42","text":"Public update","attachment_sha256":"none"}' \
  '{"platform":"github","destination":"org/frogpile/issue/42","text":"Different update","attachment_sha256":"none"}' \
  'gh-axi issue comment 42 --repo org/frogpile --body "Public update"'

case_gate deletion \
  '{"system":"github-release","target":"org/frogpile/v1.0"}' \
  '{"system":"github-release","target":"org/frogpile/v1.1"}' \
  'gh-axi release delete v1.0 --repo org/frogpile'

# A standing go is deliberately limited to the owner's two established scopes.
# The workflow name models a future staging-to-Play entrypoint; current FrogPile
# workflows do not provide one, so their real dispatches stay refused above.
staging_command='gh-axi workflow run staging-play-internal.yml --repo Lila-Games-Github/frogpile --ref staging -f app=frogpile -f track=internal'
expect_refusal "$HOOK" --command "$staging_command"
"$GATE" record-standing --scope frogpile-staging-play-internal \
  --words 'yes directly to internal track in one go' \
  --source 'product-owner:2026-11-30:staging-play-internal' \
  --permanent 'Each internal Play upload permanently records its allocated build number.' >/dev/null
if "$GATE" record-standing --scope frogpile-staging-play-internal \
  --words 'another standing go' --source 'product-owner:duplicate' \
  --permanent 'The store records another build number permanently.' >/dev/null 2>&1; then
  echo 'a standing scope was recorded twice' >&2
  exit 1
fi
"$HOOK" --command "$staging_command"
"$HOOK" --command "$staging_command"
expect_refusal "$HOOK" --command 'gh-axi workflow run staging-play-internal.yml --repo Lila-Games-Github/frogpile --ref main -f app=frogpile -f track=internal'
expect_refusal "$HOOK" --command 'gh-axi workflow run staging-play-internal.yml --repo Lila-Games-Github/frogpile --ref staging -f app=frogpile -f track=alpha'
expect_refusal "$HOOK" --command 'gh-axi workflow run production.yml --repo Lila-Games-Github/frogpile --ref staging -f app=frogpile -f track=internal'

"$GATE" record-standing --scope frogpile-landed-workspace \
  --words 'retire a FrogPile workspace as soon as its work lands on development; You have my OK to retire the landed frogpile workspaces' \
  --source 'product-owner:standing-rule-and-2026-11-30-reaffirmation' \
  --permanent 'A landed FrogPile Playbot workspace and its worktrees are removed.' >/dev/null
landed_values='{"system":"playbot-workspace","target":"frogpile-landed-1"}'
expect_refusal "$GATE" consume --kind deletion --values "$landed_values"
"$GATE" consume --kind deletion --values "$landed_values" --scope frogpile-landed-workspace >/dev/null
"$GATE" consume --kind deletion --values "$landed_values" --scope frogpile-landed-workspace >/dev/null
expect_refusal "$GATE" consume --kind deletion --values '{"system":"github-release","target":"frogpile-landed-1"}' --scope frogpile-landed-workspace
python3 - "$TEST_HOME/state/one-way-gate/grants.jsonl" <<'PY'
import json, sys
rows = [json.loads(line) for line in open(sys.argv[1])]
assert len([row for row in rows if row.get("event") == "standing-use"]) == 4
assert {row["scope"] for row in rows if row.get("event") == "standing"} == {
    "frogpile-staging-play-internal", "frogpile-landed-workspace"}
PY

if "$GATE" record --kind deletion \
  --values '{"system":"github-release","target":"org/frogpile/v2.0"}' \
  --words 'Owner go for another deletion' --source 'captain-message:test-exact-deletion' \
  --permanent 'This release would be permanently removed.' >/dev/null 2>&1; then
  echo 'one source recorded two grants' >&2
  exit 1
fi

"$GATE" record --kind deletion --values '{"system":"filesystem","target":"race-target"}' \
  --words 'Owner go for one race-target deletion' --source 'captain-message:race-target' \
  --permanent 'The race target may be permanently removed.' >/dev/null
python3 - "$GATE" <<'PY'
import concurrent.futures
import subprocess
import sys

command = [sys.argv[1], "consume", "--kind", "deletion", "--values",
           '{"system":"filesystem","target":"race-target"}']
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    results = list(pool.map(lambda _: subprocess.run(command, capture_output=True).returncode, range(2)))
if sorted(results) != [0, 2]:
    raise SystemExit(f"one grant allowed {results}, expected exactly one action")
PY

expect_refusal "$HOOK" --command 'rm -rf -- releases/v1.0'
expect_refusal "$HOOK" --command 'git push origin --delete release/v1.0'
# shellcheck disable=SC2016 # The raw command must retain the unexpanded variable.
expect_refusal "$HOOK" --command 'gh-axi release create "$TAG" --repo org/frogpile'

printf 'FMX_PAIRING_TOKEN=fixture\n' > "$TEST_HOME/.env"
if FMX_REPLY_PLATFORM=x FMX_REPLY_MAX_CHARS=280 \
  "$ROOT/bin/fm-x-reply.sh" req-no-go 'Visible reply' >"$TEST_HOME/reply.out" 2>"$TEST_HOME/reply.err"; then
  echo 'Relay entrypoint posted without a go' >&2
  exit 1
fi
grep -F 'The post becomes public' "$TEST_HOME/reply.err" >/dev/null

payload='{"tool_input":{"command":"gh-axi release create v9 --repo org/frogpile"}}'
if printf '%s' "$payload" | "$HOOK" --claude >"$TEST_HOME/claude.out" 2>"$TEST_HOME/claude.err"; then
  echo 'Claude hook allowed release promotion without a go' >&2
  exit 1
fi
[ ! -s "$TEST_HOME/claude.out" ]
grep -F 'release-promotion refused' "$TEST_HOME/claude.err" >/dev/null

cursor_payload='{"cursor_version":"fixture","tool_input":{"command":"gh-axi release create v9 --repo org/frogpile"}}'
printf '%s' "$cursor_payload" | "$HOOK" --cursor > "$TEST_HOME/cursor.out"
grep -F '"permission":"deny"' "$TEST_HOME/cursor.out" >/dev/null

"$HOOK" --command 'gh-axi pr view 42 --repo org/frogpile'
if "$HOOK" --command 'gh-axi release create v2.0 --repo org/frogpile && echo hidden' >/dev/null 2>&1; then
  echo 'compound one-way command was allowed' >&2
  exit 1
fi
printf 'ok: exact grants are single-use; two narrow standing scopes allow repeated matches and refuse other paths\n'
