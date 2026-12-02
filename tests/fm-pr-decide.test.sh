#!/usr/bin/env bash
# Synthetic WP5 T5.1-T5.5 controls through the real decider AND merge guard.
# Every forge operation is shadowed; fixture URLs name invented repositories.
# No network access, user repositories, private home, or live mutations.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-decide)
export FM_DECIDE_TEST_ROOT="$ROOT" FM_DECIDE_TEST_TMP="$TMP_ROOT"
python3 - <<'PY'
import base64
import concurrent.futures
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import textwrap

ROOT = Path(os.environ['FM_DECIDE_TEST_ROOT'])
TMP = Path(os.environ['FM_DECIDE_TEST_TMP'])
ENTRY = ROOT / 'bin/fm-pr-decide.sh'
REPO = 'invented-org/invented-game'
PR = 'https://github.com/' + REPO + '/pull/101'
HEAD = 'a' * 40
OTHER = 'b' * 40
cases = 0

MOCK = r'''#!/usr/bin/env python3
import base64,json,os,pathlib,re,subprocess,sys
p=pathlib.Path(os.environ['WP5_WORLD'])
w=json.loads(p.read_text()); args=sys.argv[1:]
with p.with_suffix('.calls').open('a') as f: f.write(pathlib.Path(sys.argv[0]).name+' '+ ' '.join(args)+'\n')
def emit(value):
    body=subprocess.run(['jq','-r',args[args.index('--jq')+1]],input=json.dumps(value),text=True,capture_output=True,check=True).stdout.strip()
    truncated=w.get('truncated',False) or len(body)>10000
    print('api_response:\n  body: '+body[:10000]+'\n  truncated: '+str(truncated).lower())
def write(): p.write_text(json.dumps(w))
def pr(number):
    return w['pr'] if number==101 else dict(w['pr'],number=number,html_url=w['pr']['html_url'].rsplit('/',1)[0]+'/'+str(number),merged=w.get('parent_merged',False))
if pathlib.Path(sys.argv[0]).name=='gh-axi':
    if args[0]=='api':
        if w.get('api_fail'): sys.exit(1)
        if 'graphql' in args:
            more=w.get('page_two',False) and not any('after:' in a for a in args)
            nodes=[] if more else w.get('threads',[])
            emit({'data':{'repository':{'pullRequest':{'reviewThreads':{'nodes':nodes,'pageInfo':{'hasNextPage':more,'endCursor':'cursor-two' if more else None}}}}}})
        else:
            n=int(next(a for a in args if '/pulls/' in a).rsplit('/',1)[1]); value=pr(n)
            if w.get('wrong_identity'): value=dict(value,number=999)
            emit(value)
        sys.exit()
    sys.exit(2)
if args[:2]==['pr','view']:
    head=w.get('guard_head',w['pr']['head']['sha'])
    print(json.dumps(dict(state='OPEN',isDraft=w.get('draft',False),mergeable='MERGEABLE',mergeStateStatus=w.get('merge_state','BEHIND'),headRefOid=head,baseRefName=w['pr']['base']['ref'],statusCheckRollup=[dict(__typename='CheckRun',name='ci',status='COMPLETED',conclusion='FAILURE' if w.get('red') else 'SUCCESS')]))); sys.exit()
if args[:2]==['pr','merge']:
    head=args[args.index('--match-head-commit')+1]
    if head!=w.get('guard_head',w['pr']['head']['sha']): sys.exit(3)
    w['merge_calls']=w.get('merge_calls',0)+1; w['merge_args']=args
    if not w.get('merge_fail'): w['pr']['merged']=True; w['pr']['state']='closed'
    write(); sys.exit(1 if w.get('merge_fail') else 0)
if args[:2]==['api','graphql']:
    print('state='+('MERGED' if w['pr']['merged'] else 'OPEN'))
    print('merged='+str(w['pr']['merged']).lower())
    if any('queued=' in a for a in args): print('queued=false\nbase='+w['pr']['base']['ref'])
    sys.exit()
if args and args[0]=='api': sys.exit()
sys.exit(2)
'''
ADAPTER = r'''#!/usr/bin/env python3
import json,os,pathlib,sys
r=json.load(sys.stdin); w=json.loads(pathlib.Path(os.environ['WP5_WORLD']).read_text())
name=pathlib.Path(sys.argv[0]).name
if w.get(name+'_fail'): sys.exit(1)
v=dict(version=1,subject=r['subject'],head=r['head'])
if name=='authority': v.update(authorized=w.get('authorized',True),detail='invented WP3 ruling',records=['invented-rule:1'])
else: v['holds']=w.get('holds',[])
if w.get(name+'_bad'): v['head']='f'*40
print(json.dumps(v))
'''

