#!/usr/bin/env python3
"""Post a finished PR review and notice, or monitor reviews with a registered check.

Usage: fm-review-post.py post <pr> <task> <head> <review|re-review> <verdict> [--links-json FILE]
       fm-review-post.py track <pr> <task> <head> <verdict>
       fm-review-post.py release <pr> <head>
       fm-review-post.py check
       fm-review-post.py arm [--legacy-ledger FILE] [--legacy-check ID]
       fm-review-post.py disarm

The GitHub and notice receipts are distinct. A failed read never proves absence.
No operation posts automatically; only an explicit post subcommand may write outward.
"""
import argparse
import base64
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import quote

ROOT = Path(__file__).resolve().parent.parent
HOME = Path(os.environ.get('FM_HOME', ROOT))
STATE = HOME / 'state'
DATA = HOME / 'data'
CONFIG = HOME / 'config' / 'review-post.json'
LEDGER = DATA / 'review-post' / 'ledger.json'
LOCK = DATA / 'review-post' / '.lock'
VERDICTS = {'MINOR', 'MAJOR', 'BLOCK', 'CLEAN'}
SHA = re.compile(r'^[0-9a-f]{40}$')
TASK = re.compile(r'^[A-Za-z0-9][A-Za-z0-9_-]{0,100}$')
REPO = re.compile(r'^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')

class Refusal(Exception):
    pass

def require(ok, message):
    if not ok:
        raise Refusal(message)

def read_json(path):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise Refusal(f'{path.name}: unreadable JSON: {exc}') from exc

def config():
    c = read_json(CONFIG)
    require(isinstance(c, dict) and set(c) == {'repository', 'base', 'project', 'channel', 'authors'}, 'review-post.json: expected repository, base, project, channel, authors')
    require(isinstance(c['repository'], str) and len(c['repository']) <= 200 and REPO.fullmatch(c['repository']), 'review-post.json: invalid repository')
    for field in ('base', 'project', 'channel'):
        require(isinstance(c[field], str) and c[field].strip(), f'review-post.json: invalid {field}')
    require(isinstance(c['authors'], dict), 'review-post.json: invalid authors')
    require(len({login.casefold() for login in c['authors']}) == len(c['authors']), 'review-post.json: ambiguous author mappings')
    for login, recipient in c['authors'].items():
        require(isinstance(login, str) and login and isinstance(recipient, dict) and set(recipient) == {'type', 'id', 'label'}, 'review-post.json: invalid author mapping')
        require(recipient['type'] in ('user', 'agent') and all(isinstance(recipient[k], str) and recipient[k] for k in ('id', 'label')), 'review-post.json: invalid author recipient')
    return c

def run(*argv):
    p = subprocess.run(argv, text=True, capture_output=True)
    if p.returncode:
        raise Refusal(f'{Path(argv[0]).name} failed ({p.returncode}): {p.stderr.strip() or p.stdout.strip()}')
    return p.stdout

def axi_lines(method, endpoint, jq, fields=()):
    args = [os.environ.get('FM_REVIEW_GH_AXI', 'gh-axi'), 'api']
    if method != 'GET':
        args.append(method)
    args += [endpoint]
    for field in fields:
        args += ['--field', field]
    args += ['--jq', jq]
    raw = run(*args).strip()
    # gh-axi wraps scalar jq output in a TOON api_response.body envelope.
    if raw.startswith('api_response:'):
        m = re.search(r'^  body: (.*)$', raw, re.M)
        require(m is not None, 'gh-axi returned unreadable scalar output')
        try:
            try:
                body = json.loads(m.group(1))
            except ValueError:
                body = m.group(1)
            return body.splitlines()
        except ValueError as exc:
            raise Refusal('gh-axi returned unreadable scalar output') from exc
    if raw.isdigit():
        return [raw]
    require(not raw, 'gh-axi returned an unexpected response shape')
    return []

def api_rows(endpoint, jq):
    return [json.loads(base64.b64decode(s).decode()) for s in axi_lines('GET', endpoint, jq + '|@base64')]

