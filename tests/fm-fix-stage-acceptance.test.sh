#!/usr/bin/env bash
# Drive acceptance evidence through the journal's public commands in an isolated home.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-fix-stage-acceptance)
STAGE="$ROOT/bin/fm-fix-stage.py"
fm_git_identity fmtest fmtest@example.invalid
home="$TMP_ROOT/home"
mkdir -p "$home/state" "$home/config" "$home/wt"
git -C "$home/wt" init -q
git -C "$home/wt" checkout -qb fix
printf 'before\n' > "$home/wt/source"
git -C "$home/wt" add source
git -C "$home/wt" commit -qm before
before=$(git -C "$home/wt" rev-parse HEAD)
printf 'after\n' > "$home/wt/source"
git -C "$home/wt" commit -qam after
head=$(git -C "$home/wt" rev-parse HEAD)
printf 'worktree=%s\nspawn_gen=fixture\n' "$home/wt" > "$home/state/fix.meta"
cat > "$home/requirements.json" <<'JSON'
{"ticket":"T-10","source":"ticket:T-10 acceptance","requirements":[{"id":"before","kind":"artifact","role":"before"},{"id":"phone","kind":"physical-device","role":"after"},{"id":"regression","kind":"test","role":"after"}]}
JSON
cat > "$home/judgement.json" <<'JSON'
{"visual":{"verdict":"pass","reason":"reviewed before and after"},"behavioral":{"verdict":"pass","reason":"observed acceptance flow"}}
JSON
printf 'before capture\n' > "$home/wt/before.png"
printf 'simulated capture\n' > "$home/wt/after.png"
printf 'test passed\n' > "$home/wt/test.log"
call() { FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$STAGE" "$@"; }
reject() { if "$@" > "$home/rejected.log" 2>&1; then fail "unexpected acceptance: $*"; fi; }
call start fix --repo test/project --requirements-file "$home/requirements.json" --early-pr
assert_equals pending "$(call ready-state fix)" 'new journal starts pending'
reject call record-pr fix https://github.com/test/project/pull/7 "$head"
assert_contains "$(cat "$home/rejected.log")" 'focused checks missing or stale' 'early PR requires focused checks'
printf '{"head":"%s","test":"focused checks","result":"pass"}\n' "$head" > "$home/focused.json"
call focused-checks fix --receipt "$home/focused.json"
call record-pr fix https://github.com/test/project/pull/7 "$head"
assert_equals pr_open "$(jq -r .stage "$home/state/fix.stage")" 'PR opens before acceptance'
reject call ready fix --head "$head" --judgement-file "$home/judgement.json"
assert_contains "$(cat "$home/rejected.log")" 'requirement before: evidence missing' 'missing requirement named'
call evidence fix --requirement before --artifact before.png --revision "$before"
reject call evidence fix --requirement phone --artifact after.png --revision "$head"
assert_contains "$(cat "$home/rejected.log")" 'authoritative device receipt missing' 'simulated capture refused'
python3 - "$home" "$head" <<'PY'
import hashlib, json, pathlib, sys
home, head = pathlib.Path(sys.argv[1]), sys.argv[2]
digest = hashlib.sha256((home / 'wt/test.log').read_bytes()).hexdigest()
(home / 'test-receipt.json').write_text(json.dumps(dict(head=head, artifact_sha256=digest, test='regression', result='pass')))
PY
call evidence fix --requirement regression --artifact test.log --revision "$head" --receipt "$home/test-receipt.json"
openssl genpkey -algorithm Ed25519 -out "$home/private.pem" >/dev/null 2>&1
openssl pkey -in "$home/private.pem" -pubout -out "$home/config/fix-device-receipt.pub" >/dev/null 2>&1
python3 - "$home" "$head" <<'PY'
import base64, hashlib, json, pathlib, subprocess, sys
home, head = pathlib.Path(sys.argv[1]), sys.argv[2]
fields = dict(device_id='fixture-phone-1', run_id='fixture-run-1', artifact_sha256=hashlib.sha256((home / 'wt/after.png').read_bytes()).hexdigest(), revision=head, role='after')
payload = json.dumps(fields, sort_keys=True, separators=(',', ':')).encode()
(home / 'payload').write_bytes(payload)
subprocess.run(['openssl','pkeyutl','-sign','-inkey',str(home / 'private.pem'),'-rawin','-in',str(home / 'payload'),'-out',str(home / 'signature')], check=True)
fields['signature'] = base64.b64encode((home / 'signature').read_bytes()).decode()
(home / 'device-receipt.json').write_text(json.dumps(fields))
PY
python3 - "$home/device-receipt.json" "$home/bad-device-receipt.json" <<'PY'
import json, pathlib, sys
receipt = json.loads(pathlib.Path(sys.argv[1]).read_text())
receipt['device_id'] = 'untrusted-substitute'
pathlib.Path(sys.argv[2]).write_text(json.dumps(receipt))
PY
reject call evidence fix --requirement phone --artifact after.png --revision "$head" --receipt "$home/bad-device-receipt.json"
assert_contains "$(cat "$home/rejected.log")" 'device receipt signature not trusted' 'device identity substitution refused'
call evidence fix --requirement phone --artifact after.png --revision "$head" --receipt "$home/device-receipt.json"
reject call ready fix --head "$head" --judgement-file "$home/judgement.json"
assert_contains "$(cat "$home/rejected.log")" 'capture approval missing or stale' 'explicit capture approval remains required'
printf 'captures approved for fixture\n' > "$home/decision.txt"
call approve-evidence fix --decision-file "$home/decision.txt"
call ready fix --head "$head" --judgement-file "$home/judgement.json"
assert_equals ready "$(call ready-state fix)" 'all evidence and judgement accepted'
call guard-merge fix https://github.com/test/project/pull/7 "$head"
reject call evidence fix --requirement regression --artifact test.log --revision "$before" --receipt "$home/test-receipt.json"
assert_contains "$(cat "$home/rejected.log")" 'requirement regression: artifact revision differs from reported head' 'stale test receipt refused'
printf 'substitution\n' > "$home/wt/after.png"
reject call guard-merge fix https://github.com/test/project/pull/7 "$head"
assert_contains "$(cat "$home/rejected.log")" 'requirement phone: artifact digest changed' 'substitution invalidates readiness at merge'
python3 - "$home/wt/after.png" <<'PY'
import pathlib, sys
with pathlib.Path(sys.argv[1]).open('ab') as stream:
    stream.truncate(64 * 1024 * 1024)
PY
call rows > "$home/rows.json"
assert_equals 1 "$(jq length "$home/rows.json")" 'metadata-only rows survive large artifact substitution'
cp "$home/state/fix.stage" "$home/good.stage"
python3 - "$home/state/fix.stage" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
record = json.loads(path.read_text())
record['requirements']['requirements'][0]['kind'] = 'unverifiable'
path.write_text(json.dumps(record))
PY
reject call validate
assert_contains "$(cat "$home/rejected.log")" 'invalid requirement before' 'known-bad journal names invalid requirement'
cp "$home/good.stage" "$home/state/fix.stage"
printf 'new head\n' >> "$home/wt/source"
git -C "$home/wt" commit -qam 'change after approval'
reject call guard-ready fix
assert_contains "$(cat "$home/rejected.log")" 'acceptance judgement head changed' 'new head invalidates approval and judgement'
printf 'worktree=%s\nspawn_gen=fixture\n' "$home/wt" > "$home/state/older.meta"
call start older --repo test/project
call start older --repo test/project --requirements-file "$home/requirements.json"
assert_equals pending "$(call ready-state older)" 'existing journal attaches requirements once'
reject call start older --repo test/project --requirements-file "$home/judgement.json"
assert_contains "$(cat "$home/rejected.log")" 'acceptance requirements retry differs' 'existing requirements cannot be weakened'
pass 'early PR, required evidence, trusted device receipt, judgement, and substitution gate'
