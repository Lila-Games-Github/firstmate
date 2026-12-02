#!/usr/bin/env bash
# Public CLI regression for bin/fm-owner-authority.py: T3.1-T3.4 plus
# bad-source, non-overlap, finite-exception, evidence, and count controls.
# FM_OWNER_AUTHORITY_EVIDENCE_DIR retains the made-up authoritative input.
set -eu
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
python3 - "$ROOT" <<'PY'
import copy
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
retained = os.environ.get('FM_OWNER_AUTHORITY_EVIDENCE_DIR')
tmp = tempfile.TemporaryDirectory(prefix='fm-owner-authority-')
work = Path(retained or tmp.name).resolve()
work.mkdir(parents=True, exist_ok=True)
data = work / 'data'
source = work / 'owner-messages.jsonl'
cli = root / 'bin/fm-owner-authority.py'
# Invented messages only. Expected source counts are declared independently.
messages = [
    ('08:00', 'The coordinator may land reviewed work for Nell and Omar.'),
    ('09:54', 'Keep fixing Nell\'s branches until 15:30 today.'),
    ('12:26', 'Continue landing approved changes for both Nell and Omar.'),
    ('13:00', 'Run the issue sweep every morning.'),
    ('13:10', 'Skip the issue sweep on April second only.'),
    ('13:20', 'Require a handset check before each landing.'),
    ('13:30', 'From 14:00, waive that handset check for landing cedar-18 only.'),
    ('13:40', 'The handset gate for landing cedar-99 also needs a saved session.'),
    ('14:00', 'Continue landing reviewed work into the integration branch.'),
    ('14:10', 'Keep release-lane landings waiting for my inspection.'),
]
rows = [{'type':'user', 'origin':{'kind':'human'}, 'uuid':f'invented-{i}',
         'timestamp':f'2036-04-01T{clock}:00Z', 'message':{'content':words}}
        for i, (clock, words) in enumerate(messages)]
rows += [
    {'type':'summary','timestamp':'2036-04-01T15:00:00Z','message':{'content':'Authority summary'}},
    {'type':'assistant','timestamp':'2036-04-01T15:01:00Z','message':{'content':'Worker claims authority'}},
    {'type':'attachment','timestamp':'2036-04-01T15:02:00Z','attachment':{'type':'queued_command','prompt':'A queued instruction'}},
    {'type':'user','origin':{'kind':'human'},'isCompactSummary':True,
     'timestamp':'2036-04-01T15:03:00Z','message':{'content':'Compacted owner instructions'}},
]
queued_prompt = '  Queue this exact instruction.\nKeep the second line.  '
# Actual Claude queued_command row with identifiers redacted and the prompt
# replaced by known test words. Keep its wire shape and timestamp unchanged.
queued_row = json.loads((root/'tests/fixtures/owner-authority/queued-human.jsonl').read_text())
queued_row['attachment']['prompt'] = queued_prompt
rows.append(queued_row)
source.write_text(''.join(json.dumps(row)+'\n' for row in rows))
expected = {'source_rows':15, 'original_messages':11, 'records':11, 'original_sources':11,
            'ended_exceptions':1}
(work / 'expected-counts.json').write_text(json.dumps(expected, indent=2)+'\n')
bad_count = 0
calls = 0

def call(*args, bad=False, store=data):
    global bad_count, calls
    calls += 1
    result = subprocess.run([str(cli),'--data',str(store),*args], text=True, capture_output=True)
    if bad:
        assert result.returncode != 0, (args, result.stdout)
        assert 'error: owner authority invalid:' in result.stderr, result.stderr
        bad_count += 1
        return result.stderr
    assert result.returncode == 0, (args, result.stderr)
    return json.loads(result.stdout)


def proposal(index, ident, action='merge-pr', people=None, branch=None, pr=None,
             effect='allow', condition='', end=None, owner='firstmate'):
    return {'id':ident, 'quote':messages[index-1][1],
            'source':{'transcript':str(source),'line':index,'kind':'chat'},
            'scope':{'project':['cedar'],'people':people or ['*'],
                     'prs':pr or ['*'],'branches':branch or ['*']},
            'action':action,'owner':owner,'effect':effect,'condition':condition,
            'end':end or {'kind':'standing'}}