class Case:
    def __init__(self, name):
        global cases
        cases += 1
        self.dir = TMP / name
        self.dir.mkdir()
        (self.dir / 'state').mkdir()
        (self.dir / 'data').mkdir()
        (self.dir / 'fakebin').mkdir()
        if os.environ.get('FM_DECIDE_TEST_BASH'):
            (self.dir/'fakebin/bash').symlink_to(os.environ['FM_DECIDE_TEST_BASH'])
        self.world = dict(pr=dict(number=101, html_url=PR, state='open', merged=False,
                                 user=dict(login='invented-dev'),
                                 head=dict(sha=HEAD, ref='feat/invented', repo=dict(full_name=REPO)),
                                 base=dict(ref='development', repo=dict(full_name=REPO))))
        self.policy = dict(version=1, repository=REPO, source_ref='invented-project:AGENTS.md', parents={}, rules=[
            dict(source='feat/*', target='development', kind='teammate', authors=['invented-dev'], method='squash'),
            dict(source='fix/*', target='development', kind='teammate', authors=['invented-dev'], method='squash'),
            dict(source='backport/*', target='development', kind='backport', authors=['invented-bot'], method='merge'),
            dict(source='Urgent/*', target='development', kind='urgent', authors=['invented-dev'], method='squash'),
            dict(source='feat/*', target='staging', kind='teammate', authors=['invented-dev'], method='squash')])
        for name, content in [('gh', MOCK), ('gh-axi', MOCK), ('authority', ADAPTER), ('holds', ADAPTER)]:
            path = self.dir / 'fakebin' / name
            path.write_text(content)
            path.chmod(0o755)
        self.env = dict(os.environ, FM_HOME=str(self.dir), FM_STATE_OVERRIDE=str(self.dir/'state'),
                        WP5_WORLD=str(self.dir/'world.json'), PATH=str(self.dir/'fakebin')+os.pathsep+os.environ['PATH'])
        self.args = [os.environ.get('FM_DECIDE_TEST_BASH', '/bin/bash'), str(ENTRY), '--pr', PR, '--head', HEAD, '--policy', str(self.dir/'policy.json'),
                     '--authority-command', str(self.dir/'fakebin/authority'), '--holds-command', str(self.dir/'fakebin/holds'),
                     '--tracking', 'backlog:invented-ready-pr']
    def write(self):
        (self.dir/'world.json').write_text(json.dumps(self.world))
        (self.dir/'policy.json').write_text(json.dumps(self.policy))
    def run(self, write=True):
        if write: self.write()
        proc = subprocess.run(self.args, env=self.env, text=True, capture_output=True, timeout=30)
        (self.dir/'stderr.log').write_text(proc.stderr)
        assert proc.returncode == 0, (proc.returncode, proc.stderr)
        result = json.loads(proc.stdout)
        self.world = json.loads((self.dir/'world.json').read_text())
        assert result['facts']['head'] == HEAD and result['facts']['holds'] == sorted(set(result['facts']['holds']))
        assert result['disposition'] in ('done', 'waiting') and result['detail']
        if result['disposition'] == 'waiting':
            assert result['owner'] and result['tracking'] and result['next_check'] > result['recorded_at']
            assert result['waiting_since'] <= result['recorded_at']
        else:
            assert all(result[key] is None for key in ('owner','tracking','next_check','waiting_since'))
        return result
    def calls(self):
        return self.world.get('merge_calls', 0)
    def outcome_count(self):
        return len([p for p in (self.dir/'state/merge-decisions').glob('*.json') if not p.name.endswith('.attempt.json')])

