#!/usr/bin/env bash
# WP2 behavioral integration: real home-addressed tasks-axi and captain holds.
# Authoritative invented input: tests/fixtures/request-intake/request.json, two actions
# and one pre-existing shared prerequisite. Every named case has a bad control.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v tasks-axi >/dev/null 2>&1 || { echo 'skip: tasks-axi not found'; exit 0; }
TASK_TMP=$(fm_test_tmproot fm-request-intake)
export FM_REQUEST_TEST_ROOT="$ROOT" FM_REQUEST_TEST_TMP="$TASK_TMP"
# Exercise the actual shell consumers with the selected minimum runtime too.
export FM_REQUEST_BASH="${FM_STOCK_BASH_BIN:-/bin/bash}"
python3 - <<'PY'
import copy
import json
import os
from pathlib import Path
import re
import subprocess

root = Path(os.environ['FM_REQUEST_TEST_ROOT'])
tmp = Path(os.environ['FM_REQUEST_TEST_TMP'])
fixture = json.loads((root / 'tests/fixtures/request-intake/request.json').read_text())
# Strip ambient fleet routing; each case addresses a new real scratch backlog.
base_env = {k: v for k, v in os.environ.items() if not k.startswith('FM_') and not k.startswith('TASKS_AXI_')}
base_env['FM_REQUEST_BASH'] = os.environ['FM_REQUEST_BASH']
base_env['FM_GATE_REFUSE_BYPASS'] = '1'


