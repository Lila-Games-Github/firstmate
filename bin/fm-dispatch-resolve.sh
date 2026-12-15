#!/usr/bin/env bash
# fm-dispatch-resolve.sh - resolve one concrete crewmate or scout dispatch
# profile from a task brief with typesafe.ai's System One model (Jev), opt-in.
#
# Usage:
#   fm-dispatch-resolve.sh <brief-file> [--project <name>] [--capability-evidence <json-file>]
#
# Opt-in gate: TYPESAFE_API_KEY non-empty in this process environment, else a
#   TYPESAFE_API_KEY= line in $FM_HOME/.env read with fmx_env_get, the same
#   accessor as FMX_PAIRING_TOKEN (bin/fm-env-lib.sh). The environment wins.
#   Absent in both: one "dispatch-resolve: off" line on stderr, nothing on
#   stdout, exit 0, no network call, so firstmate dispatches exactly as today.
#   The key lives in one shell variable and reaches curl as a header read from
#   a file descriptor, never on argv; nothing logs or writes it.
#
# What it does when on with at least one rule: one POST to
#   https://api.typesafe.ai/v1/systemone with the project name and the whole brief as
#   state and ONE Choice question whose
#   options are every rule's `when` from config/crew-dispatch.json plus one
#   fixed generic none option. Jev returns the matched rule, a probability per
#   option, and a confidence. Everything after that is jq: the confidence
#   floor, the rule's declared `approval` and `floor`, each profile's declared
#   `provider` and `floor`, the quota rows from ONE quota-axi --json snapshot,
#   and the spendPriority argmax over the eligible candidates. The model never
#   sees quota, catalogs, approvals, `why`, or `use`. With no rules, it returns
#   a non-clear result so firstmate keeps using the existing intake.
#   docs/configuration.md "Crew dispatch profiles" owns the declared fields and
#   "Typed dispatch resolution" owns this tool's operator contract.
#
# Output (stdout, TOON-style block):
#   dispatch-resolve:
#     status: clear | ambiguous | escalate | error
#     model/latency_ms/tokens, rule (when excerpt) and confidence, probabilities
#     reason: <why the status is not clear>
#     candidate: <harness>:<model> provider=.. scope=.. remaining=..% spendPriority=.. runway=.. -> eligible | eligible, unranked: <reason> | not eligible: <reason>
#     profile: --harness <h> ... | surface=playbot model=<m> effort=<e> (status clear only)
#   clear     -> pass harness flags to fm-spawn.sh; dispatch Playbot profiles through fm-playbot-lanes.mjs
#   ambiguous -> confidence below the floor; decide as today from the probabilities
#   escalate  -> the rule requires captain approval, no candidate is rankable, or a genuine tie
#   error     -> API, network, response, or quota-axi failure; decide as today
#   Every outcome exits 0 so an intake is never blocked by this tool.
#   Exit 2 only for a usage or configuration error (unreadable brief, an
#   existing unreadable rules file, malformed rules, or missing jq), which is
#   actionable, never selected around.
#
# Environment:
#   TYPESAFE_API_KEY is the only resolver-specific environment setting.
#
# Authority: this tool never replaces firstmate's judgment, quota-array-dispatch,
#   the captain-approval gate, or fm-spawn.sh validation; it publishes one
#   inspectable answer plus every candidate's evidence, in code.
set -u

TYPESAFE_API_KEY_PRIVATE=${TYPESAFE_API_KEY:-}
export -n TYPESAFE_API_KEY_PRIVATE 2>/dev/null || true
unset TYPESAFE_API_KEY

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-control-lib.sh
. "$SCRIPT_DIR/fm-control-lib.sh"
# shellcheck source=bin/fm-env-lib.sh
. "$SCRIPT_DIR/fm-env-lib.sh"
# shellcheck source=bin/fm-timing-lib.sh
. "$SCRIPT_DIR/fm-timing-lib.sh"
# shellcheck source=bin/fm-codex-catalog-lib.sh
. "$SCRIPT_DIR/fm-codex-catalog-lib.sh"
# shellcheck source=bin/fm-playbot-catalog-lib.sh
. "$SCRIPT_DIR/fm-playbot-catalog-lib.sh"

CONFIDENCE_FLOOR=0.6
TS_MODEL=jev-latest
TS_BASE=https://api.typesafe.ai
TS_TIMEOUT=5
DEFAULT_WHEN="No listed rule applies to this task."

die() { printf 'error: %s\n' "$1" >&2; exit 2; }
no_rules() {
  printf 'dispatch-resolve:\n  status: escalate\n  reason: no rules to match\n'
  exit 0
}
usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

