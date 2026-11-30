#!/usr/bin/env python3
"""Record and consume exact, single-use permission for one-way actions.

Usage: fm-one-way-gate.py record|check|consume --kind KIND --values JSON
       [--words VERBATIM --source SOURCE --permanent CONSEQUENCE]
       fm-one-way-gate.py shell --command COMMAND

The private ledger is FM_HOME/state/one-way-gate/grants.jsonl. A private lock
covers the read, match, and consumed append. The four kinds are store-upload,
release-promotion, public-post, and deletion. A recorded grant is valid only
for the exact canonical values and is consumed once. Record only a product
owner's explicit words for those values; SOURCE identifies where they appear.
SHELL checks command strings before execution. It consumes a grant for a raw
one-way command; in-repo scripts call CONSUME immediately before their action.
"""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time
import uuid

if os.name == "nt":
    import msvcrt
else:
    import fcntl

KINDS = {
    "store-upload": ("app", "track", "version_name", "build_number"),
    "release-promotion": ("repository", "tag", "target"),
    "public-post": ("platform", "destination", "text", "attachment_sha256"),
    "deletion": ("system", "target"),
}
CONSEQUENCES = {
    "store-upload": "The store records this build number and upload permanently.",
    "release-promotion": "The release becomes visible to users and may be downloaded or cached.",
    "public-post": "The post becomes public and may be copied or archived.",
    "deletion": "The target may be permanently removed, including its unlanded data.",
}


def values_for(kind, raw):
    if kind not in KINDS:
        raise ValueError(f"unknown action kind: {kind}")
    obj = json.loads(raw)
    if not isinstance(obj, dict) or set(obj) != set(KINDS[kind]):
        raise ValueError(f"{kind} requires exactly: {', '.join(KINDS[kind])}")
    if any(not isinstance(obj[key], str) or not obj[key].strip() for key in obj):
        raise ValueError("all concrete values must be nonempty strings")
    return {key: obj[key] for key in sorted(obj)}


def ledger_path():
    home = os.environ.get("FM_HOME")
    if not home or not Path(home).is_absolute():
        raise ValueError("FM_HOME must name the owning home explicitly")
    root = Path(home) / "state" / "one-way-gate"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    return root / "grants.jsonl"


@contextmanager
def locked_ledger(path):
    lock_path = path.parent / "grants.lock"
    with lock_path.open("a+b") as lock:
        os.chmod(lock_path, 0o600)
        lock.seek(0, os.SEEK_END)
        if lock.tell() == 0:
            lock.write(b"1")
            lock.flush()
            os.fsync(lock.fileno())
        lock.seek(0)
        if os.name == "nt":
            for attempt in range(100):
                try:
                    msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
                    break
                except OSError:
                    if attempt == 99:
                        raise PermissionError("one-way grant lock busy")
                    time.sleep(0.1)
        else:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            with path.open("a+", encoding="utf-8") as handle:
                os.chmod(path, 0o600)
                yield handle
        finally:
            lock.seek(0)
            if os.name == "nt":
                msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)
            else:
                fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


def transact(kind, values, action, words="", source="", permanent=""):
    path = ledger_path()
    with locked_ledger(path) as handle:
        handle.seek(0)
        rows = [json.loads(line) for line in handle if line.strip()]
        if action == "record":
            if not words.strip() or not source.strip() or not permanent.strip():
                raise ValueError("record requires verbatim --words, --source, and --permanent")
            if len(words) > 4096 or len(source) > 1024 or len(permanent) > 2048:
                raise ValueError("record field too long")
            if any(row.get("event") == "go" and row.get("source") == source for row in rows):
                raise ValueError("this source already recorded one go")
            entry = {"event": "go", "id": uuid.uuid4().hex, "kind": kind,
                     "values": values, "words": words, "source": source,
                     "permanent": f"{CONSEQUENCES[kind]} {permanent}", "at": int(time.time())}
            handle.write(json.dumps(entry, sort_keys=True) + "\n")
            handle.flush()
            os.fsync(handle.fileno())
            return entry["id"]
        used = {row["id"] for row in rows if row.get("event") == "used"}
        matches = [row for row in rows if row.get("event") == "go"
                   and row["id"] not in used and row["kind"] == kind
                   and row["values"] == values]
        if not matches:
            raise PermissionError(f"{kind} refused: values={json.dumps(values, sort_keys=True)}; "
                                  f"{CONSEQUENCES[kind]} Record the product owner's go for this exact action.")
        grant = matches[0]
        if action == "consume":
            handle.write(json.dumps({"event": "used", "id": grant["id"],
                                     "at": int(time.time())}, sort_keys=True) + "\n")
            handle.flush()
            os.fsync(handle.fileno())
        return grant["id"]


def option(tokens, *names):
    for index, token in enumerate(tokens):
        if token in names and index + 1 < len(tokens):
            return tokens[index + 1]
        for name in names:
            if token.startswith(name + "="):
                return token[len(name) + 1:]
    return ""


