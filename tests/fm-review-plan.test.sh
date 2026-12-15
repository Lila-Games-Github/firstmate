#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
python3 - "$ROOT" <<'PY'
import json, os, pathlib, subprocess, sys, tempfile
root=pathlib.Path(sys.argv[1]); temp=tempfile.TemporaryDirectory(); t=pathlib.Path(temp.name)
repo=t/'repo'; repo.mkdir()
def git(*args, cwd=repo):
    p=subprocess.run(['git','-C',str(cwd),*args],text=True,capture_output=True)
    assert p.returncode==0,(args,p.stderr)
    return p.stdout.strip()
git('init','-q','-b','main'); git('config','user.name','Fixture'); git('config','user.email','fixture@invalid')
(repo/'a.py').write_text('VALUE = 1\n'); git('add','.'); git('commit','-qm','base'); base1=git('rev-parse','HEAD')
git('checkout','-qb','feature'); (repo/'a.py').write_text('VALUE = 2\n'); git('add','.'); git('commit','-qm','feature'); head1=git('rev-parse','HEAD')
git('checkout','-q','main'); (repo/'b.py').write_text('from a import VALUE\n'); git('add','.'); git('commit','-qm','base moves'); base2=git('rev-parse','HEAD')
git('checkout','-qb','rebased',base2); git('cherry-pick',head1); head2=git('rev-parse','HEAD')
world=t/'world.json'; world.write_text(json.dumps({'head':head2,'base':base2}))
axi=t/'axi'; axi.write_text('''#!/usr/bin/env python3
import base64,json,os
w=json.load(open(os.environ['WORLD']))
row=[7,w['head'],w['base'],'main','open']
print('api_response:')
print('  body: '+json.dumps(base64.b64encode(json.dumps(row).encode()).decode()))
'''); axi.chmod(0o755)
home=t/'home'; (home/'config').mkdir(parents=True); (home/'data/review-post').mkdir(parents=True)
(home/'config/review-post.json').write_text(json.dumps({'repository':'owner/repo','base':'main','project':'project','channel':'channel','authors':{}}))
review={'repository':'owner/repo','pr':7,'reviewedHead':head1,'reviewedBase':base1,'mergeBase':base1,'verdict':'BLOCK','findings':[{'id':'F-1','summary':'Need device proof','evidenceRequirements':['receipt']}],'evidenceRequirements':['receipt']}
key=f'owner/repo#7@{head1}'; (home/'data/review-post/ledger.json').write_text(json.dumps({'version':1,'records':{key:{'state':'posted','verdict':'BLOCK','review':review,'github_review_id':1,'notice_id':'1'}}}))
env={**os.environ,'FM_HOME':str(home),'FM_REVIEW_GH_AXI':str(axi),'WORLD':str(world)}
def plan(head,base,provenance='clean',extra=()):
    world.write_text(json.dumps({'head':head,'base':base}))
    p=subprocess.run([str(root/'bin/fm-review-plan.py'),'7','--repo',str(repo),'--head',head,'--base',base,'--conflict-provenance',provenance,*extra],env=env,text=True,capture_output=True)
    assert p.returncode==0,(p.stdout,p.stderr)
    return json.loads(p.stdout)
