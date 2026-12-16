#!/usr/bin/env python3
"""fm-pr-comment-relay.py - relay new human PR comments straight to the task's worker.

Usage: fm-pr-comment-relay.py sweep [--dry-run]
       fm-pr-comment-relay.py register <task-id> <pr-url>
       fm-pr-comment-relay.py subscribe-review <pr-url>
       fm-pr-comment-relay.py inspect <pr-url>

bin/fm-watch.sh starts `sweep` detached at most once per FM_PR_COMMENT_RELAY_SECS
(default 60) so a reviewer's comment reaches the worker without a supervising
turn. One sweep holds an OS flock on state/.pr-comment-relay.lock; a sweep that
finds it held exits at once.

Scope. Every regular state/<id>.meta in this home whose last pr= line is a
canonical GitHub pull request URL (https://github.com/<owner>/<repo>/pull/<n>).
Any other pr= value, an invalid task id, or a symlinked record is rejected and
never read from the forge. Remote second mates run their own watcher, so each
home relays only its own tasks.
`subscribe-review` separately registers a canonical PR URL reviewed by this
home without recording pr= on a scout. It creates one URL-keyed subscription
in state/pr-review-subscriptions/, retained after scout cleanup. The existing
sweep delivers its new human comments as actionable supervisor check wakes,
never to the finished review worker. A same-home implementation owner with
pr= suppresses subscription wakes while present; the subscription persists
when that owner leaves. Multiple review scouts share one subscription.
Registration uses fm-check-register.sh's existing custom-check interface to
keep supervision active even when no ordinary task remains. Its no-op shim is
unregistered by the sweep after every subscription closes or merges.

Items. For each PR the sweep reads its state, then the conversation comments
(issues/<n>/comments), review summaries (pulls/<n>/reviews) and inline review
comments (pulls/<n>/comments) through `gh api`. An item is relayed when it is
new and written by a human with standing on the repository. Skipped, and
recorded as seen, are: authors whose type is Bot or whose login ends in [bot];
authors whose author_association is not OWNER, MEMBER or COLLABORATOR;
pending or empty-bodied reviews (their inline comments arrive as separate
items); any body containing REPLY_MARKER,
which workers put in their own PR replies; and any body that equals, after
whitespace folding, a review this home posted from data/*/pr-<n>-post.md or an
inline body in data/*/pr-<n>-inline.json, either whole or after its first line,
because posting may rewrite only the header line; a review whose first line
follows this home's header convention (OWN_HEADER_RE); and an inline comment
whose parent review is one of those. Author login cannot separate these,
because this home, its workers and the product owner may all post as one
account.

Delivery. Each item goes to the task through bin/fm-send.sh with
FM_SEND_IDEMPOTENT=1 and one plain-text argument, so a local worker gets an
inbox record, a Playbot lane gets a chat message (bin/fm-lane-send.sh) and an
exact replay is dropped. The frozen body names the item id, PR URL, author,
file and line when inline, and the comment text, and tells the worker to act
now and reply on the PR. Exit 0 or 3 from fm-send counts as delivered; any
other result leaves the item unseen so the next sweep retries it.

Cursor. state/<id>.pr-comment-relay holds fm-pr-comment-relay.v1 JSON: task,
url, seen item ids, final (null, MERGED or CLOSED), and the PR's updated_at and
the epoch of the last full read (read_at). An open PR whose updated_at has not
moved skips its three list reads until FM_PR_COMMENT_RELAY_FULL_SECS (default
600, 0..86400) have passed since read_at, so each open PR costs one forge read
per sweep in the common case. Seen ids rather than a
timestamp, because a pending review's inline comments keep their draft time
when submitted. `register`, called by bin/fm-pr-check.sh, writes a cursor for
a newly recorded PR so every comment from then on is relayed. A PR first seen
with no cursor, or with a cursor for another URL, is baselined: its current
items are marked seen and none are sent, so enabling the relay never replays
old threads. A malformed, foreign or symlinked cursor is refused for that task
and reported. A merged or closed PR marks the cursor final and is never read
again; a cursor whose meta is gone (task torn down) is removed.
Review registration stores the current UTC second before returning success.
Items with an earlier occurrence time are historical and marked seen; items
in the registration second are eligible, including timestamp ties. Submitted
reviews and their inline comments use the review's submission time when
available. Review registration is idempotent while active, preserving seen
items and the boundary. Closed subscriptions retire until explicitly
re-registered; merged subscriptions cannot reopen.

Failures. A forge read failure, refused cursor or failed delivery is retried on
every later sweep. When the set of failing tasks goes from empty to non-empty
the sweep appends one `check: pr-comment-relay` wake through
bin/fm-wake-lib.sh; state/.pr-comment-relay-failed records the open episode and
is cleared when every task succeeds again.

--dry-run reads and classifies without sending, writing cursors or waking, and
prints one JSON line per task plus a totals line. `inspect` classifies one PR
URL against an empty cursor, read-only, with no task needed.

Environment: FM_HOME (required), FM_STATE_OVERRIDE, FM_DATA_OVERRIDE,
FM_PR_COMMENT_RELAY_GH (gh binary), FM_PR_COMMENT_RELAY_FULL_SECS, FM_PR_COMMENT_RELAY_SEND_BIN (fm-send
replacement, tests only), FM_PR_COMMENT_RELAY_TIMEOUT (seconds per gh call,
default 20, 1..120), FM_PR_COMMENT_RELAY_MAX_BODY (characters, default 6000).
"""
import fcntl
import glob
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timezone

