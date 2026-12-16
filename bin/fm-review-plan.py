#!/usr/bin/env python3
"""Plan a PR review against the existing review-post ledger.

Usage: fm-review-plan.py PR --repo PATH --head SHA --base SHA --conflict-provenance clean|conflict|unknown [--conflict-file PATH ...] [--brief PATH]

The caller supplies a read-only repository containing the exact PR and base objects.
Only a documented clean conflict provenance permits equivalence inheritance.
The command never starts a reviewer or posts a review.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

spec = importlib.util.spec_from_file_location('review_post', Path(__file__).with_name('fm-review-post.py'))
post = importlib.util.module_from_spec(spec)
spec.loader.exec_module(post)


def git(repo, *args, check=True):
    p = subprocess.run(['git', '-C', str(repo), *args], text=True, capture_output=True)
    if check and p.returncode:
        raise post.Refusal(f'git {args[0]} failed: {p.stderr.strip()}')
    return p


def single_base(repo, head, base):
    result = git(repo, 'merge-base', '--all', head, base).stdout.splitlines()
    post.require(len(result) == 1 and post.SHA.fullmatch(result[0]), 'ambiguous or missing merge base')
    return result[0]


def commits(repo, start, end):
    rows = git(repo, 'rev-list', '--reverse', '--ancestry-path', f'{start}..{end}').stdout.splitlines()
    post.require(rows and all(post.SHA.fullmatch(x) for x in rows), 'missing commit range')
    full = git(repo, 'rev-list', '--count', f'{start}..{end}').stdout.strip()
    post.require(int(full) == len(rows), 'ambiguous commit correspondence')
    for sha in rows:
        parents = git(repo, 'rev-list', '--parents', '-n', '1', sha).stdout.split()
        post.require(len(parents) == 2, 'merge commit or ambiguous commit correspondence')
    return rows


def changed(repo, start, end):
    raw = git(repo, 'diff', '--name-status', '-z', '-M', start, end).stdout.split('\0')
    paths = []
    i = 0
    while i < len(raw) and raw[i]:
        status = raw[i]
        i += 1
        if status[0] in 'RC':
            paths.extend(raw[i:i + 2]); i += 2
        else:
            paths.append(raw[i]); i += 1
    return sorted(set(paths))


def tree(repo, sha):
    return git(repo, 'rev-parse', f'{sha}^{{tree}}').stdout.strip()


def equivalent(repo, old_base, old_head, new_base, new_head):
    old = commits(repo, old_base, old_head)
    new = commits(repo, new_base, new_head)
    post.require(len(old) == len(new), 'commit range lengths differ')
    # An identical old patch series must replay cleanly on the new base. The
    # resulting tree ID covers paths, content, symlinks, executable modes and
    # binary blobs; patch-id alone cannot establish any of those.
    with tempfile.TemporaryDirectory(prefix='fm-review-replay-') as tmp:
        clone = Path(tmp) / 'repo'
        git(repo, 'clone', '--quiet', '--shared', '--no-checkout', str(repo), str(clone))
        git(clone, 'checkout', '--quiet', '--detach', new_base)
        for commit in old:
            p = git(clone, '-c', 'user.name=Review Replay', '-c', 'user.email=review-replay@invalid', 'cherry-pick', commit, check=False)
            post.require(p.returncode == 0, 'original commit range conflicts or cannot replay on current base')
        post.require(tree(clone, 'HEAD') == tree(repo, new_head), 'replayed tracked tree differs from proposed head')
        # Range-diff exposes changed commit correspondence even if the final
        # tree happens to cancel out an added or altered intermediate commit.
        range_diff = git(repo, 'range-diff', '--no-color', f'{old_base}..{old_head}', f'{new_base}..{new_head}').stdout
        post.require(all(re.match(r'^\s*\d+:\s+[0-9a-f]+\s+=\s+\d+:', line) for line in range_diff.splitlines() if line.strip()), 'commit ranges differ')
    return True


def changed_since_review(repo, old_base, old_head, new_base, new_head):
    old = commits(repo, old_base, old_head)
    with tempfile.TemporaryDirectory(prefix='fm-review-delta-') as tmp:
        clone = Path(tmp) / 'repo'
        git(repo, 'clone', '--quiet', '--shared', '--no-checkout', str(repo), str(clone))
        git(clone, 'checkout', '--quiet', '--detach', new_base)
        for commit in old:
            result = git(clone, '-c', 'user.name=Review Replay', '-c', 'user.email=review-replay@invalid', 'cherry-pick', commit, check=False)
            if result.returncode:
                files = git(clone, 'diff', '--name-only', '--diff-filter=U').stdout.splitlines()
                raise post.Refusal('reproduced conflict: ' + ', '.join(files or ['unknown files']))
        return changed(clone, 'HEAD', new_head)


def latest_review(c, number, records, repo, head):
    candidates = []
    prefix = f'{c["repository"].lower()}#{number}@'
    for key, row in records.items():
        if not key.startswith(prefix) or not isinstance(row, dict) or not row.get('review') or row['review'].get('inheritedFrom'):
            continue
        review = row['review']
        prior = review.get('reviewedHead')
        if not prior or not post.record_complete(c, number, prior, row):
            continue
        # A rebase removes ancestry between the old and new head. Prefer a
        # uniquely ordered reviewed history, but do not guess among forks.
        if git(repo, 'cat-file', '-e', f'{prior}^{{commit}}', check=False).returncode:
            continue
        candidates.append(row)
    if not candidates:
        return None
    maximal = []
    for row in candidates:
        sha = row['review']['reviewedHead']
        if not any(other is not row and git(repo, 'merge-base', '--is-ancestor', sha, other['review']['reviewedHead'], check=False).returncode == 0 for other in candidates):
            maximal.append(row)
    post.require(len(maximal) == 1, 'ambiguous reviewed ancestry')
    return maximal[0]


def snapshot(c, number):
    rows = post.api_rows(f'/repos/{c["repository"]}/pulls/{number}', '[.number,.head.sha,.base.sha,.base.ref,.state]|@json')
    post.require(len(rows) == 1 and len(rows[0]) == 5, 'unreadable PR identity')
    n, head, base, ref, state = rows[0]
    post.require(n == number and post.SHA.fullmatch(head or '') and post.SHA.fullmatch(base or '') and ref == c['base'] and state == 'open', 'PR identity changed or is not open')
    return head, base


def impact(repo, old_head, head, paths, findings):
    if not paths:
        return 'verify', 'new head has no identifiable changed paths', []
    kinds = []
    consumers = []
    for path in paths:
        name = Path(path).name
        if re.search(r'(^|/)(config|generated|gen|fixtures?)(/|$)', path, re.I) or path.startswith('.github/workflows/') or name in ('package.json', 'Cargo.toml', 'Makefile', 'CMakeLists.txt', 'build.gradle') or name.endswith(('.json', '.yaml', '.yml', '.toml', '.lock')):
            kinds.append('configuration, generated data or contract')
        elif re.search(r'(^|/)(docs?|tests?)(/|$)', path, re.I) or name.endswith(('.md', '.rst')):
            kinds.append('documentation, fixture or test')
        else:
            kinds.append('implementation')
        # Conservatively widen when references cannot be identified.
        stem = Path(path).stem
        if stem:
            p = git(repo, 'grep', '-l', '-F', stem, head, '--', ':!'+path, check=False)
            if p.returncode == 0:
                consumers.extend(line.split(':', 1)[-1] for line in p.stdout.splitlines())
    if len(paths) > 8 or len(set(kinds)) > 1:
        return 'full', 'material or mixed boundary change', sorted(set(consumers))
    if 'implementation' in kinds and not consumers:
        return 'full', 'implementation impact cannot be established', []
    if 'configuration, generated data or contract' in kinds:
        return 'targeted', 'configuration, generated data or contract changed', sorted(set(consumers))
    if 'documentation, fixture or test' in kinds:
        return 'targeted', 'documentation, fixture or test meaning changed', sorted(set(consumers))
    return 'scoped', 'narrow implementation change', sorted(set(consumers))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('pr', type=int)
    parser.add_argument('--repo', type=Path, required=True)
    parser.add_argument('--head', required=True)
    parser.add_argument('--base', required=True)
    parser.add_argument('--conflict-provenance', choices=['clean', 'conflict', 'unknown'], default='unknown')
    parser.add_argument('--conflict-file', action='append', default=[])
    parser.add_argument('--brief', type=Path)
    parser.add_argument('--receipt', action='append', default=[], metavar='REQUIREMENT=PATH')
    args = parser.parse_args()
    c = post.config()
    post.require(post.SHA.fullmatch(args.head) and post.SHA.fullmatch(args.base), 'head and base must be full SHAs')
    post.require(args.repo.is_dir(), 'repository is absent')
    for sha in (args.head, args.base):
        git(args.repo, 'cat-file', '-e', f'{sha}^{{commit}}')
    with post.locked():
        value = post.ledger()
        post.require(snapshot(c, args.pr) == (args.head, args.base), 'PR head or base changed before decision')
        row = value['records'].get(post.key(c, args.pr, args.head), {})
        prior = latest_review(c, args.pr, value['records'], args.repo, args.head)
        new_merge = single_base(args.repo, args.head, args.base)
        scope, reason, paths, consumers = 'full', 'first review or no complete reviewed ancestor', [], []
        inherited = None
        if prior:
            old = prior['review']
            old_head, old_base, old_merge = (old[k] for k in ('reviewedHead', 'reviewedBase', 'mergeBase'))
            post.require(single_base(args.repo, old_head, old_base) == old_merge, 'recorded merge base no longer matches history')
            if args.head == old_head and args.base == old_base:
                scope, reason = 'refresh', 'head and base unchanged; refresh checks and evidence receipts'
                inherited = old_head
            elif args.conflict_provenance == 'conflict' or args.conflict_file:
                scope, reason = 'verify', 'recorded conflict resolution requires review'
                paths = sorted(set(args.conflict_file))
            elif args.head == old_head:
                scope, reason = 'full', 'base moved; integration impact requires review'
                paths = changed(args.repo, old_base, args.base)
            else:
                try:
                    paths = changed_since_review(args.repo, old_merge, old_head, new_merge, args.head)
                except post.Refusal as exc:
                    scope, reason = 'verify', str(exc)
                    paths = changed(args.repo, new_merge, args.head)
                if args.conflict_provenance == 'clean' and scope != 'verify':
                    try:
                        equivalent(args.repo, old_merge, old_head, new_merge, args.head)
                        scope, reason, inherited = 'equivalent', 'original commit range replays cleanly to identical tracked tree and modes; provenance clean', old_head
                    except post.Refusal as exc:
                        reason = str(exc)
                if scope == 'full' and reason != 'first review or no complete reviewed ancestor':
                    scope, impact_reason, consumers = impact(args.repo, old_head, args.head, paths, old['findings'])
                    reason += '; ' + impact_reason
                elif scope == 'full' and args.conflict_provenance != 'clean':
                    scope, reason = 'verify', 'conflict provenance unknown; equivalence cannot be established'
                    _, impact_reason, consumers = impact(args.repo, old_head, args.head, paths, old['findings'])
                    reason += '; ' + impact_reason
        if scope == 'verify' and not paths and prior and args.head != prior['review']['reviewedHead']:
            paths = changed(args.repo, prior['review']['reviewedHead'], args.head)
        decision = {'scope': scope, 'reason': reason, 'reviewedHead': prior['review']['reviewedHead'] if prior else None,
                    'head': args.head, 'base': args.base, 'mergeBase': new_merge,
                    'reviewedBase': prior['review']['reviewedBase'] if prior else None,
                    'diffRange': f'{new_merge}..{args.head}',
                    'changedSinceReviewed': f"{prior['review']['reviewedHead']}..{args.head}" if prior else None, 'paths': paths,
                    'consumers': consumers,
                    'contracts': [path for path in paths if re.search(r'(^|/)(config|generated|gen|fixtures?)(/|$)', path, re.I) or Path(path).suffix in ('.json', '.yaml', '.yml', '.toml', '.lock')],
                    'conflictFiles': sorted(set(args.conflict_file)),
                    'findings': prior['review']['findings'] if prior else [], 'evidenceRequirements': prior['review']['evidenceRequirements'] if prior else []}
        if prior and args.receipt:
            required = set(prior['review']['evidenceRequirements'])
            for finding in prior['review']['findings']:
                required.update(finding['evidenceRequirements'])
            receipts = dict(prior['review'].get('evidenceReceipts', {}))
            for value_text in args.receipt:
                requirement, separator, path_text = value_text.partition('=')
                post.require(separator and requirement in required and path_text, 'receipt must name an outstanding evidence requirement and path')
                path = Path(path_text)
                post.require(path.is_file(), f'evidence receipt absent: {path}')
                content = path.read_bytes()
                post.require(content, f'evidence receipt empty: {path}')
                receipts[requirement] = {'received': True, 'sha256': hashlib.sha256(content).hexdigest(), 'accepted': False}
            if scope == 'refresh':
                row.setdefault('review', dict(prior['review']))['evidenceReceipts'] = receipts
            decision['evidenceReceipts'] = receipts
        if scope in ('scoped', 'targeted', 'verify'):
            decision['reviewInstructions'] = 'Review the changed paths and behavior, listed consumers and contracts, and every outstanding finding. Use the current PR diff only for context.'
        elif scope == 'full':
            decision['reviewInstructions'] = 'Review the full effective PR change and every outstanding finding.'
        if inherited:
            decision['inheritedFrom'] = inherited
            if scope == 'equivalent':
                source = prior['review']
                review = dict(source)
                review.update(reviewedHead=args.head, reviewedBase=args.base, mergeBase=new_merge, inheritedFrom=inherited, reviewKind=scope)
                if 'evidenceReceipts' in decision:
                    review['evidenceReceipts'] = decision['evidenceReceipts']
                row.update(review=review, verdict=source['verdict'], state='inherited', decision=decision)
            else:
                row['decision'] = decision
        else:
            row.update(state='needs-review', decision=decision)
            row.pop('task', None)
        # Recheck both refs immediately before persisting. A stale planner
        # cannot install a decision for a head or base that moved meanwhile.
        post.require(snapshot(c, args.pr) == (args.head, args.base), 'PR head or base changed before persistence')
        value['records'][post.key(c, args.pr, args.head)] = row
        post.save(value)
    if args.brief:
        args.brief.parent.mkdir(parents=True, exist_ok=True)
        args.brief.write_text(json.dumps(decision, indent=2, sort_keys=True) + '\n')
    print(json.dumps(decision, sort_keys=True))


if __name__ == '__main__':
    try:
        main()
    except post.Refusal as exc:
        print(f'fm-review-plan: {exc}', file=sys.stderr)
        sys.exit(1)