BRIEF='' PROJECT='' EVIDENCE_FILE='' RULES_PATH="$CONFIG/crew-dispatch.json" RULES=''
while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || die "--project needs a value"; PROJECT=$2; shift 2 ;;
    --capability-evidence) [ $# -ge 2 ] || die "--capability-evidence needs a value"; EVIDENCE_FILE=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown flag $1" ;;
    *) [ -z "$BRIEF" ] || die "one brief file only"; BRIEF=$1; shift ;;
  esac
done

# ---- opt-in gate ---------------------------------------------------------------
if [ -z "$TYPESAFE_API_KEY_PRIVATE" ]; then
  TYPESAFE_API_KEY_PRIVATE=$(fmx_env_get TYPESAFE_API_KEY "$FM_HOME/.env")
fi
if [ -z "$TYPESAFE_API_KEY_PRIVATE" ]; then
  if [ -f "$RULES_PATH" ] && [ -n "$BRIEF" ] && [ -r "$BRIEF" ]; then
    home_real=$(realpath "$FM_HOME") || die "could not resolve home path"
    brief_real=$(realpath "$BRIEF") || die "could not resolve brief path"
    case "$brief_real" in
      "$home_real"/data/*/brief.md)
        task_id=${brief_real#"$home_real"/data/}
        task_id=${task_id%/brief.md}
        case "$task_id" in
          */*|'') die "brief has invalid task identity" ;;
        esac
        off_result=$(mktemp) || die "mktemp failed"
        printf '%s\n' '{"status":"off","reason":"resolver not enabled"}' > "$off_result"
        python3 "$SCRIPT_DIR/fm-routing-decision.py" write --home "$FM_HOME" --task "$task_id" --brief "$BRIEF" --config "$RULES_PATH" --record "$FM_HOME/data/$task_id/routing-decision.json" --result "$off_result" || { rm -f "$off_result"; die "decision record write failed"; }
        rm -f "$off_result"
        ;;
    esac
  fi
  echo "dispatch-resolve: off (TYPESAFE_API_KEY absent from the environment and $FM_HOME/.env)" >&2
  exit 0
fi

# ---- inputs --------------------------------------------------------------------
[ -n "$BRIEF" ] || die "brief file required (see --help)"
[ -r "$BRIEF" ] || die "brief file not readable: $BRIEF"
[ -z "$EVIDENCE_FILE" ] || [ -r "$EVIDENCE_FILE" ] || die "capability evidence not readable: $EVIDENCE_FILE"
[ -e "$RULES_PATH" ] || [ -L "$RULES_PATH" ] || no_rules
[ -r "$RULES_PATH" ] || die "rules file not readable: $RULES_PATH"
command -v jq >/dev/null 2>&1 || die "jq required"
RULES=$(mktemp) || die "mktemp failed"
trap 'rm -f "$RULES"' EXIT
cp "$RULES_PATH" "$RULES" || die "could not snapshot rules file: $RULES_PATH"
chmod 400 "$RULES" || die "could not protect rules snapshot"
VERIFIED_HARNESSES=$(fm_control_harnesses | jq -Rsc 'split("\n") | map(select(length > 0))')

