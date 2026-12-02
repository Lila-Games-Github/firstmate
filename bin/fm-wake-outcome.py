#!/usr/bin/env python3
"""Internal wake-outcome codec; fm-wake-outcome.sh and the queue lock own access.

Field semantics are owned by docs/wake-outcomes.md.
All mutating subcommands require the caller to hold FM_WAKE_QUEUE_LOCK.
No subprocesses, forge actions, or approval decisions occur here.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
import uuid


class Invalid(Exception):
    pass


def text(value):
    return isinstance(value, str) and bool(value.strip()) and not any(c in value for c in '\r\n\t')


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), allow_nan=False)


def same_facts(left, right):
    # Python equality collapses JSON true/1 and false/0. A type change must
    # reopen evaluation just like any other changed producer fact.
    return encode(left) == encode(right)


def facts(value):
    parsed = json.loads(value, parse_constant=lambda v: (_ for _ in ()).throw(Invalid('nonfinite facts')))
    if not isinstance(parsed, dict):
        raise Invalid('facts must be a JSON object')
    return parsed


def safe_read(path):
    try:
        info = path.lstat()
    except FileNotFoundError:
        return ''
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise Invalid(f'not a regular private file: {path}')
    return path.read_text()


def atomic(path, content):
    safe_read(path)
    fd, name = tempfile.mkstemp(prefix=f'.{path.name}.tmp.', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            stream.write(content)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(name, path)
    finally:
        if os.path.exists(name):
            os.unlink(name)


def valid_record(r):
    if not isinstance(r, dict) or r.get('version') != 1:
        return False
    if r.get('type') == 'resume':
        return (text(r.get('outcome_id')) and isinstance(r.get('facts'), dict)
                and r.get('reason') in ('changed', 'due') and type(r.get('recorded_at')) is int)
    if r.get('type') != 'outcome':
        return False
    if not {'waiting_since', 'owner', 'next_check', 'tracking'} <= r.keys():
        return False
    if not (text(r.get('id')) and type(r.get('sequence')) is int and r['sequence'] > 0
            and re.fullmatch('[a-f0-9]{64}', str(r.get('row_digest', '')))
            and r.get('actor') in ('main', 'branch') and text(r.get('subject'))
            and isinstance(r.get('facts'), dict) and text(r.get('detail'))
            and r.get('disposition') in ('done', 'waiting', 'stale')
            and type(r.get('recorded_at')) is int):
        return False
    if r['disposition'] == 'waiting':
        return (text(r.get('owner')) and text(r.get('tracking'))
                and type(r.get('next_check')) is int and r['next_check'] > r['recorded_at']
                and type(r.get('waiting_since')) is int and r['waiting_since'] <= r['recorded_at'])
    return all(r.get(k) is None for k in ('waiting_since', 'owner', 'next_check', 'tracking'))


def journal(state):
    records = []
    for line in safe_read(state / 'wake-outcomes.jsonl').splitlines():
        r = json.loads(line)
        if not valid_record(r):
            raise Invalid('malformed wake outcome journal')
        records.append(r)
    return records


def append(state, record):
    path = state / 'wake-outcomes.jsonl'
    safe_read(path)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'a') as stream:
        stream.write(encode(record) + '\n')
        stream.flush()
        os.fsync(stream.fileno())


def rows(queue):
    return [line for line in safe_read(queue).splitlines() if line]


def digest(row):
    return hashlib.sha256(row.encode()).hexdigest()


def identity(row):
    fields = row.split('\t')
    if len(fields) >= 7 and text(fields[5]):
        try:
            return fields[5], facts(fields[6]), True
        except (ValueError, Invalid):
            pass
    return f'{fields[2]}:{fields[3]}', {'payload': fields[4]}, False


def actionable(state, row):
    f = row.split('\t')
    if f[2] == 'check':
        return True
    if f[2] != 'signal':
        return False
    subject, data, structured = identity(row)
    # Internal status metadata captures the observed event, rather than the
    # mutable status file at a later acknowledgement.
    if structured and subject == f'signal:{f[3]}' and type(data.get('actionable')) is bool:
        return data['actionable']
    if re.search(r'(^|[\s:])(done|blocked|needs-decision)(?:\s|:|\[)', f[4]):
        return True
    key = f[3]
    if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]{0,63}\.(status|turn-ended)', key):
        return False
    path = state / re.sub(r'\.turn-ended$', '.status', key)
    try:
        content = safe_read(path)
    except (OSError, Invalid):
        return True
    return bool(re.search(r'^(done|blocked|needs-decision)(?:\s|:|\[)', content, re.M))


def latest_wait(records, subject):
    for r in reversed(records):
        if r['type'] == 'outcome' and r['subject'] == subject:
            return r if r['disposition'] == 'waiting' else None
    return None


def plan(records, subject, data, now):
    wait = latest_wait(records, subject)
    if wait is None:
        return None, '', False
    reason = 'changed' if not same_facts(data, wait['facts']) else 'due' if now >= wait['next_check'] else ''
    if not reason:
        return wait, '', True
    notified = any(r['type'] == 'resume' and r['outcome_id'] == wait['id']
                   and r['reason'] == reason and (reason == 'due' or same_facts(r['facts'], data))
                   for r in records)
    return wait, reason, notified


def record(args):
    claims = set(safe_read(Path(args.claims)).splitlines())
    if str(args.sequence) not in claims:
        raise Invalid('sequence was not presented to this actor')
    row = next((r for r in rows(args.queue) if r.split('\t')[1] == str(args.sequence)), None)
    if row is None:
        raise Invalid('sequence is no longer queued')
    records = journal(args.state)
    subject, data, _ = identity(row)
    now = int(time.time())
    waiting = args.disposition == 'waiting'
    previous = latest_wait(records, subject)
    since = previous['waiting_since'] if previous and same_facts(previous['facts'], data) else now
    r = dict(version=1, type='outcome', id=uuid.uuid4().hex, sequence=args.sequence,
             row_digest=digest(row), actor=args.actor, subject=subject, facts=data,
             disposition=args.disposition, detail=args.detail, recorded_at=now,
             waiting_since=since if waiting else None, owner=args.owner if waiting else None,
             next_check=args.next_check if waiting else None, tracking=args.tracking if waiting else None)
    if not valid_record(r):
        raise Invalid('invalid disposition; waiting requires owner, future next-check epoch, and tracking reference')
    append(args.state, r)
    print(encode(r))


def marker(state, blocked, queue_rows):
    path = state / '.wake-ack-refused'
    pending = {int(r.split('\t')[1]) for r in queue_rows if r.split('\t')[1].isdigit()}
    old = safe_read(path)
    if old:
        blocked = set(blocked) | set(json.loads(old)['sequences'])
    remaining = sorted(set(blocked) & pending)
    if remaining:
        atomic(path, encode(dict(version=1, sequences=remaining, recorded_at=int(time.time()))) + '\n')
    elif old:
        path.unlink()


def eligible(args):
    queue_rows = rows(args.queue)
    claims = set(safe_read(Path(args.claims)).splitlines())
    candidates = [r for r in queue_rows if r.split('\t')[1] in claims
                  and int(r.split('\t')[1]) <= args.cutoff]
    needed = [r for r in candidates if actionable(args.state, r)]
    try:
        records = journal(args.state) if needed else []
    except (OSError, ValueError, Invalid) as exc:
        # Missing proof cannot retire an action, but must not obstruct a
        # heartbeat or another row that never required proof.
        print(f'wake outcome: cannot verify dispositions: {exc}', file=sys.stderr)
        records = []
    latest = {r['row_digest']: r for r in records if r['type'] == 'outcome'}
    blocked = [int(r.split('\t')[1]) for r in needed if digest(r) not in latest]
    allowed = [r.split('\t')[1] for r in candidates if int(r.split('\t')[1]) not in blocked]
    atomic(Path(args.allowed), ''.join(s + '\n' for s in allowed))
    marker(args.state, blocked, queue_rows)
    if blocked:
        print('WAKE_ACK_REFUSED: missing dispositions for sequences ' + ','.join(map(str, blocked))
              + '; record them with bin/fm-wake-outcome.sh (see docs/wake-outcomes.md)', file=sys.stderr)
        return 4
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state', type=Path, required=True)
    parser.add_argument('--queue', type=Path, required=True)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('record')
    p.add_argument('--claims', required=True)
    p.add_argument('--actor', choices=['main', 'branch'], required=True)
    p.add_argument('--sequence', type=int, required=True)
    p.add_argument('--disposition', choices=['done', 'waiting', 'stale'], required=True)
    p.add_argument('--detail', required=True)
    p.add_argument('--owner')
    p.add_argument('--next-check', type=int)
    p.add_argument('--tracking')
    p = sub.add_parser('eligible')
    p.add_argument('--cutoff', type=int, required=True)
    p.add_argument('--claims', required=True)
    p.add_argument('--allowed', required=True)
    for name in ('plan', 'notified'):
        p = sub.add_parser(name)
        p.add_argument('subject')
        p.add_argument('facts')
    p = sub.add_parser('signal')
    p.add_argument('key')
    p.add_argument('content')
    sub.add_parser('refresh')
    sub.add_parser('validate')
    sub.add_parser('due')
    sub.add_parser('waiting')
    args = parser.parse_args()
    if args.command == 'record':
        record(args)
    elif args.command == 'eligible':
        return eligible(args)
    elif args.command in ('plan', 'notified'):
        data = facts(args.facts)
        if not text(args.subject):
            raise Invalid('empty subject')
        records = journal(args.state)
        now = int(time.time())
        wait, reason, folded = plan(records, args.subject, data, now)
        if args.command == 'notified':
            if wait and reason and not folded:
                append(args.state, dict(version=1, type='resume', outcome_id=wait['id'], facts=data,
                                        reason=reason, recorded_at=now))
        elif folded:
            return 3
        else:
            suffix = f' (waiting {max(0, now - wait["waiting_since"])}s; {reason})' if wait else ''
            print(encode(data) + '\t' + suffix)
    elif args.command == 'signal':
        data = dict(actionable=bool(re.search(r'\b(done|blocked|needs-decision)(?:\s|:|\[)', args.content)),
                    status_digest=digest(args.content))
        print(f'signal:{args.key}\t{encode(data)}')
    elif args.command == 'refresh':
        marker(args.state, [], rows(args.queue))
    elif args.command == 'validate':
        records = journal(args.state)
        print(f'records={len(records)} outcomes={sum(r["type"] == "outcome" for r in records)} resumes={sum(r["type"] == "resume" for r in records)}')
    elif args.command == 'due':
        records = journal(args.state)
        latest = {r['subject']: r for r in records if r['type'] == 'outcome'}
        now = int(time.time())
        for subject, wait in latest.items():
            if wait['disposition'] != 'waiting' or now < wait['next_check']:
                continue
            _, reason, folded = plan(records, subject, wait['facts'], now)
            if reason == 'due' and not folded:
                print(wait['id'] + '\t' + subject + '\t' + encode(wait['facts']))
    elif args.command == 'waiting':
        latest = {r['subject']: r for r in journal(args.state) if r['type'] == 'outcome'}
        print(sum(r['disposition'] == 'waiting' for r in latest.values()))
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, TypeError, Invalid) as exc:
        print(f'wake outcome: {exc}', file=sys.stderr)
        sys.exit(2)