def waiting(case, fragment):
    result = case.run()
    assert result['result'] == 'waiting' and fragment in result['detail'], result
    assert case.calls() == 0
    return result

def ok(name): print('ok - '+name, flush=True)

# T5.1 positive and known-bad control: exact same candidate with denied authority.
c = Case('t51-green'); result = c.run()
assert result['result'] == 'merged' and c.calls() == 1 and '--squash' in c.world['merge_args'], (result, (c.dir/'stderr.log').read_text())
assert c.outcome_count() == 1
bad = Case('t51-no-authority'); bad.world['authorized'] = False
waiting(bad, 'authority not granted')
ok('T5.1 green teammate merges once; denied authority never merges')

# T5.2 replay, concurrency and known-bad corrupted journal rejection.
assert c.run()['result'] == 'merged' and c.calls() == 1 and c.outcome_count() == 1
race = Case('t52-concurrent'); race.write()
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    results = list(pool.map(lambda _: race.run(write=False), range(2)))
assert all(r['result']=='merged' for r in results) and race.calls() == 1 and race.outcome_count() == 1
bad = Case('t52-corrupt'); bad.write(); store=bad.dir/'state/merge-decisions'; store.mkdir()
key=hashlib.sha256(('github:'+REPO+':pull:101\0'+HEAD).encode()).hexdigest()
(store/(key+'.json')).write_text('{bad')
proc=subprocess.run(bad.args,env=bad.env,capture_output=True,text=True)
assert proc.returncode == 2 and bad.calls() == 0
ok('T5.2 duplicate/concurrent delivery has one outcome/action; corrupt record rejected')

# T5.3 automatic backport gets its own method; unknown bot source never inherits teammate policy.
c=Case('t53-backport'); c.world['pr']['head']['ref']='backport/invented'; c.world['pr']['user']['login']='invented-bot'
r=c.run(); assert r['result']=='merged' and r['kind']=='backport' and '--merge' in c.world['merge_args'] and '--squash' not in c.world['merge_args']
bad=Case('t53-unknown-backport'); bad.world['pr']['head']['ref']='backport/invented'; bad.world['pr']['user']['login']='unknown-bot'
r=bad.run(); assert r['result']=='not-eligible' and bad.calls()==0
ok('T5.3 backport uses merge policy; unknown backport cannot use teammate squash')

# T5.4 controls for legacy/WP4 holds, parent order, stale candidate and second-read head drift.
c=Case('t54-legacy'); (c.dir/'state/frogpile-merge-hold.txt').write_text('101\n'); waiting(c,'active holds')
c=Case('t54-wp4'); c.world['holds']=['owner:invented-hold']; waiting(c,'active holds')
c=Case('t54-parent'); c.policy['parents']={PR:[PR.rsplit('/',1)[0]+'/100']}; waiting(c,'parent has not landed')
c.world['parent_merged']=True; assert c.run()['result']=='merged'
c=Case('t54-stale'); c.world['pr']['head']['sha']=OTHER; waiting(c,'head changed')
c=Case('t54-race'); c.world['guard_head']=OTHER; r=waiting(c,'merge guard returned 1'); assert not r['attempted']
c.world.pop('guard_head'); assert c.run()['result']=='merged'
ok('T5.4 holds/order/head controls refuse; cleared gate and same candidate can resume')

# T5.5 both Urgent kind and staging target require owner review even with a grant.
for name, branch, target in [('urgent','Urgent/invented','development'), ('staging','feat/invented','staging')]:
    c=Case('t55-'+name); c.world['pr']['head']['ref']=branch; c.world['pr']['base']['ref']=target
    r=waiting(c,'requires owner review'); assert r['requires_owner'] and r['owner']=='owner'
# Known-bad policy disguises an Urgent branch as ordinary teammate work.
c=Case('t55-disguised'); c.world['pr']['head']['ref']='Urgent/invented'; c.policy['rules'][3]['kind']='teammate'
waiting(c,'requires owner review')
ok('T5.5 Urgent/staging never auto-merge, including a misclassified policy control')