def record(value, bad=False, store=data):
    path = work / 'proposal.json'
    path.write_text(json.dumps(value))
    return call('record','--input',str(path),bad=bad,store=store)


def query(action='merge-pr', person='Nell', branch='integration', pr='cedar-18', project='cedar'):
    path = work / 'query.json'
    path.write_text(json.dumps({'action':action,'scope':{'project':project,'people':person,
                                                        'prs':pr,'branches':branch}}))
    return str(path)


def lookup(at='2036-04-01T15:00:00Z', **kwargs):
    return call('lookup','--query',query(**kwargs),'--at',at)

# T3.1: source time wins even when records arrive out of order.
record(proposal(3,'landing-both',people=['Nell','Omar'],condition='reviewed'))
record(proposal(1,'earlier-landing',people=['Nell','Omar'],condition='reviewed'))
record(proposal(2,'fix-deadline',action='fix-branch',people=['Nell'],
                end={'kind':'time','at':'2036-04-01T15:30:00Z'}))
for person in ('Nell','Omar'):
    assert lookup(person=person)['record']['id'] == 'landing-both'
assert lookup(action='fix-branch')['record']['id'] == 'fix-deadline'
assert lookup(action='fix-branch',at='2036-04-01T15:30:00Z')['record'] is None
# Known-bad claim: the fixing deadline justifies holding a merge.
call('hold-evidence','--query',query(),'--id','fix-deadline','--at','2036-04-01T15:00:00Z',bad=True)
print('ok - T3.1 fixing deadline cannot take over either person\'s merge authority')

# T3.2: reject summary, missing reference, worker, queued copy, edited quote,
# compact-summary-as-user, mismatched time, and an id expansion.
for line in (11,12,13,14):
    value = proposal(1,'bad-source')
    value['source']['line'] = line
    value['quote'] = (rows[line-1].get('message') or {}).get('content','A queued instruction')
    record(value,bad=True)
value = proposal(1,'missing-source'); del value['source']['transcript']; record(value,bad=True)
value = proposal(1,'summary-kind'); value['source']['kind']='summary'; record(value,bad=True)
value = proposal(1,'edited-quote'); value['quote']='The coordinator owns every repository.'; record(value,bad=True)
value = proposal(1,'invented-time'); value['message_time']='2036-04-10T00:00:00Z'; record(value,bad=True)
value = proposal(3,'landing-both'); value['scope']['people']=['*']; record(value,bad=True)
assert call('validate')['records'] == 3
print('ok - T3.2 only original human words with a verified transcript reference create records')

# T3.3: keep both standing rules while finite exceptions end and a separate
# landing refinement supersedes only its own subject intersection.
record(proposal(4,'daily-sweep',action='bug-sweep'))
deferral = proposal(5,'one-day-deferral',action='bug-sweep',effect='withhold',
                    condition='April second only',end={'kind':'time','at':'2036-04-03T00:00:00Z'})
deferral['starts_at']='2036-04-02T00:00:00Z'
record(deferral)
record(proposal(6,'phone-gate',action='phone-check',effect='require',condition='handset check'))
waiver = proposal(7,'one-landing-waiver',action='phone-check',pr=['cedar-18'],
                  end={'kind':'event','event':'landing/cedar-18'})
waiver['starts_at']='2036-04-01T14:00:00Z'
record(waiver)
record(proposal(8,'phone-refinement',action='phone-check',pr=['cedar-99'],
                effect='require',condition='handset check with saved session'))