# The fields this tool consumes must be well formed; bootstrap owns the wider
# schema diagnostic, but an intake never selects around a malformed file.
CODEX_MAX_MODELS=$(fm_codex_model_supports_level_json max)
rules_err=$(jq -r --argjson verified_harnesses "$VERIFIED_HARNESSES" --argjson codex_max_models "$CODEX_MAX_MODELS" --arg provider_re "$FM_QUOTA_PROVIDER_ID_RE" '
  def verified($h): $verified_harnesses | index($h);
  def provider_id($p): ($p | type) == "string" and ($p | test($provider_re));
  def effort_ok($h; $m; $e):
    if $e == null then true
    elif ($e | type) != "string" then false
    elif $e == "ultra" then (($h == "pi" or $h == "pi-signed") and (($m | type) == "string") and ($m | startswith("codex-native/")) and ($m | length) > 13)
    elif $h == "claude" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "codex" then ((["low","medium","high","xhigh"] | index($e)) != null or ($e == "max" and ($codex_max_models | index($m)) != null))
    elif $h == "grok" or $h == "agy" then (["low","medium","high"] | index($e)) != null
    elif $h == "pi" or $h == "pi-signed" or $h == "omp" or $h == "muse" then (["low","medium","high","xhigh","max"] | index($e)) != null
    elif $h == "rovo" then (["low","medium","high","max"] | index($e)) != null
    elif $h == "opencode" or $h == "kimi" or $h == "cursor" then false
    else true end;
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def floor_bad($f; $need_provider):
    ($f | type) != "object"
    or (($f.scope | type) != "string") or (($f.scope | length) == 0)
    or (($f.min_percent | type) != "number") or ($f.min_percent < 0) or ($f.min_percent > 100)
    or (if $need_provider
        then (provider_id($f.provider) | not)
        else ($f | has("provider"))
        end);
  def profile_bad($p):
    ($p | type) != "object"
    or (if $p.surface? == "playbot" then ($p | has("harness")) or (($p.model | type) != "string") or (($p.model | length) == 0)
        else ($p | has("surface")) or (($p.harness | type) != "string") or (($p.harness | length) == 0) end)
    or ($p | has("model") and ((.model | type) != "string" or (.model | length) == 0))
    or ($p | has("effort") and ((.effort | type) != "string" or (.effort | length) == 0))
    or ($p | has("provider") and (provider_id(.provider) | not))
    or ($p | has("prepaid_preference") and (.prepaid_preference | type) != "boolean")
    or ($p | has("floor") and floor_bad(.floor; false));
  def duplicate_profiles($items):
    ($items | map([(.harness // .surface), (.model // null), (.effort // null)] | @json)) as $keys
    | ($keys | length) != ($keys | unique | length);
  if type != "object" then "top-level value must be an object"
  elif has("rules") and (.rules | type) != "array" then "rules must be an array"
  elif any((.rules // [])[]; type != "object") then "each rule must be an object"
  elif any((.rules // [])[]; (.when | type) != "string" or (.when | length) == 0) then "each rule needs non-empty when"
  elif any((.rules // [])[]; (.id | type) != "string" or (.id | test("^[a-z][a-z0-9_-]*$") | not) or .id == "default") then "each rule needs a stable id matching ^[a-z][a-z0-9_-]*$ other than default"
  elif (([.rules[]?.id] | length) != ([.rules[]?.id] | unique | length)) then "rule ids must be unique"
  elif any((.rules // [])[]; has("constraints") and ((.constraints | type) != "object" or ((.constraints | keys - ["allowed_reviewer_families", "different_from_author", "required_capabilities"]) | length) > 0 or (has("allowed_reviewer_families") and ((.constraints.allowed_reviewer_families | type) != "array" or (.constraints.allowed_reviewer_families | length) == 0 or any(.constraints.allowed_reviewer_families[]; type != "string" or length == 0))) or (has("different_from_author") and (.constraints.different_from_author | type) != "boolean") or (has("required_capabilities") and ((.constraints.required_capabilities | type) != "array" or any(.constraints.required_capabilities[]; type != "string" or length == 0))))) then "rule constraints are malformed"
  elif any((.rules // [])[]; (profiles(.use) | length) == 0) then "each rule needs at least one use profile"
  elif any((.rules // [])[]; has("approval") and .approval != "captain") then "approval must be \"captain\" when present"
  elif any((.rules // [])[]; has("select") and ((.select | type) != "string" or (.select | length) == 0)) then "select must be a non-empty string"
  elif any((.rules // [])[]; .select as $s | has("select") and (["quota-balanced", "ordered", "ranked"] | index($s) == null)) then
    "unknown select: " + ([.rules[] | .select as $s | select(has("select") and (["quota-balanced", "ordered", "ranked"] | index($s) == null)) | .select] | unique | join(", "))
  elif any((.rules // [])[]; has("floor") and floor_bad(.floor; true)) then "rule floor needs scope, min_percent 0..100, and provider matching ^[a-z0-9]+(-[a-z0-9]+)*\\z"
  elif any((.rules // [])[] | profiles(.use)[]; profile_bad(.)) then "each use profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif any((.rules // [])[]; duplicate_profiles(profiles(.use))) then "each rule use must not contain duplicate harness, model, and effort profiles"
  elif any((.rules // [])[] | profiles(.use)[] | select(.surface? != "playbot"); (verified(.harness) | not)) then "each use profile must name a verified harness"
  elif any((.rules // [])[] | profiles(.use)[] | select(.surface? != "playbot"); (effort_ok(.harness; .model; .effort) | not)) then "each use profile effort must be supported by its harness and model"
  elif has("default") and (profiles(.default) | length) == 0 then "default must be a profile object or non-empty profile array"
  elif has("default") and any(profiles(.default)[]; profile_bad(.)) then "each default profile needs harness; model, effort, and floor must be well formed, and provider must match ^[a-z0-9]+(-[a-z0-9]+)*\\z when present"
  elif has("default") and duplicate_profiles(profiles(.default)) then "default must not contain duplicate harness, model, and effort profiles"
  elif has("default") and any(profiles(.default)[] | select(.surface? != "playbot"); (verified(.harness) | not)) then "each default profile must name a verified harness"
  elif has("default") and any(profiles(.default)[] | select(.surface? != "playbot"); (effort_ok(.harness; .model; .effort) | not)) then "each default profile effort must be supported by its harness and model"
  else empty end
' "$RULES" 2>/dev/null) || die "malformed rules file: $RULES_PATH (not JSON)"
[ -z "$rules_err" ] || die "malformed rules file: $RULES_PATH - $rules_err"
playbot_err=$(fm_playbot_profiles_error "$RULES") || die "malformed rules file: $RULES_PATH - $playbot_err"

missing_provider=$(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ((.rules // [])[] | profiles(.use)[] | select(.surface? != "playbot" and (has("provider") | not)) | "use\t\(.harness)"),
  (profiles(.default // null)[] | select(.surface? != "playbot" and (has("provider") | not)) | "default\t\(.harness)")
' "$RULES" | while IFS=$'\t' read -r location harness; do
  if ! fm_quota_single_provider_for_harness "$harness" >/dev/null; then
    printf '%s\t%s\n' "$location" "$harness"
    break
  fi
done)
if [ -n "$missing_provider" ]; then
  IFS=$'\t' read -r location harness <<< "$missing_provider"
  die "malformed rules file: $RULES_PATH - $location profiles whose harness lacks one authoritative provider family require provider: $harness"
fi

# ---- harness -> provider map, from the single owner in fm-quota-axi-lib.sh -----
PMAP='{}'
while IFS= read -r h; do
  [ -n "$h" ] || continue
  p=$(fm_quota_single_provider_for_harness "$h" 2>/dev/null) || p=''
  PMAP=$(jq -c --arg h "$h" --arg p "$p" '. + {($h): (if $p == "" then null else $p end)}' <<<"$PMAP")
done < <(jq -r '
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  ([((.rules // [])[]) | profiles(.use)[]] + profiles(.default // null))
  | map(.harness) | map(select(. != null)) | unique | .[]' "$RULES")

RULE_COUNT=$(jq -r '(.rules // []) | length' "$RULES")
EVIDENCE='{}'
if [ -n "$EVIDENCE_FILE" ]; then
  EVIDENCE=$(jq -c 'if type == "object" and ((.capabilities // {}) | type) == "object" and ((.author_family // "") | type) == "string" and ((.source // "") | type) == "string" then {capabilities: (.capabilities // {}), author_family: (.author_family // null), source: (.source // null)} else error("invalid capability evidence") end' "$EVIDENCE_FILE") || die "malformed capability evidence"
fi

# A decision is scoped to one task in the effective home, even on an error.
BRIEF_REAL=$(realpath "$BRIEF") || die "could not resolve brief path"
HOME_REAL=$(realpath "$FM_HOME") || die "could not resolve home path"
case "$BRIEF_REAL" in
  "$HOME_REAL"/data/*/brief.md) TASK_ID=${BRIEF_REAL#"$HOME_REAL"/data/}; TASK_ID=${TASK_ID%/brief.md} ;;
  *) die "brief must be $HOME_REAL/data/<task>/brief.md for decision recording" ;;
esac
case "$TASK_ID" in */*|'') die "brief has invalid task identity" ;; esac
BRIEF_SNAPSHOT=$(mktemp) || die "mktemp failed"
EVIDENCE_SNAPSHOT=''
trap 'rm -f "$RULES" "$BRIEF_SNAPSHOT" "$EVIDENCE_SNAPSHOT"' EXIT
cp "$BRIEF" "$BRIEF_SNAPSHOT" || die "could not snapshot brief: $BRIEF"
if [ -n "$EVIDENCE_FILE" ]; then
  EVIDENCE_SNAPSHOT=$(mktemp) || die "mktemp failed"
  printf '%s\n' "$EVIDENCE" > "$EVIDENCE_SNAPSHOT"
fi

record_decision() {
  local result_file
  result_file=$(mktemp) || die "mktemp failed"
  printf '%s\n' "$1" > "$result_file"
  if [ -n "$EVIDENCE_SNAPSHOT" ] && [ "${2:-}" != error ]; then
    python3 "$SCRIPT_DIR/fm-routing-decision.py" write --home "$FM_HOME" --task "$TASK_ID" --brief "$BRIEF_SNAPSHOT" --config "$RULES" --record "$FM_HOME/data/$TASK_ID/routing-decision.json" --result "$result_file" --evidence "$EVIDENCE_SNAPSHOT" || die "decision record write failed"
  else
    python3 "$SCRIPT_DIR/fm-routing-decision.py" write --home "$FM_HOME" --task "$TASK_ID" --brief "$BRIEF_SNAPSHOT" --config "$RULES" --record "$FM_HOME/data/$TASK_ID/routing-decision.json" --result "$result_file" || die "decision record write failed"
  fi
  rm -f "$result_file"
}

emit_error() {
  local reason=$1
  local record_reason=$reason
  case "$record_reason" in http\ *) record_reason=${record_reason%%:*} ;; esac
  record_decision "$(jq -n --arg reason "$record_reason" '{status:"error",rule:null,reason:$reason}')" error
  echo "dispatch-resolve: error ($reason)" >&2
  printf 'dispatch-resolve:\n  status: error\n  reason: %s\n' "$reason"
  exit 0
}

if [ "$RULE_COUNT" -eq 0 ]; then
  record_decision '{"status":"escalate","reason":"no rules to match"}'
  no_rules
fi

RESP_FILE=$(mktemp) || die "mktemp failed"
QUOTA=$(mktemp) || { rm -f "$RESP_FILE"; die "mktemp failed"; }
trap 'rm -f "$RULES" "$BRIEF_SNAPSHOT" "$EVIDENCE_SNAPSHOT" "$RESP_FILE" "$QUOTA"' EXIT
LAT_MS=null
command -v curl >/dev/null 2>&1 || emit_error "curl not installed"
  REQUEST=$(jq -n --rawfile brief "$BRIEF_SNAPSHOT" --arg project "$PROJECT" --arg model "$TS_MODEL" \
    --arg none_criterion "$DEFAULT_WHEN" --slurpfile rules "$RULES" '
    ($rules[0]) as $cfg |
    ($cfg.rules | map({key: .id, value: .when}) | from_entries) as $criteria |
    {
      model: $model,
      state: {task: {project: $project, brief: $brief}},
      questions: {
        rule: {
          type: "choice",
          instructions: "Which ONE dispatch rule best fits `task` (read `task.brief` and `task.project`)? Each option is the rule'"'"'s own matching condition; pick `default` when no rule'"'"'s condition is met, including when a rule'"'"'s own exemption text excludes this task.",
          criteria: ($criteria + {default: $none_criterion})
        }
      }
    }')
  T0=$(fm_timing_now_ms)
  HTTP=$(printf '%s' "$REQUEST" | curl -sS --max-time "$TS_TIMEOUT" -o "$RESP_FILE" -w '%{http_code}' \
    -X POST "$TS_BASE/v1/systemone" -H 'Content-Type: application/json' \
    -H @/dev/fd/3 3< <(printf 'Authorization: Bearer %s\n' "$TYPESAFE_API_KEY_PRIVATE") \
    --data-binary @- 2>/dev/null) || HTTP=000
  T1=$(fm_timing_now_ms)
  LAT_MS=$(( T1 - T0 ))
  [ "$HTTP" = 200 ] || emit_error "http $HTTP after ${LAT_MS} ms: $(head -c 200 "$RESP_FILE" 2>/dev/null | tr '\n' ' ')"
jq -e --slurpfile rules "$RULES" '
    (($rules[0].rules | map(.id)) + ["default"] | sort) as $choices |
    (.answers.rule.choice | type) == "string" and
    (.answers.rule.confidence | type) == "number" and
    .answers.rule.confidence >= 0 and .answers.rule.confidence <= 1 and
    (.answers.rule.probabilities | type) == "object" and
    ((.answers.rule.probabilities | keys | sort) == $choices) and
    all(.answers.rule.probabilities[]; type == "number" and . >= 0 and . <= 1) and
    ((.answers.rule.probabilities | [.[]] | add) as $total | $total >= 0.99 and $total <= 1.01) and
    ((has("usage") | not) or
      ((.usage | type) == "object" and
       (.usage.input_tokens | type) == "number" and
       (.usage.output_tokens | type) == "number"))' \
  "$RESP_FILE" >/dev/null 2>&1 || emit_error "response is not a rule Choice answer"

# ---- quota evidence: one quota-axi --json snapshot -----------------------------
command -v quota-axi >/dev/null 2>&1 || emit_error "quota-axi not installed"
quota-axi --json > "$QUOTA" 2>/dev/null || emit_error "quota-axi --json failed"
fm_quota_json_valid < "$QUOTA" || emit_error "quota-axi --json returned an invalid snapshot"

# ---- resolution: declared gates + quota evidence + argmax, all in jq ------------
RESULT=$(jq -n --arg floor "$CONFIDENCE_FLOOR" --argjson lat "$LAT_MS" --arg none_criterion "$DEFAULT_WHEN" --argjson pmap "$PMAP" --argjson evidence "$EVIDENCE" \
  --slurpfile resp "$RESP_FILE" --slurpfile rules "$RULES" --slurpfile quota "$QUOTA" '
  ($resp[0]) as $r | ($rules[0]) as $cfg | ($quota[0]) as $q | ($r.answers.rule) as $a |
  ($a.choice) as $choice |
  (if $choice == "default" then null else ([$cfg.rules[] | select(.id == $choice)] | first) end) as $rule |
  ($rule.constraints // {}) as $constraints |
  def profiles($v): if ($v | type) == "array" then $v elif ($v | type) == "object" then [$v] else [] end;
  def prov($p): ([$q.providers[] | select(.provider == $p)] | first) // null;
  def rows($p): (prov($p) | .quotaSemantics.effectiveAvailability // []);
  def bare($m): ($m | split("/") | last);
  def provider_of($c): ($c.provider // (if $c.harness? then $pmap[$c.harness] else null end) // null);
  def measured($p):
    (prov($p) != null and (["known", "partial"] | index(prov($p).quotaSemantics.status)) != null);
  def applicable($p; $m):
    (bare($m)) as $bare |
    [rows($p)[] | select(
      .scope == "all_models" or .scope == "all_products" or
      ($m != "" and (.scope == ("model:" + $bare) or .scope == ("product:" + $bare)))
    )];
  def floor_state($f; $p):
    if $f == null then "none"
    elif prov($p) == null or (measured($p) | not) then "unknown"
    else [rows($p)[] | select(.scope == $f.scope)] as $matches
      | if ($matches | length) == 0 or any($matches[]; .status != "known") then "unknown"
        elif any($matches[]; .effectivePercentRemaining < $f.min_percent) then "below"
        else "ok"
        end
    end;
  def evidence($rows):
    $rows | map({scope, status, pct: (.effectivePercentRemaining // null), runway: (.runway.status // null), spendPriority: (.selection.spendPriority // null)});
  def evaluate($c; $policy):
    (provider_of($c)) as $p |
    if $constraints.allowed_reviewer_families and (($constraints.allowed_reviewer_families | index($p)) == null) then {profile: $c, provider: $p, eligible: false, reason: "reviewer family outside allowed_reviewer_families"}
    elif $constraints.different_from_author == true and ($evidence.author_family // null) == null then {profile: $c, provider: $p, eligible: false, reason: "author family evidence missing"}
    elif $constraints.different_from_author == true and $p == $evidence.author_family then {profile: $c, provider: $p, eligible: false, reason: "reviewer family matches author family"}
    elif any(($constraints.required_capabilities // [])[]; $evidence.capabilities[.] != true) then {profile: $c, provider: $p, eligible: false, reason: "required capability evidence missing"}
    elif $p == null and $c.surface? == "playbot" then {profile: $c, eligible: true, unranked: true, unknown: true, reason: "Playbot quota not mapped; verify live lane quota"}
    elif $p == null then {profile: $c, eligible: false, reason: "no provider family for harness \($c.harness); declare provider on the profile"}
    elif prov($p) == null then {profile: $c, provider: $p, eligible: true, unranked: true, reason: "provider \($p) not in the quota snapshot"}
    else
      (applicable($p; ($c.model // ""))) as $rows |
      (evidence($rows)) as $bounds |
      (floor_state($c.floor; $p)) as $profile_floor_state |
      if ($policy == "ordered" or $policy == "ranked") and
         $c.prepaid_preference == true and prov($p).credits.unit == "usd" and
         (prov($p).credits.remaining | type) == "number" and prov($p).credits.remaining <= 0 then
        {profile: $c, provider: $p, bounds: $bounds, eligible: false,
         reason: "prepaid credits exhausted: quota-axi provider \($p) credits.remaining=\(prov($p).credits.remaining) USD"}
      elif any($rows[]; (.runway.status // "") == "exhausted_now") then
        ($rows | map(select((.runway.status // "") == "exhausted_now")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: ($bad.effectivePercentRemaining // null), runway: $bad.runway.status, eligible: false, reason: "runway exhausted_now at \($bad.scope)"}
      elif any($rows[]; .status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0) then
        ($rows | map(select(.status == "known" and (.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining <= 0)) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: false, reason: "0% remaining at \($bad.scope)"}
      elif $profile_floor_state == "below" then
        ([rows($p)[] | select(
          .scope == $c.floor.scope and
          .effectivePercentRemaining < $c.floor.min_percent
        )] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($floor_row.scope // $c.floor.scope), pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: false, reason: "profile floor \($c.floor.scope) below \($c.floor.min_percent)%"}
      elif (measured($p) | not) then
        ($rows | first) as $row |
        {profile: $c, provider: $p, bounds: $bounds, scope: ($row.scope // null), pct: ($row.effectivePercentRemaining // null), runway: ($row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "provider \($p) unmeasured (\(prov($p).quotaSemantics.status))"}
      elif ($rows | length) == 0 then
        {profile: $c, provider: $p, bounds: $bounds, eligible: true, unranked: true, unknown: true, reason: "no applicable quota row for provider \($p)"}
      elif $profile_floor_state == "unknown" then
        ([rows($p)[] | select(.scope == $c.floor.scope)] | first) as $floor_row |
        {profile: $c, provider: $p, bounds: $bounds, scope: $c.floor.scope, pct: ($floor_row.effectivePercentRemaining // null), runway: ($floor_row.runway.status // null), eligible: true, unranked: true, unknown: true, reason: "profile floor \($c.floor.scope) is unverifiable: not rankable"}
      elif any($rows[]; .status != "known") then
        ($rows | map(select(.status != "known")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, eligible: true, unranked: true, unknown: true, reason: "quota row \($bad.scope) unknown: not rankable"}
      elif any($rows[]; (.selection.spendPriority | type) != "number") then
        ($rows | map(select((.selection.spendPriority | type) != "number")) | first) as $bad |
        {profile: $c, provider: $p, bounds: $bounds, scope: $bad.scope, pct: $bad.effectivePercentRemaining, runway: $bad.runway.status, eligible: true, unranked: true, reason: "spendPriority missing or non-numeric at \($bad.scope): not rankable"}
      else
        ($rows | min_by(.selection.spendPriority)) as $limiting |
        {profile: $c, provider: $p, bounds: $bounds, scope: $limiting.scope, pct: $limiting.effectivePercentRemaining,
         spendPriority: $limiting.selection.spendPriority, runway: $limiting.runway.status, eligible: true, reason: "ok"}
      end
    end;
  (if $rule == null then "none" else floor_state($rule.floor; $rule.floor.provider) end) as $rule_floor_state |
  (if $choice != "default" and $rule == null then []
   elif $rule == null then profiles($cfg.default // null)
   else profiles($rule.use)
   end) as $answer_use |
  (if $choice != "default" and $rule == null then {invalid: "rule \($choice) is not in the rules file"}
   elif $rule == null then {source: "default", use: profiles($cfg.default // null), note: "no rule matched", policy: "legacy"}
   elif ($rule.approval // "") == "captain" then {source: $choice, escalate: "rule requires the captain'"'"'s explicit approval before dispatch"}
   elif $rule_floor_state == "unknown" then {source: $choice, escalate: "rule \($choice) floor \($rule.floor.provider)/\($rule.floor.scope) is unverifiable"}
   elif $rule_floor_state == "below"
     then {source: "default", use: profiles($cfg.default // null), note: "rule \($choice) floor \($rule.floor.scope) below \($rule.floor.min_percent)%: fall through to default", policy: "legacy"}
   else {source: $choice, use: profiles($rule.use), note: "rule matched", policy: ($rule.select // "legacy")} end) as $sel |
  {
    model: $r.model, latency_ms: $lat, tokens: ($r.usage // null),
    rule: $choice,
    rule_when: (if $rule == null then $none_criterion else $rule.when end | .[0:60]),
    confidence: $a.confidence, probabilities: $a.probabilities,
    selection_policy: (if $rule == null then "default" else ($rule.select // "legacy") end)
  } as $ev |
  if $sel.invalid then $ev + {status: "error", reason: $sel.invalid}
  elif $a.confidence < ($floor | tonumber) then
    $ev + {status: "ambiguous", reason: "confidence \($a.confidence) below floor \($floor)", candidates: ($answer_use | map(evaluate(.; ($sel.policy // "legacy"))))}
  elif $sel.escalate then
    $ev + {status: "escalate", reason: $sel.escalate, candidates: ($answer_use | map(evaluate(.; ($sel.policy // "legacy"))))}
  elif ($sel.use | length) == 0 then $ev + {status: "escalate", reason: "no profiles configured for \($sel.source)", note: $sel.note, candidates: []}
  else
    ($sel.use | map(evaluate(.; $sel.policy))) as $cands |
    ([$cands[] | select(.profile.surface? == "playbot" and .eligible)] | first) as $playbot |
    ([$cands[] | select(.eligible and ((.unranked // false) | not))]) as $elig |
    ([$cands[] | select(.unranked)]) as $unranked |
    (if $sel.policy == "ordered" then ([$cands[] | select(.eligible)] | first)
     elif $sel.policy == "ranked" then
       ([$elig[] | select(.profile.prepaid_preference == true and .provider != null and
          (prov(.provider).credits.unit == "usd") and
          ((prov(.provider).credits.remaining | type) == "number") and
          prov(.provider).credits.remaining > 0)]) as $prepaid |
       (if ($prepaid | length) > 0 then $prepaid else $elig end) as $pool |
       (if ($pool | length) == 0 then null else $pool | max_by(.spendPriority) end)
     else null end) as $explicit |
    if $sel.policy == "ordered" and $explicit != null then
      $ev + {status: "clear", note: $sel.note, candidates: $cands, chosen: $explicit,
        selection_reason: "first eligible profile in listed order", routing_rule: $sel.source}
    elif $sel.policy == "ranked" and $explicit != null then
      ([$elig[] | select(.profile.prepaid_preference == true and .provider != null and
        prov(.provider).credits.unit == "usd" and
        (prov(.provider).credits.remaining | type) == "number" and
        prov(.provider).credits.remaining > 0)]) as $prepaid |
      (if ($prepaid | length) > 0 then $prepaid else $elig end) as $pool |
      if ([$pool[] | select(.spendPriority == $explicit.spendPriority)] | length) > 1 then
        $ev + {status: "escalate", reason: "genuine spendPriority tie", note: $sel.note, candidates: $cands}
      else $ev + {status: "clear", note: $sel.note, candidates: $cands, chosen: $explicit,
        selection_reason: (if ($prepaid | length) > 0 then "prepaid preference then highest spendPriority" else "highest spendPriority among eligible candidates" end),
        routing_rule: $sel.source} end
    elif $sel.policy == "legacy" or $sel.policy == "quota-balanced" then
    if $playbot != null then $ev + {status: "clear", note: $sel.note, candidates: $cands, chosen: $playbot,
      selection_reason: "eligible Playbot profile has priority",
      fallback: ([$sel.use[] | select(. != $playbot.profile)] | first),
      routing_rule: $sel.source}
    elif ($elig | length) == 0 then $ev + {status: "escalate", reason: "no rankable eligible candidate", note: $sel.note, candidates: $cands}
    else
      ($elig | max_by(.spendPriority)) as $best |
      ([$elig[] | select(.spendPriority == $best.spendPriority)] | length) as $ties |
      if $ties > 1 then $ev + {status: "escalate", reason: "genuine spendPriority tie", note: $sel.note, candidates: $cands}
      else $ev + {status: "clear", note: $sel.note, candidates: $cands, chosen: $best,
        selection_reason: "highest spendPriority among eligible candidates",
        routing_rule: $sel.source}
        + (if ($unranked | length) > 0 then
             {unranked_note: "\($unranked | length) eligible candidate(s) unranked (\([$unranked[].provider] | unique | join(", ")))"}
           else {} end)
      end
    end
    else $ev + {status: "escalate", reason: "no rankable eligible candidate", note: $sel.note, candidates: $cands}
    end
  end') || emit_error "resolution failed"

record_decision "$RESULT"

TEXT=$(jq -r '
  def flat: tostring | gsub("[\t\r\n]"; " ");
  def show($value): ($value // "-") | flat;
  def shell_arg: flat | @sh;
  "dispatch-resolve:",
  "  status: \(.status | flat)",
  "  model: \(show(.model))   latency_ms: \(show(.latency_ms))   tokens: \(show(.tokens.input_tokens))/\(show(.tokens.output_tokens))",
  "  rule: \(.rule | flat) (\(.rule_when | flat))   confidence: \(.confidence | flat)",
  "  probabilities: \([.probabilities | to_entries[] | "\(.key | flat)=\(.value | flat)"] | join(" "))",
  (if .reason then "  reason: \(.reason | flat)" else empty end),
  (if .note then "  note: \(.note | flat)" else empty end),
  (if .unranked_note then "  note: \(.unranked_note | flat)" else empty end),
  (if .rule != "default" and .status != "error" and (.selection_policy // "legacy") == "legacy" then "  advisory: rule has no explicit select policy; legacy Playbot precedence remains active" else empty end),
  (.candidates[]? | "  candidate: \((.profile.harness // .profile.surface) | flat):\(show(.profile.model))"
      + (if .provider then "  provider=\(.provider | flat)" else "" end)
      + (if .scope then "  scope=\(.scope | flat)  remaining=\(show(.pct))%  spendPriority=\(show(.spendPriority))  runway=\(show(.runway))" else "" end)
      + (if (.bounds // [] | length) > 1 then "  bounds=" + ([.bounds[] | "\(.scope | flat):\(show(.pct))%/\((.runway // .status) | flat)"] | join(",")) else "" end)
      + "  -> " + (if .unranked then "eligible, unranked: \(.reason | flat): disclosed uncertainty" elif .eligible then "eligible" else "not eligible: \(.reason | flat)" end)),
  (if .chosen and .chosen.profile.surface? == "playbot" then
      "  profile: surface=playbot model=\(.chosen.profile.model | flat) effort=\(.chosen.profile.effort | flat) routing-rule=\(.routing_rule | flat)"
    elif .chosen then "  profile: --harness \(.chosen.profile.harness | shell_arg)"
      + (if .chosen.profile.model then " --model \(.chosen.profile.model | shell_arg)" else "" end)
      + (if .chosen.profile.effort then " --effort \(.chosen.profile.effort | shell_arg)" else "" end)
      + " --routing-rule \(.routing_rule | shell_arg) --routing-provider \(.chosen.provider | shell_arg)" else empty end),
  (if .fallback then "  fallback: \((.fallback.harness // .fallback.surface) | flat)/\(.fallback.model | flat)/\(.fallback.effort | flat)" else empty end)' <<<"$RESULT") || emit_error "output rendering failed"
printf '%s\n' "$TEXT"
exit 0