for name, field in [('missing-authority','authority_fail'), ('bad-authority','authority_bad'),
                    ('missing-holds','holds_fail'), ('bad-holds','holds_bad'), ('truncated','truncated'),
                    ('identity','wrong_identity')]:
    c=Case(name); c.world[field]=True; r=c.run(); assert r['result']=='waiting' and c.calls()==0
ok('owner adapter errors/identity mismatches and truncated or mismatched forge data fail closed')

c=Case('large-description'); c.world['pr']['body']='invented long description '*2000
assert c.run()['result']=='merged' and c.calls()==1

c=Case('review-thread'); c.world.update(threads=[dict(id='invented-thread',isResolved=False)],page_two=True)
waiting(c,'open review threads'); c.world['threads'][0]['isResolved']=True
assert c.run()['result']=='merged'
ok('paginated open review threads block until the real thread response resolves')

c=Case('red-check'); c.world['red']=True; r=waiting(c,'merge guard returned 1'); assert not r['attempted']
c.world['red']=False; assert c.run()['result']=='merged'
ok('red checks record waiting without consuming an attempt; green resumption merges')

c=Case('ambiguous-attempt'); c.world['merge_fail']=True
r=c.run(); assert r['result']=='waiting' and r['attempted'] and c.calls()==1
c.world['merge_fail']=False
r=c.run(); assert r['result']=='waiting' and c.calls()==1 and 'no second merge' in r['detail']
# Simulate a successful forge action followed by interrupted outcome publication.
c.world['pr']['merged']=True; c.world['pr']['state']='closed'
r=c.run(); assert r['result']=='merged' and c.calls()==1 and c.outcome_count()==1
ok('ambiguous attempt never repeats; landed exact-head state repairs its one outcome')

c=Case('hold-symlink'); outside=c.dir/'outside'; outside.write_text(''); (c.dir/'state/frogpile-merge-hold.txt').symlink_to(outside)
waiting(c,'hold list unreadable')
c=Case('malformed-hold'); (c.dir/'state/frogpile-merge-hold.txt').write_text('not-a-pr\n'); waiting(c,'hold list malformed')
c=Case('unknown-kind'); c.policy['rules'][0]['kind']='guess'
r=waiting(c,'unknown policy kind'); assert r['requires_owner']
c=Case('unknown-policy-version'); c.policy['version']=True
r=waiting(c,'unknown policy version'); assert r['requires_owner']
c=Case('worker-task-missing'); c.policy['rules'][0]['kind']='worker'
waiting(c,'worker PR requires its existing task ID')
c=Case('worker-task-bound'); c.policy['rules'][0]['kind']='worker'
(c.dir/'state/invented-worker.meta').write_text('kind=ship\nproject='+str(c.dir/'project')+'\nworktree='+str(c.dir/'wt')+'\nmode=no-mistakes\nwindow=invented-worker\n')
c.args += ['--task','invented-worker']
r=c.run(); assert r['result']=='merged' and c.calls()==1, (r, (c.dir/'stderr.log').read_text())
c=Case('ambiguous-policy'); c.policy['rules'].append(copy.deepcopy(c.policy['rules'][0])); r=c.run(); assert r['result']=='not-eligible' and not c.calls()
ok('legacy hold corruption, unknown kinds and ambiguous policy never merge')

# A present away record continues to block taskless automatic merging under the existing guard.
c=Case('away-no-grant'); (c.dir/'state/.afk-contract').write_text('unreadable-away-record')
r=c.run(); assert r['result']=='waiting' and c.calls()==0
ok('existing away authority guard remains enforced')

# Invalid invocation must never contact the forge.
c=Case('invalid-input'); c.write(); c.args[c.args.index('--head')+1]='short'
r=subprocess.run(c.args,env=c.env,capture_output=True,text=True); assert r.returncode==2
assert not (c.dir/'world.calls').exists()
ok('malformed candidate fails before any forge request')

print('observed: source_acceptance_cases=5 exercised_acceptance_cases=5 synthetic_scenarios='+str(cases)+' known_bad_acceptance_controls=5')
PY
