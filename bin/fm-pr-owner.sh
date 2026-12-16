#!/usr/bin/env bash
# Resolve a canonical GitHub PR URL to exactly one task in this home's state.
# Usage: fm-pr-owner.sh <pr-url> [expected-task-id]
# The optional ID rechecks an earlier selection just before delivery.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ] || [ -z "${FM_HOME:-}" ]; then
  echo 'error: usage: FM_HOME=<home> fm-pr-owner.sh <canonical-github-pr-url> [expected-task-id]' >&2
  exit 2
fi
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
URL=$1
if ! fm_pr_url_parse "$URL" || [ "$FM_PR_PROVIDER" != github ]; then
  echo "error: non-canonical GitHub PR URL: $URL" >&2
  exit 2
fi
if [ "$#" -eq 2 ] && ! fm_pr_task_id_valid "$2"; then
  echo 'error: invalid expected task id' >&2
  exit 2
fi
[ -d "$STATE" ] || { echo 'error: this home has no state directory' >&2; exit 1; }

owner=
for meta in "$STATE"/*.meta; do
  [ -e "$meta" ] || [ -L "$meta" ] || continue
  # The exact pr= line is the only ownership claim; review subscriptions do
  # not confer ownership. A corrupt claimant is a refusal, not an absent one.
  grep -qxF "pr=$URL" "$meta" 2>/dev/null || continue
  id=${meta##*/}
  id=${id%.meta}
  if ! fm_pr_task_id_valid "$id" || [ ! -f "$meta" ] || [ -L "$meta" ] ||
    ! fm_pr_metadata_identity_parse "$meta" || [ "$FM_PR_META_URL" != "$URL" ]; then
    echo 'error: malformed or unsafe PR owner metadata in this home' >&2
    exit 1
  fi
  if [ -n "$owner" ]; then
    echo 'error: ambiguous PR owner: more than one task in this home records this URL' >&2
    exit 1
  fi
  owner=$id
done
if [ -z "$owner" ]; then
  echo 'error: no local task in this home owns this PR' >&2
  exit 1
fi
if [ "$#" -eq 2 ] && [ "$owner" != "$2" ]; then
  echo 'error: PR owner changed before delivery; steer refused' >&2
  exit 1
fi
printf '%s\n' "$owner"