d=plan(head1,base1); assert d['scope']=='refresh' and d['inheritedFrom']==head1,d
receipt=t/'receipt'; receipt.write_text('device capture arrived\n')
d=plan(head1,base1,extra=('--receipt',f'receipt={receipt}')); assert d['scope']=='refresh' and d['evidenceReceipts']['receipt']['received'] and not d['evidenceReceipts']['receipt']['accepted'],d
d=plan(head2,base2); assert d['scope']=='equivalent' and d['inheritedFrom']==head1,d
d=plan(head2,base2,'conflict',('--conflict-file','a.py')); assert d['scope']=='verify' and d['conflictFiles']==['a.py'],d
d=plan(head1,base2); assert d['scope']=='full',d
git('checkout','-q','rebased'); (repo/'a.py').write_text('VALUE = 3\n'); git('add','.'); git('commit','-qm','new behaviour'); head3=git('rev-parse','HEAD')
d=plan(head3,base2); assert d['scope']=='scoped' and 'a.py' in d['paths'] and 'b.py' in d['consumers'] and d['findings'][0]['id']=='F-1',d
d=plan(head3,base2,'unknown'); assert d['scope']=='verify',d
# A changed head unrelated to the open evidence item still requires review.
(repo/'c.md').write_text('New instructions\n'); git('add','.'); git('commit','-qm','docs'); head4=git('rev-parse','HEAD')
d=plan(head4,base2); assert d['scope']=='full' and 'c.md' in d['paths'],d
# Configuration and generated changes keep their targeted semantic review.
git('checkout','-qb','configcase',head2); (repo/'settings.json').write_text('{"quality":2}\n'); git('add','.'); git('commit','-qm','configuration'); config_head=git('rev-parse','HEAD')
d=plan(config_head,base2); assert d['scope']=='targeted' and 'settings.json' in d['paths'],d
git('checkout','-qb','generatedcase',head2); (repo/'generated').mkdir(); (repo/'generated/out.txt').write_text('row=2\n'); git('add','.'); git('commit','-qm','generated data'); generated_head=git('rev-parse','HEAD')
d=plan(generated_head,base2); assert d['scope']=='targeted' and 'generated/out.txt' in d['paths'],d
# Content and mode changes defeat an otherwise identical replay.
git('checkout','-qb','mode',base2); (repo/'a.py').write_text('VALUE = 2\n'); (repo/'a.py').chmod(0o755); git('add','.'); git('commit','-qm','mode changes'); mode_head=git('rev-parse','HEAD')
assert plan(mode_head,base2)['scope']!='equivalent'
# Whitespace-sensitive content and binary blobs also change the tracked tree.
git('checkout','-qb','whitespace',base2); (repo/'a.py').write_text('VALUE  = 2\n'); git('add','.'); git('commit','-qm','whitespace'); white_head=git('rev-parse','HEAD')
assert plan(white_head,base2)['scope']!='equivalent'
git('checkout','-qb','binary',base2); (repo/'a.py').write_text('VALUE = 2\n'); (repo/'blob.bin').write_bytes(b'\x00\xff'); git('add','.'); git('commit','-qm','binary'); binary_head=git('rev-parse','HEAD')
assert plan(binary_head,base2)['scope']!='equivalent'
git('checkout','-qb','rename',base2); (repo/'a.py').rename(repo/'renamed.py'); (repo/'renamed.py').write_text('VALUE = 2\n'); git('add','-A'); git('commit','-qm','rename'); rename_head=git('rev-parse','HEAD')
assert plan(rename_head,base2)['scope']!='equivalent'
# A merge commit cannot be represented as a one-to-one replay.
git('checkout','-qb','mergecase',base2); (repo/'a.py').write_text('VALUE = 2\n'); git('add','.'); git('commit','-qm','feature on merge branch'); git('merge','--no-ff','--no-edit','-q',head1); merge_head=git('rev-parse','HEAD')
assert plan(merge_head,base2)['scope']!='equivalent'
# Known-bad stale or missing histories are rejected at the command boundary.
world.write_text(json.dumps({'head':'f'*40,'base':base2}))
bad=subprocess.run([str(root/'bin/fm-review-plan.py'),'7','--repo',str(repo),'--head','f'*40,'--base',base2],env=env,text=True,capture_output=True)
assert bad.returncode != 0 and 'git cat-file failed' in bad.stderr,bad.stderr
print('ok: fixture Git ranges: refresh, receipt, equivalent, conflict, base move, scoped, unknown, targeted, mode, whitespace, binary, rename, merge, configuration, generated data')
PY