def pr(c, number):
    rows = api_rows(f'/repos/{c["repository"]}/pulls/{number}', '[.number,.head.sha,.user.login,.base.ref,.state]|@json')
    require(len(rows) == 1 and isinstance(rows[0], list) and len(rows[0]) == 5, 'unreadable PR response')
    n, head, author, base, state = rows[0]
    require(n == number and isinstance(head, str) and SHA.fullmatch(head) and isinstance(author, str) and isinstance(base, str) and isinstance(state, str), 'unreadable PR fields')
    return head, author, base, state

def pages(c, suffix, jq, page_size=20):
    page = 1
    while True:
        rows = api_rows(f'/repos/{c["repository"]}/{suffix}{"&" if "?" in suffix else "?"}per_page={page_size}&page={page}', jq)
        require(len(rows) <= page_size, 'unreadable forge page')
        yield from rows
        if len(rows) < page_size:
            return
        page += 1
        require(page <= 100, 'forge pagination exceeded 100 pages')

def key(c, number, head):
    return f'{c["repository"].lower()}#{number}@{head}'

def ledger():
    if not LEDGER.exists():
        return {'version': 1, 'records': {}}
    value = read_json(LEDGER)
    require(isinstance(value, dict) and value.get('version') == 1 and isinstance(value.get('records'), dict), 'review ledger is invalid')
    return value

def save(value):
    LEDGER.parent.mkdir(parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix='.review-post-', dir=LEDGER.parent)
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(value, f, sort_keys=True, indent=2)
            f.write('\n')
            f.flush()
            os.fsync(f.fileno())
        os.replace(name, LEDGER)
    finally:
        if os.path.exists(name):
            os.unlink(name)

@contextlib.contextmanager
def locked():
    LEDGER.parent.mkdir(parents=True, exist_ok=True)
    with LOCK.open('a+') as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        yield

def artifacts(number, task, verdict):
    require(TASK.fullmatch(task), 'invalid task id')
    require(verdict in VERDICTS, 'verdict must be MINOR, MAJOR, BLOCK or CLEAN')
    post = DATA / task / f'pr-{number}-post.md'
    require(post.is_file() and post.stat().st_size > 0, f'missing review artifact: {post.name}')
    body = post.read_text().strip()
    require(body, 'empty review artifact')
    inline = DATA / task / f'pr-{number}-inline.json'
    comments = read_json(inline) if inline.exists() else []
    if isinstance(comments, dict):
        comments = comments.get('comments')
    require(isinstance(comments, list), 'inline comments must be an array')
    for item in comments:
        require(isinstance(item, dict) and isinstance(item.get('path'), str) and isinstance(item.get('line'), int) and item['line'] > 0 and isinstance(item.get('body'), str) and item['body'].strip(), 'invalid inline comment')
        require(item.get('side', 'RIGHT') == 'RIGHT', 'inline comment side must be RIGHT')
    return body, comments