def fields(tokens):
    result = {}
    for index, token in enumerate(tokens):
        value = ""
        if token in ("-f", "-F", "--field", "--raw-field") and index + 1 < len(tokens):
            value = tokens[index + 1]
        elif re.match(r"^-f[^-]", token):
            value = token[2:]
        if "=" in value:
            key, content = value.split("=", 1)
            result[key.replace("-", "_").lower()] = content
    return result


def github_repository(tokens):
    explicit = option(tokens, "--repo", "-R")
    if explicit:
        return explicit
    remote = subprocess.run(["git", "remote", "get-url", "origin"],
                            capture_output=True, text=True, timeout=2, check=False)
    if remote.returncode:
        return ""
    match = re.search(r"github\.com[:/]([^/\s]+/[^/\s]+?)(?:\.git)?$", remote.stdout.strip())
    return match.group(1) if match else ""


def classify(command):
    # A semicolon or command substitution can hide another action. Fail closed
    # for a command carrying a one-way verb; the operator can split it up.
    risky = re.search(r"\b(workflow|release|comment|publish|upload|rerun|delete|retire_workspace|rm)\b", command, re.I)
    if risky and re.search(r"[;|`\n]|&&|\$\(", command):
        raise ValueError("compound one-way command; submit the action alone")
    try:
        tokens = shlex.split(command)
    except ValueError as exc:
        if risky:
            raise ValueError(f"cannot parse one-way command: {exc}") from exc
        return None
    if not tokens:
        return None
    while tokens and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", tokens[0]):
        tokens = tokens[1:]
    if not tokens:
        return None
    executable = Path(tokens[0]).name
    if executable == "env":
        return classify(" ".join(shlex.quote(token) for token in tokens[1:]))
    if executable in ("command", "exec"):
        return classify(" ".join(shlex.quote(token) for token in tokens[1:]))
    if executable == "sudo" and risky:
        raise ValueError("sudo one-way command cannot be checked before execution")
    shell_flags = [index for index, token in enumerate(tokens[1:], 1)
                   if token.startswith("-") and "c" in token[1:]]
    if executable in ("bash", "sh", "zsh") and shell_flags:
        inner = tokens[shell_flags[0] + 1:]
        if not inner:
            raise ValueError("shell -c has no inspectable command")
        return classify(inner[0])
    if executable in ("python", "python3", "node") and risky:
        raise ValueError("interpreter command contains a one-way action; use a guarded entrypoint")
    if executable in ("gh", "gh-axi") and len(tokens) >= 3:
        noun, verb = tokens[1:3]
        repo = github_repository(tokens)
        if noun == "workflow" and verb == "run" and len(tokens) > 3 and (
            (repo.lower().endswith("/frogpile") and tokens[3] in ("production.yml", "godot.yml"))
            or re.search(r"prod|store|upload|deploy|play|testflight", tokens[3], re.I)
        ):
            form = fields(tokens)
            mapped = {"app": form.get("app") or form.get("application") or "",
                      "track": form.get("track") or "",
                      "version_name": form.get("version_name") or form.get("version") or "",
                      "build_number": form.get("build_number") or form.get("version_code") or ""}
            return "store-upload", mapped
        if noun == "release" and verb in ("create", "edit"):
            if verb == "edit" and "--draft=false" not in tokens and "--draft" not in tokens:
                return None
            return "release-promotion", {"repository": repo, "tag": tokens[3] if len(tokens) > 3 else "", "target": "public"}
        if noun == "release" and verb == "upload":
            return "release-promotion", {"repository": repo, "tag": tokens[3] if len(tokens) > 3 else "", "target": ""}
        if noun in ("issue", "pr") and verb == "comment":
            body = option(tokens, "--body", "-b")
            body_file = option(tokens, "--body-file", "-F")
            if body_file:
                body = ""  # A mutable file cannot be bound to this pre-execution check.
            return "public-post", {"platform": "github", "destination": f"{repo}/{noun}/{tokens[3] if len(tokens) > 3 else ''}",
                                   "text": body, "attachment_sha256": "none"}
        if noun == "release" and verb == "delete":
            return "deletion", {"system": "github-release", "target": f"{repo}/{tokens[3] if len(tokens) > 3 else ''}"}
        if noun in ("repo", "gist") and verb == "delete":
            return "deletion", {"system": f"github-{noun}", "target": tokens[3] if len(tokens) > 3 else ""}
        if noun == "run" and verb == "delete":
            return "deletion", {"system": "github-actions-run", "target": f"{repo}/{tokens[3] if len(tokens) > 3 else ''}"}
        if noun == "run" and verb == "rerun" and repo.lower().endswith("/frogpile"):
            return "store-upload", {"app": "", "track": "", "version_name": "", "build_number": ""}
        if noun == "api":
            method = (tokens[2] if tokens[2].upper() in ("GET", "POST", "PUT", "PATCH", "DELETE", "HEAD")
                      else option(tokens, "-X", "--method") or "GET").upper()
            paths = [token for token in tokens[2:] if token.lstrip("/").startswith("repos/")]
            target = paths[0].lstrip("/") if len(paths) == 1 else ""
            api_parts = target.split("/")
            api_repo = "/".join(api_parts[1:3]) if len(api_parts) >= 3 else ""
            if method == "DELETE":
                return "deletion", {"system": "github-api", "target": target}
            if method == "POST" and re.search(r"/actions/workflows/[^/]+/dispatches$", target):
                return "store-upload", {"app": "", "track": "", "version_name": "", "build_number": ""}
            if method == "POST" and re.search(r"/actions/runs/[0-9]+/rerun(?:-failed-jobs)?$", target):
                return "store-upload", {"app": "", "track": "", "version_name": "", "build_number": ""}
            if method == "POST" and re.search(r"/releases$", target):
                return "release-promotion", {"repository": api_repo, "tag": "", "target": "public"}
            if method == "PATCH" and re.search(r"/releases/[0-9]+$", target):
                return "release-promotion", {"repository": api_repo, "tag": "", "target": "public"}
            if method == "POST" and re.search(r"/comments$", target):
                return "public-post", {"platform": "github", "destination": target,
                                       "text": "", "attachment_sha256": "none"}
    if executable == "git" and len(tokens) > 2:
        if tokens[1] == "push" and "--delete" in tokens:
            index = tokens.index("--delete")
            before = [token for token in tokens[2:index] if not token.startswith("-")]
            after = [token for token in tokens[index + 1:] if not token.startswith("-")]
            remote = before[0] if before else (after.pop(0) if after else "")
            return "deletion", {"system": "git-remote-branch",
                                "target": f"{remote}/{after[0]}" if remote and len(after) == 1 else ""}
        if tokens[1] == "push" and any(token.startswith(":") for token in tokens[2:]):
            refs = [token[1:] for token in tokens[2:] if token.startswith(":")]
            remotes = [token for token in tokens[2:] if not token.startswith("-") and not token.startswith(":")]
            return "deletion", {"system": "git-remote-branch",
                                "target": f"{remotes[0]}/{refs[0]}" if len(remotes) == len(refs) == 1 else ""}
        if tokens[1] == "branch" and any(token in ("-D", "-d", "--delete", "--force") for token in tokens[2:]):
            branches = [token for token in tokens[2:] if not token.startswith("-")]
            repo = github_repository(tokens)
            return "deletion", {"system": "git-local-branch",
                                "target": f"{repo}/{branches[0]}" if repo and len(branches) == 1 else ""}
        if tokens[1] == "tag" and any(token in ("-d", "--delete") for token in tokens[2:]):
            tags = [token for token in tokens[2:] if not token.startswith("-")]
            repo = github_repository(tokens)
            return "deletion", {"system": "git-local-tag",
                                "target": f"{repo}/{tags[0]}" if repo and len(tags) == 1 else ""}
    if executable == "rm" and any(token in ("-r", "-rf", "-fr", "--recursive") for token in tokens[1:]):
        targets = [token for token in tokens[1:] if not token.startswith("-")]
        return "deletion", {"system": "filesystem",
                            "target": str(Path(targets[0]).absolute()) if len(targets) == 1 else ""}
    if executable in ("fastlane", "gradle", "./gradlew") and re.search(r"publish|upload|supply|deliver", command, re.I):
        return "store-upload", {"app": "", "track": "", "version_name": "", "build_number": ""}
    if executable == "xcrun" and re.search(r"\b(altool|iTMSTransporter)\b.*\b(upload|upload-app)\b", command, re.I):
        return "store-upload", {"app": "", "track": "", "version_name": "", "build_number": ""}
    if executable == "curl" and re.search(r"/connector/(answer|followup)|hooks\.slack\.com/services", command, re.I):
        return "public-post", {"platform": "", "destination": "", "text": "", "attachment_sha256": ""}
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("record", "check", "consume", "shell"))
    parser.add_argument("--kind")
    parser.add_argument("--values")
    parser.add_argument("--words", default="")
    parser.add_argument("--source", default="")
    parser.add_argument("--permanent", default="")
    parser.add_argument("--command")
    args = parser.parse_args()
    try:
        if args.action == "shell":
            if args.command is None:
                raise ValueError("shell requires --command")
            match = classify(args.command)
            if match is None:
                return 0
            kind, obj = match
            if "$" in args.command or (kind == "deletion" and re.search(r"[*?\[\]~]", obj.get("target", ""))):
                raise ValueError(f"{kind} refused: dynamic shell values cannot be bound to a go; "
                                 f"{CONSEQUENCES[kind]} Submit concrete literal values.")
            try:
                values = values_for(kind, json.dumps(obj))
            except ValueError as exc:
                visible = {key: value or "<unresolved>" for key, value in obj.items()}
                raise ValueError(f"{kind} refused: observed values={json.dumps(visible, sort_keys=True)}; "
                                 f"{CONSEQUENCES[kind]} {exc}") from exc
            print(transact(kind, values, "consume"))
        else:
            if not args.kind or args.values is None:
                raise ValueError("--kind and --values are required")
            values = values_for(args.kind, args.values)
            print(transact(args.kind, values, args.action, args.words, args.source, args.permanent))
        return 0
    except (ValueError, PermissionError, OSError, json.JSONDecodeError) as exc:
        print(f"[one-way-gate] {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
