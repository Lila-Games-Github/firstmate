#!/usr/bin/env bash
# Read the watcher's bounded stage record for a stale-beat diagnostic.
# Usage: fm-watch-stage.sh diagnose STATE WATCHER_PID
# The record contains only fixed stage names, times, and a lock-bound token.
set -u

[ "${1:-}" = diagnose ] && [ "$#" -eq 3 ] || exit 2
state=$2
pid=$3
case "$pid" in ''|*[!0-9]*) exit 0 ;; esac
lock="$state/.watch.lock"
record="$state/.watch-stage-timing"
[ -f "$record" ] && [ ! -L "$record" ] || exit 0
[ "$(cat "$lock/pid" 2>/dev/null || true)" = "$pid" ] || exit 0
token=$(cat "$lock/stage-token" 2>/dev/null || true)
case "$token" in "$pid":[0-9]*) : ;; *) exit 0 ;; esac

# read(1) style parsing excludes a partial final line after an interrupted
# append. A completed stage without a following start is not called frozen.
last_byte=$(tail -c 1 "$record" 2>/dev/null | od -An -tu1 | tr -d ' ')
if [ "$last_byte" = 10 ]; then
  record_rows=$(cat "$record")
else
  record_rows=$(sed '$d' "$record")
fi
active=$(printf '%s\n' "$record_rows" | awk -F '\t' -v token="$token" '
  $2 != token { next }
  $1 == "start" && NF == 5 && $3 ~ /^[0-9]+$/ && $4 ~ /^[a-z-]+$/ && $5 ~ /^[0-9]+$/ {
    cycle=$3; stage=$4; started=$5; next
  }
  $1 == "end" && NF == 6 && $3 == cycle && $4 == stage && $5 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ {
    stage=""; started=""
  }
  END { if (stage != "") print stage " " started }
')
[ -n "$active" ] || exit 0
stage=${active%% *}
started=${active#* }
now=$(date +%s)
elapsed=$((now - started))
[ "$elapsed" -ge 0 ] || elapsed=0

# ps comm is the executable name, never argv. etimes is available on Linux;
# the fallback still reports identities on platforms without that field.
processes=$(ps -eo pid=,ppid=,comm=,etimes= 2>/dev/null) || \
  processes=$(ps -eo pid=,ppid=,comm= 2>/dev/null) || processes=
children=$(printf '%s\n' "$processes" | awk -v root="$pid" '
  { id[NR]=$1; parent[NR]=$2; parts=split($3, executable, "/"); comm[NR]=executable[parts]; age[NR]=$4 }
  END {
    seen[root]=1
    for (pass=0; pass<8; pass++) {
      changed=0
      for (i=1; i<=NR; i++) if (seen[parent[i]] && !seen[id[i]]) { seen[id[i]]=1; changed=1 }
      if (!changed) break
    }
    sep=""
    for (i=1; i<=NR; i++) if (id[i] != root && seen[id[i]]) {
      printf "%s%s:%s", sep, id[i], comm[i]
      if (age[i] ~ /^[0-9]+$/) printf ":%ss", age[i]
      sep=","
    }
  }
')
[ -n "$children" ] || children=none
printf 'stage=%s elapsed=%ss children=%s\n' "$stage" "$elapsed" "$children"