def home(name):
    path = tmp / name
    for part in ('data', 'state', 'config'):
        (path / part).mkdir(parents=True, exist_ok=True)
    (path / '.tasks.toml').write_text((root / '.tasks.toml').read_text())
    (path / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
    return path


def invoke(h, script, *args, good=True):
    env = {**base_env, 'FM_HOME': str(h)}
    proc = subprocess.run([str(root / 'bin' / script), *args], env=env, cwd=root,
                          text=True, capture_output=True, timeout=60)
    if good:
        assert proc.returncode == 0, (script, args, proc.stdout, proc.stderr)
    else:
        assert proc.returncode != 0, ('known-bad control accepted', script, args, proc.stdout)
    return proc


def task(h, *args):
    return invoke(h, 'fm-tasks-axi.sh', *args).stdout


def intake(h, *args, good=True):
    proc = invoke(h, 'fm-request-intake.py', *args, good=good)
    return json.loads(proc.stdout) if proc.stdout else proc.stderr


def publish(h, payload=None, good=True):
    path = h / 'request.json'
    path.write_text(json.dumps(fixture if payload is None else payload))
    return intake(h, 'add', str(path), good=good)


def seed(name):
    h = home(name)
    task(h, 'add', 'release-ready', 'Record the invented Otter merges')
    result = publish(h)
    assert result['source_actions'] == result['observed_actions'] == 2, result
    return h


def shown(h, identifier, key):
    output = task(h, 'show', identifier, '--full')
    value = re.search(r'^  ' + key + r': (.*)$', output, re.M)[1]
    return json.loads(value) if value.startswith('"') else value


# T2.1: sequence survives a blocked build, without inventing a third action.
h = seed('t21')
assert intake(h, 'ready')['ready'] == []
result = intake(h, 'block', 'otter-build', '--reason', 'Signing service unavailable')
assert result['unaffected'] == ['otter-lab'] and result['waiting'] == []
assert 'unaffected request items: otter-lab' in shown(h, 'otter-build', 'hold_reason')
assert shown(h, 'otter-lab', 'held') == 'no'
task(h, 'done', 'release-ready')
assert intake(h, 'ready')['ready'] == ['otter-lab']
assert re.search(r'^count: 3$', task(h, 'list'), re.M)
body = shown(h, 'otter-lab', 'body')
record = json.loads(body.removeprefix('Request intake: '))
assert record['owner_words'] == fixture['owner_words'] and record['source'] == fixture['source']
assert record['start_condition'] == fixture['actions'][1]['start_condition']
# Bad control recreates the accidental build-success wait after intake.
task(h, 'block', 'otter-lab', '--by', 'otter-build')
assert 'assumed dependency blocks' in str(intake(h, 'check', good=False))
assert intake(h, 'ready')['ready'] == []
task(h, 'unblock', 'otter-lab', '--by', 'otter-build')
assert intake(h, 'check')['errors'] == [] and intake(h, 'ready')['ready'] == ['otter-lab']
print('ok - T2.1 two actions, own start condition and blocked-build bad control', flush=True)

# T2.2: an assumed-only blocker is a check error, even without a real edge.
h = seed('t22')
task(h, 'done', 'release-ready')
intake(h, 'block', 'otter-build', '--reason', 'Compiler license unavailable')
assert intake(h, 'check')['errors'] == []
task(h, 'block', 'otter-lab', '--by', 'otter-build')
assert shown(h, 'otter-lab', 'blocked_by') == 'otter-build'
assert intake(h, 'check', good=False)['errors'] == ['otter-lab: assumed dependency blocks: otter-build']
task(h, 'unblock', 'otter-lab', '--by', 'otter-build')
assert intake(h, 'check')['errors'] == []
print('ok - T2.2 assumed-only blocker rejected and repaired control passes', flush=True)

# T2.3: a real success condition keeps the downstream blocked.
payload = copy.deepcopy(fixture)
payload['owner_words'] = 'Prepare a desktop build; only if the build succeeds, tell the lab operator to refresh the device pool.'
payload['actions'][0]['words'] = 'Prepare a desktop build'
payload['actions'][0]['dependencies'] = []
payload['actions'][0]['start_condition'] = 'Begin now'
payload['actions'][1]['start_condition'] = 'The build succeeds'
payload['actions'][1]['dependencies'] = [dict(id='otter-build', provenance='stated', kind='success', evidence='only if the build succeeds')]
h = home('t23')
publish(h, payload)
result = intake(h, 'block', 'otter-build', '--reason', 'Build environment unavailable')
assert result['waiting'] == ['otter-lab'] and result['unaffected'] == []
assert intake(h, 'ready')['ready'] == [] and intake(h, 'check')['errors'] == []
# Bad control removes the success edge; checker must catch the lost prerequisite.
task(h, 'unblock', 'otter-lab', '--by', 'otter-build')
assert 'missing stated prerequisite' in str(intake(h, 'check', good=False))
task(h, 'block', 'otter-lab', '--by', 'otter-build')
task(h, 'unhold', 'otter-build')
task(h, 'done', 'otter-build')
assert intake(h, 'ready')['ready'] == ['otter-lab']
print('ok - T2.3 stated success prerequisite retained and missing-edge control rejected', flush=True)

# T2.4: an explicitly declared stack remains real, without an only-if phrase.
payload = copy.deepcopy(fixture)
payload['owner_words'] = 'Merge Maple first, then merge Spruce as its stacked child.'
payload['actions'] = [
    dict(id='spruce-merge', title='Merge Spruce', repo='invented-stack', words='merge Spruce',
         start_condition='Maple merge recorded', dependencies=[dict(id='maple-merge', provenance='stated',
         kind='pr-stack', evidence=payload['owner_words'])]),
    dict(id='maple-merge', title='Merge Maple', repo='invented-stack', words='Merge Maple',
         start_condition='Existing merge authority and checks', dependencies=[]),
]
h = home('t24')
publish(h, payload)
assert intake(h, 'ready')['ready'] == ['maple-merge']
assert intake(h, 'check')['errors'] == []
task(h, 'unblock', 'spruce-merge', '--by', 'maple-merge')
assert 'missing stated prerequisite' in str(intake(h, 'check', good=False))
task(h, 'block', 'spruce-merge', '--by', 'maple-merge')
task(h, 'done', 'maple-merge')
assert intake(h, 'ready')['ready'] == ['spruce-merge']
bad = copy.deepcopy(payload)
bad['actions'][0]['dependencies'][0]['provenance'] = 'assumed'
bad_home = home('bad-stack')
assert 'declared PR stack' in str(publish(bad_home, bad, good=False))
assert 'count: 0' in task(bad_home, 'list')
print('ok - T2.4 declared PR stack retained and weakened-stack controls rejected', flush=True)

# Questions use the real hold lifecycle and retain provenance and sibling scope.
h = seed('scoped-question')
task(h, 'done', 'release-ready')
result = intake(h, 'hold', 'otter-build', '--reason', 'Choose the signing account')
assert result['unaffected'] == ['otter-lab']
assert shown(h, 'otter-build', 'hold_kind') == 'captain'
assert 'Captain hold set:' in shown(h, 'otter-build', 'body')
assert 'unaffected request items: otter-lab' in shown(h, 'otter-build', 'hold_reason')
assert intake(h, 'check')['errors'] == []
assert intake(h, 'ready')['ready'] == ['otter-lab']
# Bad control cannot use the intake question path on a non-intake prerequisite.
assert 'no request intake provenance' in intake(h, 'hold', 'release-ready', '--reason', 'Unrelated', good=False)
assert shown(h, 'otter-lab', 'held') == 'no'
print('ok - questions use existing hold lifecycle and reject unscoped work', flush=True)

# Retry and malformed-input controls: no overwrite or invented publication.
h = seed('retry')
assert publish(h)['created'] == []
assert intake(h, 'ready')['ready'] == []
task(h, 'done', 'release-ready')
assert intake(h, 'ready')['ready'] == ['otter-build', 'otter-lab']
bad = copy.deepcopy(fixture)
bad['actions'][1]['dependencies'][1]['provenance'] = 'stated'
assert 'sequence orders attempts' in str(publish(h, bad, good=False))
bad = copy.deepcopy(fixture)
bad['actions'][0]['start_condition'] = 'An invented different condition'
assert 'different provenance' in str(publish(h, bad, good=False))
bad = copy.deepcopy(fixture)
bad['actions'][0]['dependencies'][0]['evidence'] = 'Words the owner never said'
bad_home = home('bad-evidence')
assert 'quote owner_words verbatim' in str(publish(bad_home, bad, good=False))
assert 'count: 0' in task(bad_home, 'list')
# Real read failures remain errors, never an empty valid backlog.
fakebin = tmp / 'unreadable-backend'
fakebin.mkdir()
fake = fakebin / 'tasks-axi'
fake.write_text('#!/bin/sh\necho backend-unavailable >&2\nexit 2\n')
fake.chmod(0o755)
proc = subprocess.run([str(root / 'bin/fm-request-intake.py'), 'check'],
                      env={**base_env, 'FM_HOME': str(h), 'PATH': str(fakebin) + ':' + base_env['PATH']},
                      text=True, capture_output=True, timeout=30)
assert proc.returncode != 0 and 'backend-unavailable' in proc.stderr
print('ok - identical retry, attempt order, invalid provenance and backend errors', flush=True)
PY