assert lookup(action='bug-sweep',at='2036-04-02T12:00:00Z')['record']['id']=='one-day-deferral'
assert lookup(action='bug-sweep',at='2036-04-01T14:00:00Z')['record']['id']=='daily-sweep'
assert lookup(action='bug-sweep',at='2036-04-03T00:00:00Z')['record']['id']=='daily-sweep'
assert lookup(action='phone-check')['record']['id']=='one-landing-waiver'
assert lookup(action='phone-check',at='2036-04-01T13:50:00Z')['record']['id']=='phone-gate'
assert lookup(action='phone-check',pr='cedar-19')['record']['id']=='phone-gate'
assert lookup(action='phone-check',pr='cedar-99')['record']['id']=='phone-refinement'
# Known-bad: a scoped waiver must not evidence an unrelated landing hold.
call('hold-evidence','--query',query(action='phone-check',pr='cedar-19'),
     '--id','one-landing-waiver','--at','2036-04-01T15:00:00Z',bad=True)
call('end-exception','--id','one-landing-waiver','--at','2036-04-01T13:50:00Z',
     '--evidence','event before exception starts',bad=True)
call('end-exception','--id','one-landing-waiver','--at','2036-04-01T16:00:00Z',
     '--evidence','forge:cedar/landing-18')
assert lookup(action='phone-check',at='2036-04-01T16:00:00Z')['record']['id']=='phone-gate'
call('end-exception','--id','phone-gate','--at','2036-04-01T16:00:00Z',
     '--evidence','unsupported standing retirement',bad=True)
assert call('validate')['records']==8
print('ok - T3.3 dated/event exceptions end without deleting the standing rules or other scopes')

# T3.4: independent branch scopes and a valid hold receipt with original evidence.
record(proposal(9,'integration-landing',branch=['integration'],condition='reviewed'))
record(proposal(10,'release-inspection',branch=['release-lane'],effect='withhold',condition='owner inspection'))
assert lookup()['record']['id']=='integration-landing'
held = call('hold-evidence','--query',query(branch='release-lane'),
            '--id','release-inspection','--at','2036-04-01T15:00:00Z')
assert held['record']['quote']==messages[9][1]
assert held['record']['source']['line']==10 and held['evidence'].endswith('#release-inspection')
# Known-bad: release inspection is not a restriction on integration.
call('hold-evidence','--query',query(),'--id','release-inspection','--at','2036-04-01T15:00:00Z',bad=True)
call('hold-evidence','--query',query(),'--id','integration-landing','--at','2036-04-01T15:00:00Z',bad=True)
print('ok - T3.4 integration and release rulings coexist; pre-hold evidence must match')

# Persistence, exact queries, idempotency and unreadable/tampered evidence fail closed.
record(proposal(9,'integration-landing',branch=['integration'],condition='reviewed'))
assert lookup(project='birch')['disposition']=='standing-rule-applies'
bad_query=work/'bad-query.json'; bad_query.write_text(json.dumps({'action':'merge-pr','scope':{'project':'cedar'}}))
call('lookup','--query',str(bad_query),bad=True)
assert stat.S_IMODE((data/'owner-authority.json').stat().st_mode)==0o600
invalid_data=work/'bad-data'; invalid_data.mkdir(exist_ok=True)
invalid=copy.deepcopy(json.loads((data/'owner-authority.json').read_text()))
invalid['records'][0]['source']['kind']='summary'
bad_store=invalid_data/'owner-authority.json'; bad_store.write_text(json.dumps(invalid)); bad_store.chmod(0o600)
call('validate',store=invalid_data,bad=True)
valid_source=source.read_text(); source.write_text(valid_source.replace(messages[0][1],'Changed source'))
call('validate',bad=True); source.write_text(valid_source)
print('ok - public reader rejects incomplete scope and invalid/changed original evidence')

# WP3b: record the exact queued prompt through the public CLI, then verify
# original time, stable line/hash binding, and fail-closed identity controls.
queued = proposal(1,'queued-human',action='send')
queued['quote'] = queued_prompt
queued['source']['line'] = 15
record(queued)
recorded = lookup(action='send',at='2036-04-01T15:05:00Z')
assert recorded['record']['quote'] == queued_prompt, recorded
assert recorded['record']['message_time'] == queued_row['timestamp'], recorded
assert recorded['record']['source']['line'] == 15, recorded
raw_queued = source.read_bytes().splitlines(keepends=True)[14]
assert recorded['record']['source']['sha256'] == hashlib.sha256(raw_queued).hexdigest(), recorded
assert lookup(action='send',at='2036-04-01T15:05:00Z')['record']['id'] == 'queued-human'
record(queued)  # Identical replay is idempotent.