SCHEMA = "fm-pr-comment-relay.v1"
REPLY_MARKER = "<!-- firstmate-pr-reply -->"
TASK_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
URL_RE = re.compile(
    r"^https://github\.com/([A-Za-z0-9](?:[A-Za-z0-9]|-(?=[A-Za-z0-9])){0,38})/"
    r"([A-Za-z0-9._-]{1,100})/pull/([1-9][0-9]{0,9})$")
# This home's review header convention: "Review at head <sha>: VERDICT" or
# "Re-review at <sha>: ..." on the first line of a posted review.
OWN_HEADER_RE = re.compile(r"^(?:Re-review|Review)\b[^\n]{0,120}?\b[0-9a-f]{7,40}\b")
# Only people with standing on the repository may steer a worker.
TRUSTED = ("OWNER", "MEMBER", "COLLABORATOR")
ITEM_RE = re.compile(r"^(comment|review|inline)-[0-9]{1,20}$")
CODE = Path(__file__).resolve().parent
REVIEW_SCHEMA = "fm-pr-review-subscription.v1"
REVIEW_CHECK = "review-pr-subscriptions"


def bounded(name, default, low, high):
    raw = os.environ.get(name, "")
    if not raw.isdigit():
        return default
    value = int(raw)
    return value if low <= value <= high else default


def parse_url(url):
    if not isinstance(url, str):
        return None
    match = URL_RE.match(url)
    if not match or match.group(2) in (".", ".."):
        return None
    return match.group(1), match.group(2), int(match.group(3))


