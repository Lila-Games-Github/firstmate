#!/usr/bin/env bash
# Check exact ticket references on explicitly supplied GitHub PRs before a
# worker resumes or repeats validation.
# Usage: fm-ticket-pr-check.sh <owner/repo> <landing-branch> <ticket-id>[,<ticket-id>...] <pr-url> [<pr-url>...]
# A successful result is a search lead only. The supervisor must compare the
# actual diff and evidence with every acceptance item and Main's ownership
# record before declaring delivery. No fleet state is read or changed.
set -eu

die() { printf 'fm-ticket-pr-check: %s\n' "$*" >&2; exit 2; }
[ "$#" -ge 4 ] || die 'expected repository, landing branch, ticket IDs, and at least one PR URL'
repo=$1 branch=$2 tickets=$3
shift 3
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die 'repository must be owner/repo'
[[ "$branch" =~ ^[A-Za-z0-9_./-]+$ ]] || die 'invalid landing branch'
command -v gh-axi >/dev/null 2>&1 || die 'gh-axi is required'

case "$tickets" in ''|,*|*,|*,,*) die 'invalid ticket list' ;; esac
old_ifs=$IFS
IFS=,
# shellcheck disable=SC2206 # A comma-separated argument is the documented interface.
ticket_list=( $tickets )
IFS=$old_ifs
for ticket in "${ticket_list[@]}"; do
  case "$ticket" in ''|*[!A-Za-z0-9_-]*) die "invalid ticket ID: $ticket" ;; esac
done

pr_count=0
ticket_hits='|'
for url in "$@"; do
  case "$url" in
    "https://github.com/$repo/pull/"*) number=${url##*/} ;;
    *) die "PR URL is outside $repo: $url" ;;
  esac
  case "$number" in ''|*[!0-9]*) die "invalid PR number: $url" ;; esac
  pr_count=$((pr_count + 1))
  predicate=".html_url == \"$url\" and .merged_at != null and .base.ref == \"$branch\""
  result=$(gh-axi api "/repos/$repo/pulls/$number" --jq "$predicate") || die "could not read $url"
  [ "$result" = true ] || die "PR is unmerged, on another branch, or unverified: $url"
  for ticket in "${ticket_list[@]}"; do
    predicate="((.title // \"\") + \"\\n\" + (.body // \"\")) | test(\"(^|[^A-Za-z0-9_-])$ticket([^A-Za-z0-9_-]|$)\")"
    result=$(gh-axi api "/repos/$repo/pulls/$number" --jq "$predicate") || die "could not read ticket references in $url"
    if [ "$result" = true ]; then
      case "$ticket_hits" in *"|$ticket|"*) ;; *) ticket_hits="$ticket_hits$ticket|" ;; esac
    fi
  done
done

printf 'PRs observed: %s / %s supplied\n' "$pr_count" "$#"
hits=0
for ticket in "${ticket_list[@]}"; do
  case "$ticket_hits" in
    *"|$ticket|"*) hits=$((hits + 1)); printf 'Ticket lead: %s\n' "$ticket" ;;
    *) printf 'Ticket absent: %s\n' "$ticket" ;;
  esac
done
printf 'Ticket leads: %s / %s requested\n' "$hits" "${#ticket_list[@]}"
[ "$hits" -eq "${#ticket_list[@]}" ] || die 'some ticket IDs have no exact merged PR lead'
printf 'Scope and Main ownership: unverified; inspect every acceptance item before claiming delivery.\n'
