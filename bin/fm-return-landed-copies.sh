#!/usr/bin/env bash
# Return a confirmed landed task through fm-teardown.sh's full safety gate, or
# reconcile this home's landed reservations before a new Treehouse allocation.
# Usage: fm-return-landed-copies.sh task <id> [<merge-time-ISO-8601>]
#        fm-return-landed-copies.sh project <absolute-project-path>
# The task form is called only after a forge merge was confirmed or a local
# fast-forward succeeded. The project form uses a matching merge-notification
# marker or a matching local-merge return marker whose SHA is contained in its
# landing branch as a candidate signal; neither relaxes teardown's own proof.
# Refusals leave the copy in place. Successful returns append a measured result
# to data/merge-returns.jsonl, with null elapsed_seconds when the actual merge
# time was unavailable. A local merge supplies its timestamp directly; GitHub
# results use gh-axi's merged field with an explicit repository.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-task-branch-lib.sh
. "$SCRIPT_DIR/fm-task-branch-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
FM_HOME=${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
DATA=${FM_DATA_OVERRIDE:-$FM_HOME/data}

record_return() { # <id> <merge-time> <pr-url>
  local id=$1 merged_at=$2 url=$3 returned_at elapsed repo number view
  returned_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  if [ -z "$merged_at" ] && [[ $url =~ ^https://github.com/([^/]+)/([^/]+)/pull/([0-9]+)$ ]]; then
    repo="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
    number=${BASH_REMATCH[3]}
    if command -v gh-axi >/dev/null 2>&1; then
      view=$(gh-axi pr view "$number" --repo "$repo" 2>/dev/null || true)
      merged_at=$(printf '%s\n' "$view" | sed -n 's/^  merged: "\([^"]*\)"$/\1/p' | head -1)
    fi
  fi
  elapsed=$(python3 - "$merged_at" "$returned_at" <<'PY'
import datetime as dt
import sys
try:
    start = dt.datetime.fromisoformat(sys.argv[1].replace('Z', '+00:00'))
    end = dt.datetime.fromisoformat(sys.argv[2].replace('Z', '+00:00'))
    seconds = round((end - start).total_seconds(), 3)
    print(seconds if seconds >= 0 else 'null')
except (ValueError, TypeError):
    print('null')
PY
  )
  python3 - "$DATA/merge-returns.jsonl" "$id" "$url" "$merged_at" "$returned_at" "$elapsed" <<'PY'
import fcntl
import json
import os
import sys
path, task, url, merged_at, returned_at, elapsed = sys.argv[1:]
os.makedirs(os.path.dirname(path), exist_ok=True)
row = {'schema': 1, 'task_id': task, 'pr_url': url or None,
       'merged_at': merged_at or None, 'returned_at': returned_at,
       'elapsed_seconds': None if elapsed == 'null' else float(elapsed)}
with open(path, 'a', encoding='utf-8') as stream:
    fcntl.flock(stream, fcntl.LOCK_EX)
    stream.write(json.dumps(row, sort_keys=True) + '\n')
    stream.flush()
    os.fsync(stream.fileno())
PY
  printf 'safe return %s: merge-to-return elapsed_seconds=%s\n' "$id" "$elapsed"
}

return_task() { # <id> [<merge-time>]
  local id=$1 merged_at=${2:-} meta url='' worktree
  meta="$STATE/$id.meta"
  [ -f "$meta" ] && [ ! -L "$meta" ] || return 0
  worktree=$(sed -n 's/^worktree=//p' "$meta" | tail -1)
  [ -n "$worktree" ] && [ -d "$worktree" ] || return 0
  url=$(sed -n 's/^pr=//p' "$meta" | tail -1)
  if FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
      "$SCRIPT_DIR/fm-teardown.sh" "$id"; then
    record_return "$id" "$merged_at" "$url"
    if [ -f "$STATE/$id.local-merge-return" ] && [ ! -L "$STATE/$id.local-merge-return" ]; then
      rm -- "$STATE/$id.local-merge-return"
    fi
  else
    printf 'warning: landed copy %s remains reserved; guarded teardown refused\n' "$id" >&2
    return 1
  fi
}

case "${1:-}" in
  task)
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] && [[ $2 =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || exit 2
    return_task "$2" "${3:-}"
    ;;
  project)
    [ "$#" -eq 2 ] && [[ $2 = /* ]] && [ -d "$2" ] || exit 2
    [ -d "$STATE" ] && [ ! -L "$STATE" ] || exit 1
    project=$(cd "$2" && pwd -P) || exit 2
    for meta in "$STATE"/*.meta; do
      [ -f "$meta" ] && [ ! -L "$meta" ] || continue
      id=${meta##*/}
      id=${id%.meta}
      [[ $id =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || continue
      recorded=$(sed -n 's/^project=//p' "$meta" | tail -1)
      [ -d "$recorded" ] || continue
      [ "$(cd "$recorded" && pwd -P)" = "$project" ] || continue
      url=$(sed -n 's/^pr=//p' "$meta" | tail -1)
      if fm_pr_url_parse "$url" \
          && fm_pr_poll_merge_already_notified "$STATE" "$id" \
            "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
        return_task "$id" || true
      elif [ "$(sed -n 's/^mode=//p' "$meta" | tail -1)" = local-only ] \
          && [ -f "$STATE/$id.local-merge-return" ] \
          && [ ! -L "$STATE/$id.local-merge-return" ]; then
        branch=$(fm_task_branch "$meta" "$id")
        marked_sha=$(sed -n 's/^sha=//p' "$STATE/$id.local-merge-return" | head -1)
        merged_at=$(sed -n 's/^merged_at=//p' "$STATE/$id.local-merge-return" | head -1)
        [[ $marked_sha =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]] || continue
        [ "$(git -C "$project" rev-parse --verify "refs/heads/$branch" 2>/dev/null)" = "$marked_sha" ] || continue
        landing=$(sed -n 's/^landing_branch=//p' "$meta" | tail -1)
        if [ -z "$landing" ]; then
          landing=$(git -C "$project" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
          landing=${landing#origin/}
          if [ -z "$landing" ]; then
            for candidate in main master; do
              if git -C "$project" show-ref --verify --quiet "refs/heads/$candidate"; then landing=$candidate; break; fi
            done
          fi
        fi
        [ -n "$landing" ] || continue
        if git -C "$project" merge-base --is-ancestor "refs/heads/$branch" "refs/heads/$landing" 2>/dev/null; then
          return_task "$id" "$merged_at" || true
        fi
      fi
    done
    ;;
  *) exit 2 ;;
esac