def validate_review_record(c, number, head, verdict, record):
    require(isinstance(record, dict), 'review record must be an object')
    required = ('repository', 'pr', 'reviewedHead', 'reviewedBase', 'mergeBase', 'verdict', 'findings', 'evidenceRequirements')
    require(all(field in record for field in required), 'review record missing required identity, findings, or evidence field')
    require(isinstance(record['repository'], str) and record['repository'].casefold() == c['repository'].casefold() and record['pr'] == number and record['reviewedHead'] == head and record['verdict'] == verdict, 'review record identity or verdict differs from this PR head')
    require(all(isinstance(record[field], str) and SHA.fullmatch(record[field]) for field in ('reviewedHead', 'reviewedBase', 'mergeBase')), 'review record base and merge-base must be full SHAs')
    require(isinstance(record['evidenceRequirements'], list) and all(isinstance(item, str) and item.strip() for item in record['evidenceRequirements']), 'review record evidence requirements must be text entries')
    require(isinstance(record['findings'], list), 'review record findings must be an array')
    ids = set()
    for finding in record['findings']:
        require(isinstance(finding, dict) and isinstance(finding.get('id'), str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,79}', finding['id']) and isinstance(finding.get('summary'), str) and finding['summary'].strip(), 'review record finding needs a stable id and summary')
        require(finding['id'] not in ids, 'review record finding ids must be unique')
        ids.add(finding['id'])
        require(isinstance(finding.get('evidenceRequirements'), list) and all(isinstance(item, str) and item.strip() for item in finding['evidenceRequirements']), 'review record finding evidence requirements must be text entries')
    stored = dict(record)
    stored['repository'] = c['repository'].lower()
    return stored

def review_record(c, number, task, head, verdict):
    path = DATA / task / f'pr-{number}-review.json'
    return validate_review_record(c, number, head, verdict, read_json(path))

def record_complete(c, number, head, rec):
    try:
        validate_review_record(c, number, head, rec['verdict'], rec['review'])
        return True
    except (Refusal, KeyError):
        return False

def task_terminal(task):
    path = STATE / f'{task}.status'
    if not path.is_file():
        return None
    lines = path.read_text().splitlines()
    terminal = [s.split(':', 1)[0] for s in lines if s.startswith(('done:', 'failed:', 'needs-decision:', 'blocked:'))]
    return terminal[-1] if terminal else None

def completed(task):
    return task_terminal(task) == 'done'

def review_marker(c, number, head, task):
    return f'<!-- fm-review-post v1 {c["repository"].lower()}#{number}@{head} task={task} -->'

def github_reviews(c, number):
    return list(pages(c, f'pulls/{number}/reviews', '.[]|[.id,.commit_id,((.body//"")[:500])]|@json', 5))

def find_review(c, number, head, task):
    marker = review_marker(c, number, head, task)
    found = [r for r in github_reviews(c, number) if isinstance(r, list) and len(r) == 3 and r[1] == head and isinstance(r[2], str) and marker in r[2]]
    require(len(found) <= 1, 'ambiguous matching GitHub reviews')
    return found[0][0] if found else None

def post_review(c, number, head, task, label, verdict, body, comments):
    marker = review_marker(c, number, head, task)
    fields = [f'commit_id={head}', 'event=COMMENT', f'body={marker}\n\n**Firstmate {label}: {verdict}** at {head[:9]}\n\n{body}']
    for item in comments:
        for name in ('path', 'line', 'body'):
            fields.append(f'comments[][{name}]={item[name]}')
        fields.append('comments[][side]=RIGHT')
    rows = axi_lines('POST', f'/repos/{c["repository"]}/pulls/{number}/reviews', '.id|tostring', fields)
    require(len(rows) == 1 and rows[0].isdigit(), 'GitHub did not return a review id')
    return int(rows[0])

def channel_call(method, payload):
    command = [os.environ.get('FM_REVIEW_PLAYBOT', str(ROOT / 'bin/fm-playbot-lanes.mjs')), 'call', method, '-']
    if command[0].endswith('.mjs'):
        command.insert(0, 'node')
    p = subprocess.run(command, input=json.dumps(payload), text=True, capture_output=True)
    if p.returncode:
        raise Refusal(f'Playbot {method} failed ({p.returncode}): {p.stderr.strip() or p.stdout.strip()}')
    try:
        return json.loads(p.stdout)
    except ValueError as exc:
        raise Refusal(f'Playbot {method} returned unreadable JSON') from exc

def channel_messages(c):
    cursor = 0
    for _ in range(1000):
        result = channel_call('read_channel', {'project': c['project'], 'channel': c['channel'], 'after': cursor, 'limit': 40})
        require(isinstance(result, dict) and isinstance(result.get('messages'), list) and isinstance(result.get('hasMore'), bool), 'unreadable channel page')
        messages = result['messages']
        for m in messages:
            require(isinstance(m, dict) and isinstance(m.get('id'), str) and isinstance(m.get('seq'), int), 'unreadable channel message')
            yield m
        if not result['hasMore']:
            return
        require(messages and max(m['seq'] for m in messages) > cursor, 'channel pagination did not advance')
        cursor = max(m['seq'] for m in messages)
    raise Refusal('channel pagination exceeded 1000 pages')

def notice_body(recipient, number, verdict, head, token):
    return f'@{recipient["label"]} Firstmate review: {verdict} for PR {number} at {head[:9]}. [fm-review-post:{token}]'

def notice_found(c, token):
    matching = [m for m in channel_messages(c) if isinstance(m.get('text'), str) and f'[fm-review-post:{token}]' in m['text']]
    require(len(matching) <= 1, 'ambiguous matching channel notices')
    return matching[0]['id'] if matching else None

def valid_links(links):
    require(isinstance(links, list) and all(isinstance(x, str) and re.fullmatch(r'https?://[^\s]+', x) for x in links), 'links must be plain HTTP URL strings')
    return links

def post(c, args):
    require(SHA.fullmatch(args.head), 'reviewed head must be a full 40-character SHA')
    require(args.verdict in VERDICTS, 'verdict must be MINOR, MAJOR, BLOCK or CLEAN')
    links = valid_links(read_json(Path(args.links_json)) if args.links_json else [f'https://github.com/{c["repository"]}/pull/{args.pr}'])
    with locked():
        value = ledger()
        k = key(c, args.pr, args.head)
        rec = value['records'].get(k, {'task': args.task, 'verdict': args.verdict, 'state': 'finished-not-posted'})
        require(rec.get('state') != 'baseline', 'imported historical head requires explicit track before posting')
        require(rec.get('task') == args.task and rec.get('verdict') == args.verdict, 'head has conflicting review assignment')
        head, author, base, state = pr(c, args.pr)
        require(head == args.head, 'stale review: PR head changed')
        require(base == c['base'] and state == 'open', 'PR is not open against configured base')
        decision = rec.get('decision')
        if decision:
            rows = api_rows(f'/repos/{c["repository"]}/pulls/{args.pr}', '[.head.sha,.base.sha]|@json')
            require(len(rows) == 1 and rows[0] == [args.head, decision['base']], 'stale review: PR head or base changed')
            require(decision['head'] == args.head and decision['scope'] not in ('refresh', 'equivalent'), 'inherited or refreshed verdict is not a fresh review')
        recipient = next((value for login, value in c['authors'].items() if login.casefold() == author.casefold()), None)
        require(recipient is not None, f'unmapped PR author: {author}')
        hold_file = STATE / 'pr-review-hold.txt'
        require(not rec.get('hold') and not (hold_file.exists() and str(args.pr) in hold_file.read_text().split()), 'review is held')
        if rec.get('state') == 'posted':
            require(rec.get('github_review_id') and rec.get('notice_id') and record_complete(c, args.pr, args.head, rec), 'posted record lacks complete review identity or publication receipts')
            print(f'posted: review {rec["github_review_id"]}, notice {rec["notice_id"]} (already complete)')
            return
        if not rec.get('github_review_id') and not rec.get('github_attempted'):
            artifacts(args.pr, args.task, args.verdict)
            require(completed(args.task), 'review task has no durable done status')
        if not rec.get('github_review_id'):
            metadata = review_record(c, args.pr, args.task, args.head, args.verdict)
            rec['review'] = metadata
        require(record_complete(c, args.pr, args.head, rec), 'review record is incomplete')
        rec.update({'task': args.task, 'verdict': args.verdict, 'state': 'finished-not-posted'})
        value['records'][k] = rec
        save(value)
        if not rec.get('github_review_id'):
            found = find_review(c, args.pr, args.head, args.task)
            if found is None:
                body, comments = artifacts(args.pr, args.task, args.verdict)
                require(completed(args.task), 'review task has no durable done status')
                rec['github_attempted'] = True
                save(value)
                try:
                    post_review(c, args.pr, args.head, args.task, args.label, args.verdict, body, comments)
                except Refusal:
                    found = find_review(c, args.pr, args.head, args.task)
                    if found is None:
                        raise
            found = find_review(c, args.pr, args.head, args.task)
            require(found is not None, 'GitHub review publication unconfirmed')
            rec['github_review_id'] = found
            save(value)
        token = rec.setdefault('notice_token', str(uuid.uuid4()))
        save(value)
        found = notice_found(c, token)
        if found is None:
            rec['notice_attempted'] = True
            save(value)
            payload = {'project': c['project'], 'channel': c['channel'], 'body': notice_body(recipient, args.pr, args.verdict, args.head, token), 'links': links, 'mentions': [{'type': recipient['type'], 'id': recipient['id']}], 'clientMessageId': token}
            try:
                result = channel_call('post_channel_message', payload)
            except Refusal:
                result = {'delivery': {'state': 'unknown'}}
            if result.get('delivery', {}).get('state') == 'confirmed':
                rec['notice_id'] = result.get('messageId')
                save(value)
            found = notice_found(c, token)
        require(found is not None, 'channel notice delivery unconfirmed; review is published and notice remains pending')
        rec['notice_id'] = found
        rec['state'] = 'posted'
        save(value)
        print(f'posted: review {rec["github_review_id"]}, notice {found}')

def track(c, args):
    require(SHA.fullmatch(args.head), 'reviewed head must be a full 40-character SHA')
    require(TASK.fullmatch(args.task) and args.verdict in VERDICTS, 'invalid task or verdict')
    with locked():
        value = ledger()
        k = key(c, args.pr, args.head)
        old = value['records'].get(k)
        require(old is None or old.get('task') in (None, args.task), 'head already assigned to another task')
        if old is None:
            old = {'state': 'in-review'}
        require(old.get('state') != 'posted' or old.get('verdict') == args.verdict, 'posted verdict cannot change')
        old.update({'task': args.task, 'verdict': args.verdict})
        if old['state'] == 'baseline':
            old['state'] = 'in-review'
        value['records'][k] = old
        save(value)
    print(f'tracked: {args.pr}@{args.head[:9]}')

def release(c, args):
    require(SHA.fullmatch(args.head), 'reviewed head must be a full 40-character SHA')
    with locked():
        value = ledger()
        rec = value['records'].get(key(c, args.pr, args.head))
        require(rec is not None and rec.get('hold'), 'no imported hold for this head')
        rec.pop('hold')
        save(value)
    print(f'released: {args.pr}@{args.head[:9]}')

def check(c):
    with locked():
        value = ledger()
        open_rows = list(pages(c, f'pulls?state=open&base={quote(c["base"], safe="")}', '.[]|[.number,.head.sha,.user.login]|@json'))
        require(all(isinstance(r, list) and len(r) == 3 and isinstance(r[0], int) and isinstance(r[1], str) and SHA.fullmatch(r[1]) and isinstance(r[2], str) for r in open_rows), 'unreadable forge answer')
        wake = []
        changed = False
        held = set()
        hold_file = STATE / 'pr-review-hold.txt'
        if hold_file.exists():
            held = set(hold_file.read_text().split())
        for number, head, _ in open_rows:
            rec = value['records'].get(key(c, number, head))
            if str(number) in held or rec and rec.get('hold'):
                continue
            if rec and rec.get('state') == 'posted':
                if rec.get('github_review_id') and rec.get('notice_id') and record_complete(c, number, head, rec):
                    continue
                wake.append(f'{number}@{head[:9]} review identity or publication receipt missing')
                continue
            if rec and rec.get('task'):
                if rec.get('state') == 'baseline':
                    continue
                try:
                    ready = bool(rec.get('verdict')) and completed(rec['task']) and bool(artifacts(number, rec['task'], rec['verdict']))
                    if ready:
                        metadata = review_record(c, number, rec['task'], head, rec['verdict'])
                        rec['review'] = metadata
                        changed = True
                except Refusal:
                    ready = False
                if ready:
                    if rec['state'] != 'finished-not-posted':
                        rec['state'] = 'finished-not-posted'
                        changed = True
                    wake.append(f'{number}@{head[:9]} finished-not-posted')
                elif task_terminal(rec['task']) == 'failed':
                    wake.append(f'{number}@{head[:9]} unreviewed (review task failed)')
                elif task_terminal(rec['task']) == 'done':
                    wake.append(f'{number}@{head[:9]} review artifacts or verdict invalid')
            elif not rec or rec.get('state') == 'needs-review':
                label = rec.get('decision', {}).get('scope', 'full') if rec else 'full'
                wake.append(f'{number}@{head[:9]} unreviewed ({label})')
        if changed:
            save(value)
        if wake:
            print(f'review-post: {c["repository"]} {c["base"]}: ' + ', '.join(wake))
        if os.environ.get('FM_REVIEW_COUNTS') == '1':
            print(f'counts: source_open={len(open_rows)} observed_open={len(open_rows)} wake={len(wake)}')

def import_legacy(c, value, path):
    count = 0
    if not path:
        return count
    for line in Path(path).read_text().splitlines():
        match = re.match(r'^(\d+) ([0-9a-f]{40}) (\S+)(?: (\S+))?', line)
        if not match:
            continue
        n, head, status, task = match.groups()
        k = key(c, int(n), head)
        if k in value['records']:
            continue
        rec = {'state': 'baseline', 'legacy_status': status}
        if 'held' in status.lower() or status == 'DEFERRED':
            rec['hold'] = True
        if task and TASK.fullmatch(task) and not re.fullmatch(r'\d{4}-\d{2}-\d{2}', task):
            if status in ('REVIEWING', 'IN-REVIEW', 'QUEUED') or status in VERDICTS:
                rec['task'] = task
        value['records'][k] = rec
        count += 1
    return count

def arm(c, args):
    old_id = args.legacy_check
    require(not old_id or TASK.fullmatch(old_id), 'invalid legacy check id')
    check_path = STATE / 'review-post.check.sh'
    require(not check_path.exists(), 'review-post check already armed')
    known_old = STATE / 'arshnoor-pr-review.check.sh'
    require(not known_old.exists() or old_id == 'arshnoor-pr-review', 'legacy review check still armed; pass --legacy-check arshnoor-pr-review')
    legacy_path = STATE / f'{old_id}.check.sh' if old_id else None
    if legacy_path:
        require(legacy_path.exists(), f'legacy check absent: {old_id}')
        require(args.legacy_ledger, 'legacy ledger required when replacing an old check')
    with locked():
        value = ledger()
        imported = import_legacy(c, value, args.legacy_ledger)
        open_rows = list(pages(c, f'pulls?state=open&base={quote(c["base"], safe="")}', '.[]|[.number,.head.sha,.user.login]|@json'))
        require(all(isinstance(r, list) and len(r) == 3 and isinstance(r[0], int) and isinstance(r[1], str) and SHA.fullmatch(r[1]) for r in open_rows), 'unreadable forge answer')
        save(value)
        STATE.mkdir(parents=True, exist_ok=True)
        check_path.write_text(f'#!/usr/bin/env bash\nFM_HOME={shlex.quote(str(HOME))} exec {shlex.quote(sys.executable)} {shlex.quote(str(Path(__file__).resolve()))} check\n')
        check_path.chmod(0o700)
        try:
            run(str(ROOT / 'bin/fm-check-register.sh'), 'review-post')
            if old_id:
                run(str(ROOT / 'bin/fm-check-unregister.sh'), old_id)
        except Refusal:
            run(str(ROOT / 'bin/fm-check-unregister.sh'), 'review-post')
            raise
    print(f'armed: source_open={len(open_rows)} observed_open={len(open_rows)} imported={imported}')

def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    post_p = sub.add_parser('post')
    post_p.add_argument('pr', type=int)
    post_p.add_argument('task')
    post_p.add_argument('head')
    post_p.add_argument('label', choices=['review', 're-review'])
    post_p.add_argument('verdict')
    post_p.add_argument('--links-json')
    track_p = sub.add_parser('track')
    track_p.add_argument('pr', type=int)
    track_p.add_argument('task')
    track_p.add_argument('head')
    track_p.add_argument('verdict')
    release_p = sub.add_parser('release')
    release_p.add_argument('pr', type=int)
    release_p.add_argument('head')
    sub.add_parser('check')
    arm_p = sub.add_parser('arm')
    arm_p.add_argument('--legacy-ledger')
    arm_p.add_argument('--legacy-check')
    sub.add_parser('disarm')
    args = parser.parse_args()
    try:
        c = config()
        if args.command == 'post':
            post(c, args)
        elif args.command == 'track':
            track(c, args)
        elif args.command == 'release':
            release(c, args)
        elif args.command == 'check':
            check(c)
        elif args.command == 'arm':
            arm(c, args)
        elif args.command == 'disarm':
            run(str(ROOT / 'bin/fm-check-unregister.sh'), 'review-post')
    except Refusal as exc:
        print(f'fm-review-post: {exc}', file=sys.stderr)
        return 1
    return 0

if __name__ == '__main__':
    sys.exit(main())