def atomic_write(path, text):
    fd, tmp = tempfile.mkstemp(prefix="." + path.name + ".", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(text)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def fold(text):
    return " ".join((text or "").split())


def fold_keys(text):
    """Match keys for a body: the whole text, and the text after its first line.

    Posting often rewrites only a review's header line (its head SHA or verdict
    wording), so the remainder alone still identifies this home's own review.
    """
    whole = fold(text)
    lines = (text or "").strip().splitlines()
    rest = fold("\n".join(lines[1:])) if len(lines) > 1 else ""
    return {key for key in (whole, rest) if len(key) >= 40 or key == whole}


class ForgeError(Exception):
    pass


def gh_json(args):
    """Every JSON page `gh api --paginate` prints, concatenated; raises ForgeError."""
    gh = os.environ.get("FM_PR_COMMENT_RELAY_GH", "gh")
    timeout = bounded("FM_PR_COMMENT_RELAY_TIMEOUT", 20, 1, 120)
    try:
        done = subprocess.run([gh, "api", *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ForgeError("gh api %s: %s" % (args[-1], exc.__class__.__name__)) from exc
    if done.returncode:
        first = (done.stderr.strip().splitlines() or ["exit %d" % done.returncode])[0]
        raise ForgeError("gh api %s: %s" % (args[-1], first[:200]))
    decoder = json.JSONDecoder()
    text, pos, pages = done.stdout, 0, []
    try:
        while True:
            while pos < len(text) and text[pos].isspace():
                pos += 1
            if pos >= len(text):
                break
            value, pos = decoder.raw_decode(text, pos)
            pages.append(value)
    except ValueError as exc:
        raise ForgeError("gh api %s: unreadable JSON" % args[-1]) from exc
    return pages


def gh_list(path):
    items = []
    for page in gh_json(["--paginate", path + "?per_page=100"]):
        if not isinstance(page, list):
            raise ForgeError("gh api %s: not a list" % path)
        items.extend(page)
    return items


def pr_state(owner, repo, number):
    pages = gh_json(["repos/%s/%s/pulls/%d" % (owner, repo, number)])
    if len(pages) != 1 or not isinstance(pages[0], dict):
        raise ForgeError("gh api pulls/%d: unexpected shape" % number)
    pr = pages[0]
    updated = pr.get("updated_at") if isinstance(pr.get("updated_at"), str) else None
    if pr.get("merged") or pr.get("merged_at"):
        return "MERGED", updated
    return ("CLOSED" if pr.get("state") == "closed" else "OPEN"), updated


def own_bodies(data_dir, number):
    """Folded bodies of reviews this home posted for PR <number>."""
    bodies = set()
    for post in glob.glob(os.path.join(glob.escape(str(data_dir)), "*", "pr-%d-post.md" % number)):
        try:
            if not os.path.islink(post) and os.path.getsize(post) <= 1048576:
                bodies.update(fold_keys(Path(post).read_text(errors="replace")))
        except OSError:
            pass
    for inline in glob.glob(os.path.join(glob.escape(str(data_dir)), "*", "pr-%d-inline.json" % number)):
        try:
            if os.path.islink(inline) or os.path.getsize(inline) > 1048576:
                continue
            rows = json.loads(Path(inline).read_text(errors="replace"))
        except (OSError, ValueError):
            continue
        for row in rows if isinstance(rows, list) else []:
            if isinstance(row, dict) and isinstance(row.get("body"), str):
                bodies.update(fold_keys(row["body"]))
    bodies.discard("")
    return bodies


def read_items(owner, repo, number):
    base = "repos/%s/%s" % (owner, repo)
    items = []
    for row in gh_list("%s/issues/%d/comments" % (base, number)):
        items.append(("comment", row))
    for row in gh_list("%s/pulls/%d/reviews" % (base, number)):
        items.append(("review", row))
    for row in gh_list("%s/pulls/%d/comments" % (base, number)):
        items.append(("inline", row))
    return items


def classify(kind, row, own, own_reviews=frozenset()):
    """(item_id, skip_reason or None) for one forge row; item_id None when unusable."""
    if not isinstance(row, dict) or not isinstance(row.get("id"), int) or isinstance(row.get("id"), bool):
        return None, "malformed"
    item = "%s-%d" % (kind, row["id"])
    user = row.get("user") if isinstance(row.get("user"), dict) else {}
    login = str(user.get("login") or "")
    body = row.get("body") if isinstance(row.get("body"), str) else ""
    if user.get("type") == "Bot" or login.endswith("[bot]"):
        return item, "bot"
    if row.get("author_association") not in TRUSTED:
        return item, "not-collaborator"
    if kind == "review" and row.get("state") == "PENDING":
        return item, "pending"
    if not body.strip():
        return item, "empty"
    if REPLY_MARKER in body:
        return item, "worker-reply"
    if fold_keys(body) & own:
        return item, "own-review"
    if kind == "review" and OWN_HEADER_RE.match(body.lstrip()):
        return item, "own-review"
    if kind == "inline" and row.get("pull_request_review_id") in own_reviews:
        return item, "own-review"
    return item, None


def classify_all(rows, own):
    """[(kind, row, item, reason)]; an inline comment inherits its parent review's own verdict."""
    own_reviews, out = set(), []
    for kind, row in rows:
        if kind == "review":
            item, reason = classify(kind, row, own)
            if reason == "own-review":
                own_reviews.add(row["id"])
    for kind, row in rows:
        item, reason = classify(kind, row, own, own_reviews)
        out.append((kind, row, item, reason))
    return out


def message(url, kind, row):
    user = row.get("user") if isinstance(row.get("user"), dict) else {}
    login = str(user.get("login") or "unknown")
    label = {"comment": "PR comment", "review": "PR review", "inline": "inline review comment"}[kind]
    item = "%s-%d" % (kind, row["id"])
    lines = ["PR comment relay: new %s on %s by %s (item %s)." % (label, url, login, item)]
    if kind == "review" and row.get("state"):
        lines.append("Review state: %s." % row["state"])
    if kind == "inline":
        where = str(row.get("path") or "?")
        line = row.get("line") or row.get("original_line")
        lines.append("File: %s%s" % (where, (" line %s" % line) if line else " (file-level)"))
    if row.get("html_url"):
        lines.append("Link: %s" % row["html_url"])
    body = row.get("body") or ""
    limit = bounded("FM_PR_COMMENT_RELAY_MAX_BODY", 6000, 200, 60000)
    if len(body) > limit:
        body = body[:limit] + "\n[truncated; read the full text at the link above]"
    lines += ["", "Comment:", body, "",
              "Act on this now. When it is handled, reply on the PR and put the line %s"
              " in that reply so the relay does not send your own reply back to you." % REPLY_MARKER]
    return "\n".join(lines)


def deliver(state, task, text):
    """True when fm-send accepted the item (exit 0 or 3); otherwise an error string."""
    send = os.environ.get("FM_PR_COMMENT_RELAY_SEND_BIN") or str(CODE / "fm-send.sh")
    env = dict(os.environ, FM_STATE_OVERRIDE=str(state), FM_SEND_IDEMPOTENT="1",
               FM_SEND_PROOF_WAIT_SECS="0")
    try:
        done = subprocess.run([send, task, text], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, text=True, timeout=90, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return "send %s" % exc.__class__.__name__
    if done.returncode in (0, 3):
        return True
    first = (done.stderr.strip().splitlines() or [""])[0]
    return "send exit %d %s" % (done.returncode, first[:200])


def meta_pr(meta):
    url = None
    try:
        for line in meta.read_text(errors="replace").splitlines():
            if line.startswith("pr="):
                url = line[3:]
    except OSError:
        return None
    return url


def load_cursor(path, task):
    """(cursor dict or None when absent, error string or None)."""
    if not os.path.lexists(path):
        return None, None
    if path.is_symlink() or not path.is_file():
        return None, "cursor is not a regular file"
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError):
        return None, "cursor is not valid JSON"
    if (not isinstance(data, dict) or data.get("schema") != SCHEMA or data.get("task") != task
            or not parse_url(data.get("url")) or not isinstance(data.get("seen"), list)
            or not all(isinstance(s, str) and ITEM_RE.match(s) for s in data["seen"])
            or data.get("final") not in (None, "MERGED", "CLOSED")
            or not isinstance(data.get("updated_at", ""), (str, type(None)))
            or not isinstance(data.get("read_at", 0), int) or isinstance(data.get("read_at", 0), bool)):
        return None, "cursor failed validation"
    return data, None


def new_cursor(task, url):
    return {"schema": SCHEMA, "task": task, "url": url, "seen": [], "final": None}


def save_cursor(path, cursor):
    atomic_write(path, json.dumps(cursor, sort_keys=True) + "\n")


def append_wake(state, payload):
    script = '. "$1/fm-wake-lib.sh" && fm_wake_append check pr-comment-relay "$2"'
    env = dict(os.environ, FM_STATE_OVERRIDE=str(state))
    subprocess.run(["bash", "-c", script, "fm-pr-comment-relay", str(CODE), payload], env=env,
                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, check=True, timeout=60)


def review_path(state, url):
    return state / "pr-review-subscriptions" / (hashlib.sha256(url.encode()).hexdigest() + ".json")


def review_time(value):
    if not isinstance(value, str):
        return None
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return result if result.tzinfo else None
    except ValueError:
        return None


def load_review(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("subscription is not a regular file")
    try:
        row = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        raise ValueError("subscription is not valid JSON") from exc
    if (not isinstance(row, dict) or row.get("schema") != REVIEW_SCHEMA
            or not parse_url(row.get("url")) or review_path(path.parent.parent, row["url"]) != path
            or review_time(row.get("boundary")) is None
            or not isinstance(row.get("seen"), list)
            or not all(isinstance(item, str) and ITEM_RE.match(item) for item in row["seen"])
            or row.get("final") not in (None, "CLOSED", "MERGED")):
        raise ValueError("subscription failed validation")
    return row


def review_message(url, kind, row):
    user = row.get("user") if isinstance(row.get("user"), dict) else {}
    body = row.get("body") or ""
    limit = bounded("FM_PR_COMMENT_RELAY_MAX_BODY", 6000, 200, 60000)
    if len(body) > limit:
        body = body[:limit] + " [truncated; read the PR]"
    return "check: reviewed PR comment: %s by %s (%s-%s): %s" % (
        url, user.get("login") or "unknown", kind, row["id"], body)


def review_wake_and_save(state, path, cursor, item, payload):
    """Keep queue acknowledgement outside the append-to-cursor commit window."""
    fd, staged = tempfile.mkstemp(prefix=".review-wake.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w") as handle:
            json.dump(cursor, handle, sort_keys=True)
            handle.write("\n")
        os.chmod(staged, 0o600)
        script = ('. "$1/fm-wake-lib.sh" && fm_lock_acquire_wait "$FM_WAKE_QUEUE_LOCK" && '
                  'trap "" INT TERM HUP && fm_wake_append_locked check "$3" "$4" && '
                  'mv "$5" "$6"; rc=$?; fm_lock_release "$FM_WAKE_QUEUE_LOCK"; exit "$rc"')
        key = "review-pr:" + path.stem + ":" + item
        env = dict(os.environ, FM_STATE_OVERRIDE=str(state))
        done = subprocess.run(["bash", "-c", script, "fm-pr-comment-relay", str(CODE), str(state),
                               key, payload, staged, str(path)], env=env, stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                              timeout=60, check=False)
        if done.returncode:
            raise OSError("wake append failed: " + done.stderr.strip()[:200])
    finally:
        if os.path.exists(staged):
            os.unlink(staged)


def review_check(state, active):
    """Use the existing custom-check registration to keep an idle home supervised."""
    check = state / (REVIEW_CHECK + ".check.sh")
    trust = state / (REVIEW_CHECK + ".check-trust")
    env = dict(os.environ, FM_STATE_OVERRIDE=str(state))
    if active:
        body = "#!/usr/bin/env bash\nexit 0\n"
        if os.path.lexists(check):
            if check.is_symlink() or not check.is_file() or check.read_text() != body:
                raise ValueError("review supervision check is not the registered shim")
        else:
            atomic_write(check, body)
            check.chmod(0o700)
        command = "fm-check-register.sh"
    else:
        if not os.path.lexists(check) and not os.path.lexists(trust):
            return
        command = "fm-check-unregister.sh"
    done = subprocess.run([str(CODE / command), REVIEW_CHECK], env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True,
                          timeout=60, check=False)
    if done.returncode:
        raise OSError("review supervision %s failed: %s" % (command, done.stderr.strip()[:200]))


def relay_review(state, data_dir, path, owners, dry):
    cursor = load_review(path)
    url = cursor["url"]
    report = {"review": url, "items": 0, "sent": 0, "skipped": {}, "error": None}
    if cursor["final"]:
        return report
    owner, repo, number = parse_url(url)
    state_now, updated = pr_state(owner, repo, number)
    now = int(time.time())
    full_every = bounded("FM_PR_COMMENT_RELAY_FULL_SECS", 600, 0, 86400)
    if (state_now == "OPEN" and updated and updated == cursor.get("updated_at")
            and now - cursor.get("read_at", 0) < full_every):
        return report
    rows = read_items(owner, repo, number)
    report["items"] = len(rows)
    own = own_bodies(data_dir, number)
    submitted = {row["id"]: row.get("submitted_at") for kind, row in rows
                 if kind == "review" and isinstance(row, dict) and isinstance(row.get("id"), int)}
    seen = set(cursor["seen"])
    boundary = review_time(cursor["boundary"])
    for kind, row, item, reason in classify_all(rows, own):
        if item is None or item in seen:
            continue
        if not reason:
            occurred = row.get("created_at")
            if kind == "review":
                occurred = row.get("submitted_at") or occurred
            elif kind == "inline":
                occurred = submitted.get(row.get("pull_request_review_id")) or occurred
            created = review_time(occurred)
            if created is None:
                raise ForgeError("%s: missing created_at" % item)
            if created < boundary:
                reason = "historical"
            elif url in owners:
                reason = "implementation-owner"
        if reason:
            report["skipped"][reason] = report["skipped"].get(reason, 0) + 1
        elif dry:
            report["would_send"] = report.get("would_send", 0) + 1
            continue
        else:
            next_seen = seen | {item}
            cursor["seen"] = sorted(next_seen)
            review_wake_and_save(state, path, cursor, item, review_message(url, kind, row))
            report["sent"] += 1
        seen.add(item)
    if not dry:
        cursor["seen"] = sorted(seen)
        cursor["updated_at"] = updated
        cursor["read_at"] = now
        cursor["final"] = state_now if state_now != "OPEN" else None
        save_cursor(path, cursor)
    return report


def relay_task(state, data_dir, task, url, dry):
    """Process one task; returns a report dict with counts and an optional error."""
    owner, repo, number = parse_url(url)
    path = state / (task + ".pr-comment-relay")
    report = {"task": task, "url": url, "items": 0, "sent": 0, "would_send": 0, "baselined": 0,
              "skipped": {}, "error": None}
    cursor, err = load_cursor(path, task)
    if err:
        report["error"] = err
        return report
    baseline = cursor is None or cursor["url"] != url
    if baseline:
        cursor = new_cursor(task, url)
    if cursor["final"]:
        report["state"] = cursor["final"]
        return report
    try:
        state_now, updated = pr_state(owner, repo, number)
        # The PR's own update time moves with every new comment or review, so
        # an unchanged PR skips the three list reads; a full read still runs at
        # least every FM_PR_COMMENT_RELAY_FULL_SECS as a backstop.
        now = int(time.time())
        full_every = bounded("FM_PR_COMMENT_RELAY_FULL_SECS", 600, 0, 86400)
        if (not baseline and state_now == "OPEN" and updated and updated == cursor.get("updated_at")
                and now - cursor.get("read_at", 0) < full_every):
            report["state"] = state_now
            report["unchanged"] = True
            return report
        rows = read_items(owner, repo, number)
    except ForgeError as exc:
        report["error"] = str(exc)
        return report
    report["state"] = state_now
    report["items"] = len(rows)
    own = own_bodies(data_dir, number)
    seen = set(cursor["seen"])
    fresh = []
    for kind, row, item, reason in classify_all(rows, own):
        if item is None:
            report["skipped"]["malformed"] = report["skipped"].get("malformed", 0) + 1
            continue
        if item in seen:
            continue
        if reason:
            report["skipped"][reason] = report["skipped"].get(reason, 0) + 1
            seen.add(item)
            continue
        fresh.append((item, kind, row))
    if baseline:
        report["baselined"] = len(fresh)
        seen.update(item for item, _, _ in fresh)
        fresh = []
    elif dry:
        report["would_send"] = len(fresh)
        fresh = []
    for item, kind, row in fresh:
        outcome = deliver(state, task, message(url, kind, row))
        if outcome is not True:
            report["error"] = "%s: %s" % (item, outcome)
            break
        seen.add(item)
        report["sent"] += 1
        # Persist after every delivery so a crash never resends an accepted item.
        cursor["seen"] = sorted(seen)
        save_cursor(path, cursor)
    if not report["error"]:
        # Only a clean pass may gate the next sweep; a failed one must re-read.
        cursor["updated_at"] = updated
        cursor["read_at"] = now
    if state_now != "OPEN" and not report["error"]:
        # A final read still relays what it found first; afterwards the PR is never read again.
        cursor["final"] = state_now
    cursor["seen"] = sorted(seen)
    if not dry:
        save_cursor(path, cursor)
    return report


def sweep(state, data_dir, dry):
    lock_path = state / ".pr-comment-relay.lock"
    lock = open(lock_path, "a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 0
    reports, live, owners = [], set(), set()
    for meta in sorted(state.glob("*.meta")):
        task = meta.name[:-5]
        if meta.is_symlink() or not meta.is_file() or not TASK_RE.match(task):
            continue
        url = meta_pr(meta)
        if url is None:
            continue
        live.add(task)
        if not parse_url(url):
            reports.append({"task": task, "url": url, "rejected": "not a canonical GitHub PR URL"})
            continue
        owners.add(url)
        reports.append(relay_task(state, data_dir, task, url, dry))
    subscriptions = state / "pr-review-subscriptions"
    active_reviews = 0
    if subscriptions.is_symlink():
        active_reviews += 1
        reports.append({"review": "subscriptions", "error": "subscription directory is a symlink"})
    elif subscriptions.is_dir():
        for path in sorted(subscriptions.glob("*.json")):
            try:
                reports.append(relay_review(state, data_dir, path, owners, dry))
                if load_review(path)["final"] is None:
                    active_reviews += 1
            except (ValueError, ForgeError, OSError, subprocess.TimeoutExpired) as exc:
                active_reviews += 1
                reports.append({"review": path.stem, "error": str(exc)})
    if not dry:
        for cursor in state.glob("*.pr-comment-relay"):
            task = cursor.name[:-len(".pr-comment-relay")]
            if task not in live and not (state / (task + ".meta")).exists():
                try:
                    cursor.unlink()
                except OSError:
                    pass
    failing = sorted("%s (%s)" % (r.get("task") or r.get("review"), r["error"])
                     for r in reports if r.get("error"))
    if not dry and active_reviews == 0 and not failing:
        try:
            review_check(state, False)
        except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
            failing.append("review supervision (%s)" % exc)
    if dry:
        totals = {"tasks": len(reports), "rejected": sum(1 for r in reports if r.get("rejected")),
                  "items": sum(r.get("items", 0) for r in reports),
                  "would_send": sum(r.get("would_send", 0) for r in reports),
                  "baselined": sum(r.get("baselined", 0) for r in reports),
                  "errors": len(failing)}
        for r in reports:
            print(json.dumps(r, sort_keys=True))
        print(json.dumps({"totals": totals}, sort_keys=True))
        return 0
    marker = state / ".pr-comment-relay-failed"
    if failing:
        if not os.path.lexists(marker):
            append_wake(state, "check: pr-comment-relay: PR comments not relayed, retrying every sweep: "
                        + "; ".join(failing))
            atomic_write(marker, "\n".join(failing) + "\n")
        for line in failing:
            print("pr-comment-relay failing: " + line)
    elif os.path.lexists(marker):
        marker.unlink()
    return 0


def register(state, task, url):
    if not TASK_RE.match(task) or not parse_url(url):
        print("fm-pr-comment-relay: invalid register request", file=sys.stderr)
        return 2
    path = state / (task + ".pr-comment-relay")
    cursor, err = load_cursor(path, task)
    if err:
        print("fm-pr-comment-relay: %s for %s" % (err, task), file=sys.stderr)
        return 1
    if cursor is not None and cursor["url"] == url:
        cursor["final"] = None
    else:
        cursor = new_cursor(task, url)
    save_cursor(path, cursor)
    return 0


def subscribe(state, url):
    if not parse_url(url):
        print("fm-pr-comment-relay: not a canonical GitHub PR URL", file=sys.stderr)
        return 2
    root = state / "pr-review-subscriptions"
    if root.is_symlink():
        print("fm-pr-comment-relay: subscription directory is a symlink", file=sys.stderr)
        return 1
    root.mkdir(exist_ok=True)
    path = review_path(state, url)
    with open(state / ".pr-comment-relay.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if os.path.lexists(path):
            try:
                cursor = load_review(path)
            except ValueError as exc:
                print("fm-pr-comment-relay: %s" % exc, file=sys.stderr)
                return 1
            if cursor["final"] is None:
                try:
                    review_check(state, True)
                except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
                    print("fm-pr-comment-relay: %s" % exc, file=sys.stderr)
                    return 1
                return 0
            if cursor["final"] == "MERGED":
                print("fm-pr-comment-relay: merged subscription cannot reopen", file=sys.stderr)
                return 1
        if not os.path.lexists(path):
            cursor = {"schema": REVIEW_SCHEMA, "url": url, "seen": [], "final": None}
        cursor["final"] = None
        cursor["boundary"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
        cursor.pop("updated_at", None)
        cursor.pop("read_at", None)
        save_cursor(path, cursor)
        try:
            review_check(state, True)
        except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
            print("fm-pr-comment-relay: %s" % exc, file=sys.stderr)
            return 1
    return 0


def inspect(data_dir, url):
    parsed = parse_url(url)
    if not parsed:
        print("fm-pr-comment-relay: not a canonical GitHub PR URL", file=sys.stderr)
        return 2
    owner, repo, number = parsed
    try:
        state_now, _ = pr_state(owner, repo, number)
        rows = read_items(owner, repo, number)
    except ForgeError as exc:
        print("fm-pr-comment-relay: %s" % exc, file=sys.stderr)
        return 1
    own = own_bodies(data_dir, number)
    counts = {"comment": 0, "review": 0, "inline": 0}
    relay, skipped = 0, {}
    for kind, row, _, reason in classify_all(rows, own):
        counts[kind] += 1
        if reason:
            skipped[reason] = skipped.get(reason, 0) + 1
        else:
            relay += 1
    print(json.dumps({"url": url, "state": state_now, "source": counts, "items": len(rows),
                      "would_relay": relay, "skipped": skipped}, sort_keys=True))
    return 0


def main(argv):
    home = os.environ.get("FM_HOME")
    if not home:
        print("fm-pr-comment-relay: FM_HOME is required", file=sys.stderr)
        return 2
    state = Path(os.environ.get("FM_STATE_OVERRIDE") or os.path.join(home, "state"))
    data_dir = Path(os.environ.get("FM_DATA_OVERRIDE") or os.path.join(home, "data"))
    if argv[:1] in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    if not state.is_dir() or state.is_symlink():
        print("fm-pr-comment-relay: state unavailable", file=sys.stderr)
        return 1
    if argv == ["sweep"] or argv == ["sweep", "--dry-run"]:
        return sweep(state, data_dir, len(argv) == 2)
    if len(argv) == 3 and argv[0] == "register":
        return register(state, argv[1], argv[2])
    if len(argv) == 2 and argv[0] == "subscribe-review":
        return subscribe(state, argv[1])
    if len(argv) == 2 and argv[0] == "inspect":
        return inspect(data_dir, argv[1])
    print(__doc__.split("\n\n")[1], file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