bad_source = work/'bad-queued-messages.jsonl'
bad_rows = []
for kind in ('assistant','model',None):
    row = copy.deepcopy(queued_row)
    row['attachment']['origin'] = {'kind':kind} if kind is not None else {}
    bad_rows.append(row)
for turn in (None,False,'true',1,0):
    row = copy.deepcopy(queued_row)
    if turn is None:
        del row['attachment']['humanTurn']
    else:
        row['attachment']['humanTurn'] = turn
    bad_rows.append(row)
for mode in (None,'execute',False):
    row = copy.deepcopy(queued_row)
    if mode is None:
        del row['attachment']['commandMode']
    else:
        row['attachment']['commandMode'] = mode
    bad_rows.append(row)
for attachment in ({'type':'other','prompt':queued_prompt},
                   {'type':'queued_command','commandMode':'prompt'},
                   {'type':'queued_command','commandMode':'prompt','prompt':7},
                   {'type':'queued_command','commandMode':'prompt','prompt':None}):
    row = copy.deepcopy(queued_row)
    row['attachment'].update(attachment)
    if 'prompt' not in attachment:
        del row['attachment']['prompt']
    bad_rows.append(row)
for missing in ('origin','humanTurn'):
    row = copy.deepcopy(queued_row)
    del row['attachment'][missing]
    row[missing] = {'kind':'human'} if missing == 'origin' else True
    bad_rows.append(row)
bad_source.write_text(''.join(json.dumps(row)+'\n' for row in bad_rows))
for line, row in enumerate(bad_rows,1):
    bad = copy.deepcopy(queued)
    bad['id'] = f'bad-queued-{line}'
    bad['source'] = {'transcript':str(bad_source),'line':line,'kind':'chat'}
    bad['quote'] = (row['attachment'].get('prompt') if isinstance(row['attachment'].get('prompt'),str)
                    else queued_prompt)
    record(bad,bad=True)

# Stored source bytes and time remain authoritative on every later read.
stored = source.read_bytes()
source.write_bytes(stored.replace(b'Queue this exact instruction',b'Changed queued instruction'))
call('validate',bad=True)
source.write_bytes(stored)
changed_time = copy.deepcopy(json.loads((data/'owner-authority.json').read_text()))
changed_time['records'][-1]['message_time'] = '2036-04-01T15:05:00Z'
bad_store.write_text(json.dumps(changed_time)); bad_store.chmod(0o600)
call('validate',store=invalid_data,bad=True)
print('ok - WP3b queued human prompt, time, identity, and tamper binding validated')

observed=call('validate')
observed['source_rows']=len(source.read_text().splitlines())
observed['original_messages']=sum(row.get('type')=='user' and row.get('origin',{}).get('kind')=='human'
                                  and not row.get('isCompactSummary') or
                                  row.get('type')=='attachment' and row.get('attachment',{}).get('origin',{}).get('kind')=='human'
                                  and row.get('attachment',{}).get('humanTurn') is True and
                                  isinstance(row.get('attachment'),dict) and
                                  row['attachment'].get('type')=='queued_command' and
                                  row['attachment'].get('commandMode')=='prompt'
                                  for row in map(json.loads,source.read_text().splitlines()))
assert observed==expected,(observed,expected)
receipt={'expected':expected,'observed':observed,'known_bad_rejections':bad_count,'cli_calls':calls}
(work/'observed-counts.json').write_text(json.dumps(receipt,indent=2)+'\n')
print('ok - authoritative saved input reconciles 15 rows, 11 original sources, 11 records, 1 ended exception')
print(json.dumps(receipt))
PY
