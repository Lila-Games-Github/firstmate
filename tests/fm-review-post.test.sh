#!/usr/bin/env bash
# Drive the public command through isolated homes and controlled GitHub and Playbot transports.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
ROOT="$ROOT" python3 - <<'PY'
import json, os, pathlib, subprocess, tempfile, concurrent.futures
root = pathlib.Path(os.environ['ROOT'])
sha = 'a' * 40
other = 'b' * 40
with tempfile.TemporaryDirectory() as d:
    t = pathlib.Path(d)
    home = t / 'home'
    (home / 'config').mkdir(parents=True)
    (home / 'state').mkdir()
    (home / 'data' / 'review-a').mkdir(parents=True)
    (home / 'data' / 'review-a' / 'pr-7-post.md').write_text('One problem.\n')
    (home / 'data' / 'review-a' / 'pr-7-inline.json').write_text(json.dumps([{'path':'x.py','line':4,'body':'Problem here'}]))
    record7={'repository':'example/repo','pr':7,'reviewedHead':sha,'reviewedBase':'c'*40,'mergeBase':'d'*40,'verdict':'BLOCK','findings':[{'id':'F-1','summary':'Problem here','evidenceRequirements':['Failing regression proof']}],'evidenceRequirements':['Exact head test receipt'],'futureField':'allowed'}
    (home / 'data' / 'review-a' / 'pr-7-review.json').write_text(json.dumps(record7))
    (home / 'state' / 'review-a.status').write_text('done: review completed\n')
    config = {'repository':'example/repo','base':'development','project':'proj','channel':'chan','authors':{'alice':{'type':'agent','id':'agent-1','label':'AliceBot'}}}
    (home / 'config' / 'review-post.json').write_text(json.dumps(config))
    world = t / 'world.json'
    def reset():
        world.write_text(json.dumps({'prs':[{'number':7,'head':sha,'author':'alice','base':'development','state':'open'}],'reviews':[],'messages':[],'gh_writes':0,'notice_writes':0}))
        ledger = home / 'data' / 'review-post' / 'ledger.json'
        ledger.unlink(missing_ok=True)
    reset()
    gh = t / 'gh-axi'
    gh.write_text('''#!/usr/bin/env python3
import base64,json,os,pathlib,sys
p=pathlib.Path(os.environ['WORLD']); w=json.loads(p.read_text()); a=sys.argv[1:]; assert a[0]=='api';
if os.environ.get('FORGE_BAD')=='1': print('garbled forge page'); sys.exit(0)
a=a[1:]; method=a.pop(0) if a[0] in ('GET','POST') else 'GET'; endpoint=a.pop(0); jq=a[a.index('--jq')+1]
def emit(rows):
  if method=='POST':
    print(str(rows)); return
  encoded='\\n'.join(base64.b64encode(json.dumps(r,separators=(',',':')).encode()).decode() for r in rows)
  if encoded: print('api_response:\\n  body: '+json.dumps(encoded)+'\\n  truncated: false')
if '/pulls/' in endpoint and '/reviews' in endpoint:
  if method=='GET': assert jq.startswith('.[]|')
  if method=='POST':
    fields=[x for i,x in enumerate(a) if i and a[i-1]=='--field']
    body=next(x[5:] for x in fields if x.startswith('body='))
    assert 'comments[][path]=x.py' in fields and 'comments[][line]=4' in fields and 'comments[][side]=RIGHT' in fields
    commit=next(x[10:] for x in fields if x.startswith('commit_id='))
    w['reviews'].append([len(w['reviews'])+1,commit,body]); w['gh_writes']+=1; p.write_text(json.dumps(w))
    if os.environ.get('FAIL_GH_AFTER')=='1': sys.exit(2)
    emit(len(w['reviews']))
  else: emit(w['reviews'])
elif '/pulls/' in endpoint:
  n=int(endpoint.split('/pulls/')[1].split('?')[0]); rows=[x for x in w['prs'] if x['number']==n]
  if '.base.sha' in jq: emit([[x['head'],x.get('base_sha','c'*40)] for x in rows])
  else: emit([[x['number'],x['head'],x['author'],x['base'],x['state']] for x in rows])
else:
  assert jq.startswith('.[]|')
  page=int(endpoint.rsplit('page=',1)[1]); per=int(endpoint.split('per_page=')[1].split('&')[0]); rows=[x for x in w['prs'] if x['state']=='open' and x['base']=='development'][(page-1)*per:page*per]
  emit([[x['number'],x['head'],x['author']] for x in rows])
''')
    gh.chmod(0o755)
    playbot = t / 'playbot'
    playbot.write_text('''#!/usr/bin/env python3
import json,os,pathlib,sys
p=pathlib.Path(os.environ['WORLD']); w=json.loads(p.read_text()); method=sys.argv[2]; args=json.load(sys.stdin)
if method=='read_channel':
  rows=[m for m in w['messages'] if m['seq']>args.get('after',0)]
  print(json.dumps({'messages':rows[:40],'hasMore':len(rows)>40}))
else:
  if os.environ.get('NOTICE_UNKNOWN')=='1': print(json.dumps({'delivery':{'state':'unknown'}})); sys.exit(0)
  m={'id':str(len(w['messages'])+1),'seq':len(w['messages'])+1,'text':args['body']}; w['messages'].append(m); w['notice_writes']+=1; p.write_text(json.dumps(w))
  if os.environ.get('FAIL_NOTICE_AFTER')=='1': sys.exit(2)
  print(json.dumps({'messageId':m['id'],'delivery':{'state':'confirmed'}}))
''')
    playbot.chmod(0o755)
    env = {**os.environ,'FM_HOME':str(home),'FM_REVIEW_GH_AXI':str(gh),'FM_REVIEW_PLAYBOT':str(playbot),'WORLD':str(world)}
    command = [str(root / 'bin/fm-review-post.py')]
    def call(*args, extra=None):
        return subprocess.run(command+list(args),env={**env,**(extra or {})},text=True,capture_output=True)
    def good(*args, extra=None):
        r=call(*args,extra=extra); assert r.returncode==0,(r.stdout,r.stderr); return r
    def bad(*args, extra=None, contains=None):
        r=call(*args,extra=extra); assert r.returncode!=0,(args,r.stdout,r.stderr)
        if contains: assert contains in r.stderr,(contains,r.stderr)
        return r
    args=('post','7','review-a',sha,'review','BLOCK')
    bad('post','7','review-a',sha,'review',contains='required')
    bad('post','7','review-a',sha,'review','INVALID',contains='verdict')
    links=t/'links.json'; links.write_text(json.dumps([{'url':'https://example.test'}]))
    bad(*args,'--links-json',str(links),contains='plain HTTP URL strings')
    assert json.loads(world.read_text())['gh_writes']==0
    bad('post','7','review-a',other,'review','BLOCK',contains='stale review')
    w=json.loads(world.read_text()); w['prs'][0]['author']='stranger'; world.write_text(json.dumps(w))
    bad(*args,contains='unmapped PR author')
    w['prs'][0]['author']='alice'; world.write_text(json.dumps(w))
    bad(*args,extra={'NOTICE_UNKNOWN':'1'},contains='notice delivery unconfirmed')
    w=json.loads(world.read_text()); assert w['gh_writes']==1 and w['notice_writes']==0
    good(*args)
    good(*args)
    w=json.loads(world.read_text()); assert w['gh_writes']==1 and w['notice_writes']==1
    rec=next(iter(json.loads((home/'data/review-post/ledger.json').read_text())['records'].values()))
    assert rec['state']=='posted' and rec['github_review_id']==1 and rec['notice_id']=='1'
    assert rec['review']['reviewedBase']=='c'*40 and rec['review']['mergeBase']=='d'*40 and rec['review']['findings'][0]['id']=='F-1' and rec['review']['futureField']=='allowed'
    ledger_path=home/'data/review-post/ledger.json'
    saved=ledger_path.read_text()
    incomplete=json.loads(saved); next(iter(incomplete['records'].values()))['review'].pop('mergeBase')
    ledger_path.write_text(json.dumps(incomplete))
    assert 'review identity or publication receipt missing' in good('check').stdout
    bad(*args,contains='complete review identity')
    ledger_path.write_text(saved)
    w['prs'][0]['head']=other; world.write_text(json.dumps(w))
    assert '7@bbbbbbbbb unreviewed' in good('check').stdout
    reset(); good(*args,extra={'FAIL_GH_AFTER':'1'}); w=json.loads(world.read_text()); assert (w['gh_writes'],w['notice_writes'])==(1,1)
    reset(); good(*args,extra={'FAIL_NOTICE_AFTER':'1'}); w=json.loads(world.read_text()); assert (w['gh_writes'],w['notice_writes'])==(1,1)
    reset()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        results=list(pool.map(lambda _:call(*args),range(2)))
    assert all(r.returncode==0 for r in results),[(r.stdout,r.stderr) for r in results]
    w=json.loads(world.read_text()); assert (w['gh_writes'],w['notice_writes'])==(1,1)
    reset()
    good('track','7','review-a',sha,'BLOCK')
    record_path=home/'data/review-a/pr-7-review.json'
    saved_record=record_path.read_text()
    missing=json.loads(saved_record); missing.pop('mergeBase')
    record_path.write_text(json.dumps(missing))
    assert 'review artifacts or verdict invalid' in good('check').stdout
    duplicate=json.loads(saved_record); duplicate['findings'].append(dict(duplicate['findings'][0]))
    record_path.write_text(json.dumps(duplicate))
    assert 'review artifacts or verdict invalid' in good('check').stdout
    record_path.write_text(saved_record)
    out=good('check').stdout; assert 'finished-not-posted' in out and 'source_open=7' not in out
    (home/'state/review-a.status').write_text('failed: scout failed\n')
    out=good('check').stdout; assert 'unreviewed (review task failed)' in out and 'finished-not-posted' not in out
    (home/'state/review-a.status').write_text('done: review completed\n')
    (home/'state/pr-review-hold.txt').write_text('7\n')
    out=good('check').stdout; assert not out.strip()
    bad(*args,contains='review is held')
    (home/'state/pr-review-hold.txt').unlink()
    # The second page must contribute heads, and a forge failure must fail the read.
    w=json.loads(world.read_text())
    w['prs'] += [{'number':i,'head':other,'author':'alice','base':'development','state':'open'} for i in range(8,30)]
    world.write_text(json.dumps(w))
    bad('check',extra={'FORGE_BAD':'1'},contains='unexpected response shape')
    out=good('check',extra={'FM_REVIEW_COUNTS':'1'}).stdout
    assert '29@bbbbbbbbb unreviewed' in out and 'source_open=23 observed_open=23' in out,out
    w['prs']=w['prs'][:1]; world.write_text(json.dumps(w))
    reset()
    # Refuse adoption while the known private check remains armed without migration.
    known=home/'state/arshnoor-pr-review.check.sh'
    known.write_text('#!/usr/bin/env bash\nexit 0\n'); known.chmod(0o700)
    bad('arm',contains='legacy review check still armed')
    known.unlink()
    # Opt-in adoption snapshots the current head, imports full legacy heads, and retires the old trusted check.
    old=home/'state/legacy-review.check.sh'
    old.write_text('#!/usr/bin/env bash\nexit 0\n'); old.chmod(0o700)
    reg=subprocess.run([str(root/'bin/fm-check-register.sh'),'legacy-review'],env=env,text=True,capture_output=True)
    assert reg.returncode==0,reg.stderr
    (home/'data/review-a/pr-8-post.md').write_text('Another problem.\n')
    record8={**record7,'pr':8,'reviewedHead':other,'findings':[{'id':'F-2','summary':'Second problem','evidenceRequirements':['Second proof']}]}
    (home/'data/review-a/pr-8-review.json').write_text(json.dumps(record8))
    w=json.loads(world.read_text()); w['prs'].append({'number':8,'head':other,'author':'alice','base':'development','state':'open'}); world.write_text(json.dumps(w))
    legacy=t/'legacy.txt'; legacy.write_text(f'7 {sha} REVIEWING review-a 2026-12-15\n8 {other} BLOCK review-a 2026-12-15\n')
    out=good('arm','--legacy-ledger',str(legacy),'--legacy-check','legacy-review').stdout
    assert 'source_open=2 observed_open=2 imported=2' in out,out
    assert (home/'state/review-post.check.sh').exists() and (home/'state/review-post.check-trust').exists()
    assert not old.exists() and not (home/'state/legacy-review.check-trust').exists()
    assert not good('check').stdout.strip()
    bad('post','8','review-a',other,'review','BLOCK',contains='explicit track')
    good('track','8','review-a',other,'BLOCK')
    assert '8@bbbbbbbbb finished-not-posted' in good('check').stdout
    w=json.loads(world.read_text()); w['prs'][0]['head']=other; world.write_text(json.dumps(w))
    assert '7@bbbbbbbbb unreviewed' in good('check').stdout
    good('disarm'); assert not (home/'state/review-post.check.sh').exists()
    reset()
    decision={'scope':'scoped','head':sha,'base':'c'*40}
    (home/'data/review-post/ledger.json').write_text(json.dumps({'version':1,'records':{f'example/repo#7@{sha}':{'state':'needs-review','task':'review-a','verdict':'BLOCK','decision':decision}}}))
    w=json.loads(world.read_text()); w['prs'][0]['base_sha']='e'*40; world.write_text(json.dumps(w))
    bad(*args,contains='stale review: PR head or base changed')
    assert json.loads(world.read_text())['gh_writes']==0
    config['authors']['alice']['id']=''; (home/'config/review-post.json').write_text(json.dumps(config))
    bad('check',contains='invalid author recipient')
    config['authors']['alice']['id']='agent-1'
    config['authors']['Alice']={'type':'agent','id':'agent-2','label':'Other'}
    (home/'config/review-post.json').write_text(json.dumps(config))
    bad('check',contains='ambiguous author mappings')
    print('fixture: verdict, links, stale head, author, independent receipts, uncertain notice, resume, concurrency, completion, review identity and findings, hold, bad config passed')
PY
