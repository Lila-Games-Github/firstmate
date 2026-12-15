#!/usr/bin/env bash
# Scaffold a crewmate brief or persistent secondmate charter at
# data/<task-id>/brief.md under the active firstmate home.
# For ordinary tasks, the standard Setup/Rules/Definition-of-done contract is
# filled in. Ship and scout `# Task` sections have two subsections Firstmate
# fills before dispatch: `{TASK}` under `## Captain's intent` (the captain's
# own ask plus the context needed to read it, including the substance of any
# report, decision, or PR the ask refers to, without added speaker labels or
# direct address) and `{FIRSTMATE_SPEC}`
# under `## Firstmate spec` (build instructions, which are never the captain's
# intent). bin/fm-dod-lib.sh owns the no-mistakes intent and target contracts those
# subsections feed; bin/fm-spawn.sh refuses leftover placeholders and a
# `## Captain's intent` line opening with a Captain label or address. Secondmate
# charters still use a single `{TASK}` charter fill. Firstmate may adjust other
# sections when the task genuinely deviates (e.g. working an existing external
# PR instead of shipping a new one).
# Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [--kind feat|fix] [--branch-name <slug>] [--green-final-head] [--test-infra|--unblock] [--open-questions <register>] [--lane --landing-branch <branch> [--lane-branch <branch>]] [--herdr-lab] [--template <file-or-name> [--set NAME=value|--set-file NAME=path]...] [--no-template <reason>]
#        fm-brief.sh <task-id> <repo-name> --scout [--herdr-lab]
#        fm-brief.sh <task-id> --secondmate {<project>...|--no-projects}
#   Private project templates live at data/brief-templates/<registry-project-name>/<name>.md.
#   Each declares name, project, when, and comma-separated placeholders in a
#   --- front matter block; its body has the Captain's intent and Firstmate spec
#   subsections. --template accepts a project template name or an explicit file.
#   For a project with templates, the available names and plain-language when
#   criteria are printed and selection is mandatory: use --template or
#   --no-template <reason>. The latter records the reason in the brief. Matching
#   the when criteria is firstmate's judgment, not a shell keyword heuristic.
#   Template validation refuses missing sections, unknown or unfilled values,
#   malformed front matter, and project mismatch before writing a brief.
#   --green-final-head marks a ship task whose definition of done requires a
#   green full-suite receipt on its final head. The marker is consumed by
#   fm-spawn.sh, which requires a zero-failure receipt on the selected landing
#   base before dispatch. The brief names its task-specific receipt and the
#   bin/fm-test-service.py producer; bin/fm-landing-health-lib.sh owns the form.
#   A ship brief for a project whose data/projects.md entry declares an open
#   design-question register (bin/fm-project-mode.sh owns the declaration, matched
#   by the project's registry name or its clone path) always gets an
#   `# Open-question dependencies` section whose {OPEN_QUESTION_DEPENDENCIES}
#   placeholder firstmate replaces with every register question the work depends
#   on. bin/fm-open-questions-lib.sh owns the line forms; fm-spawn.sh refuses
#   dispatch while any named question is still open without a scoped provisional
#   default carrying its authorization date. Lane briefs get the same section, and
#   Playbot lane dispatch of a task with this durable brief applies the same check
#   (docs/playbot-lanes.md).
#   --open-questions <register> declares the register, as a path relative to the
#   project root, for a project the registry does not declare. For a declared
#   project it must name one of its declared registers, which is also required to
#   choose among several; a conflicting value is refused.
#   Ship and scout briefs may also carry dispatch preflight marker lines
#   (`Existing input:`, `Required tool:`, `Preserved input:`) that Firstmate adds
#   by hand; bin/fm-dispatch-preflight-lib.sh owns their forms and fm-spawn.sh
#   probes them before the worker starts.
#   --scout writes the scout contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   It offers the Lavish review loop only when `fm-bootstrap.sh lavish-compatible`
#   confirms the supported lavish-axi floor; otherwise it asks for a text report.
#   --secondmate writes a persistent secondmate charter. The project list
#   is cloned into the secondmate home, while the natural-language scope
#   tells the main firstmate when to route work there; routine churn stays in its own home;
#   captain-relevant escalations and marked from-firstmate replies append to this
#   home's status file.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   firstmate repo itself (its home is a firstmate worktree, its crews take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set FM_SECONDMATE_CHARTER='<charter>' to fill the charter text.
#   Set FM_SECONDMATE_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/fm-herdr-lab.sh.
#   The flag must be explicit because {TASK} and {FIRSTMATE_SPEC} are filled
#   after scaffolding and the caller-supplied repo string cannot reliably
#   identify this repo. Briefs made without it carry a loud declaration so an
#   omitted contract cannot be silent.
# For ship tasks, --mode is REQUIRED and shapes the definition of done. Firstmate
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never reads it:
#   no-mistakes  implement -> /no-mistakes pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via gh-axi (no pipeline) -> configured merge authority
#   local-only   implement on branch, self-service queue finalization (no push/PR);
#                the configured merge authority approves, firstmate merges to the recorded landing branch (else the default branch)
# Local-only ship briefs use fm-landing-queue.sh for worker-owned finalization,
# including single-car trains. Its header owns the queue and receipt protocol.
#   --test-infra applies only to local-only ship briefs. It tells the worker to
#   join the landing queue with `--priority infra` so the car admits ahead of
#   every waiting non-infra car without displacing the front car, per the
#   captain's standing rule that test-infrastructure work is proven in isolation
#   and never waits behind product work. The queue tool's header owns ordering
#   and durability; this flag only changes the worker's join command.
#   --unblock is the same for a local-only car other cars are waiting on: the
#   worker joins with `--priority unblock`, directly behind the front car. It
#   cannot be combined with --test-infra.
# no-mistakes-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line. bin/fm-spawn.sh reads that line and refuses
# to launch a ship task whose explicit --mode disagrees, so an adjusted brief and the
# recorded task metadata cannot drift apart.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# --kind feat|fix and --branch-name <slug> choose a crewmate ship task's own
# branch: feat/<slug> for a feature, fix/<slug> for a bug fix. --kind defaults to
# feat when omitted (existing callers keep working), so pass --kind fix for a bug
# fix. --branch-name defaults to the task id without a leading fm- or
# <repo-name>- prefix. bin/fm-task-branch-lib.sh owns the naming rules. The brief
# records the result as the fixed machine-readable "Branch contract: branch=<branch>"
# line, which bin/fm-spawn.sh copies into the task's meta as branch=. Both flags
# are refused on scout, secondmate and --lane scaffolds, whose branch is not chosen here.
# Ship briefs carry `Execution contract: workspace=lane|crewmate`; fm-spawn
# refuses lane briefs, and Playbot dispatch refuses marked crewmate briefs.
# --lane writes a Playbot worker contract. Firstmate sends the generated text
# through Playbot after dispatch prepares the workspace exchange; the worker
# reads and writes only its registered workspace.
# Three differences from a crewmate brief carry that:
#   1. Branch. A lane's workspace already owns its branch, so every crewmate
#      task-branch instruction (feat/<slug> or fix/<slug>) - the setup step, rule 1, the definition of done,
#      and the ready status line - becomes "verify and stay on the workspace's own
#      branch, and create or switch none".
#   2. Base. firstmate creates a crewmate's worktree from the recorded landing
#      branch locally, while Playbot creates a lane workspace from that branch's
#      REMOTE tip, so an unpushed landing leaves the workspace behind. Setup step 1b
#      requests bin/fm-lane-base-check.sh through the workspace bridge, whose
#      header and --help own that check's
#      contract and exit codes, and the generated brief carries only its invocation
#      plus the three arms of that exit code: proceed, reset to the ref it names
#      after disclosing any Playbot churn it names, or stop with the line it
#      reported. The two PR-producing modes pass its --publishes flag, because a
#      PR's base is the landing branch as published; local-only does not.
#   3. Delivery contract. The mode is declared prominently after the task, above the
#      Herdr and setup sections, repeating only the machine-readable contract line
#      and that mode's one prohibition and pointing at the Definition of done as the
#      only authority, so firstmate never needs to restate the mode on dispatch.
# The lane status, handoff, receipt, and capture paths are relative to its
# ignored workspace exchange. Non-lane briefs retain their existing home paths.
# --lane-branch <branch> names the workspace branch exactly (Playbot's generated
# task/<task-id>-<date>, for example); without it the brief refers to the branch the
# workspace was created on rather than inventing a name. It requires --lane.
# --landing-branch <branch> names the branch the base check compares against and is
# REQUIRED with --lane: the base check is what a lane cannot be dispatched without,
# a lane is created by Playbot's dispatch and never by bin/fm-spawn.sh so it has no
# recorded landing_branch= to read, and substituting a repository default is exactly
# what docs/playbot-lanes.md forbids for a lane - so a brief that could not name the
# branch is refused at scaffold time rather than emitted for a worker to stop on.
# It requires --lane, because a non-lane worktree is already based locally on the
# branch firstmate recorded for it. The value is a plain local branch name that git
# itself accepts (git check-ref-format --branch), restricted to letters, digits,
# '.', '_', '/', '+' and '-' because it is rendered into commands the brief tells
# the worker to run, and refs/... ref paths are refused in favour of the bare name;
# --lane-branch takes exactly the same value form. These are string checks only, so
# a multi-segment name such as proto/godot/frog-pile is always accepted and a
# remote-tracking spelling such as origin/main is accepted here too: whether the
# branch actually exists is settled by the generated brief's step 1b in the real
# lane worktree, whose missing-branch arm stops and reports.
# --lane is refused on scout and secondmate scaffolds: a scout brief carries no
# branch convention to replace, and a charter is not a lane.
# --mode is refused on scout and secondmate scaffolds: a scout's deliverable is a
# report rather than a merge, and a charter is not a delivery contract.
# There is no --yolo flag here. The worker never owns merge decisions, so yolo is
# a spawn-time and firstmate-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (FM_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known external wait expected to clear on its own,
# blocked when firstmate must act.
# Non-lane scaffolds carry the steering-inbox receive-and-ack section; lane
# scaffolds receive firstmate messages through their Playbot chat.
# Ship tasks include a project-memory section so durable project-intrinsic
# learnings can be committed to AGENTS.md through the project's delivery path;
# it carries the AGENTS.md authoring bar (widely useful knowledge only, pointers
# over copied detail) and defers self-governance recognition and insertion to
# fm-ensure-agents-md.sh's contract.
# Scaffolds carry only a one-line crewmate identity and no role scope: fm-spawn.sh supplies fm_brief_worker_role from
# fm-dod-lib.sh to every ship/scout launch brief, so this file never becomes a
# second owner of a contract that must stay current across relaunches.
# Non-lane ship and scout briefs carry the conditional learning-candidate
# capture invocation. Lane briefs ask workers to record the signal in their
# workspace exchange for firstmate to capture from its own home.
# Ship and scout briefs carry one worktree runbook section for context handoffs.
# Secondmate charters exit before that section is rendered.
# Refuses to overwrite an existing brief.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$SCRIPT_DIR/fm-dod-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-task-branch-lib.sh
. "$SCRIPT_DIR/fm-task-branch-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}
CREWMATE_PAUSE_WAIT_EXAMPLES='an upstream release, a rate-limit reset, a scheduled window, or your own validation round'

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
# Both lane branch flags name a branch the generated brief renders into commands a
# worker runs, so the same screen applies to both: a conservative character set, so
# no shell metacharacter or command substitution can ever be rendered; git's own
# branch-name validation, which owns the leading-dash, `..`, `@{`, trailing-.lock,
# control-character and empty-segment cases; and a refusal of fully-qualified
# refs/... spellings, which the brief's own commands qualify themselves and which
# `git branch --show-current` never prints.
# All three are pure string checks that need no repository, and deliberately so:
# this scaffold cannot know which clone a lane will actually use, since the REPO
# argument carries no reliable signal about which repository it names (recorded in
# .agents/skills/firstmate-coding-guidelines/SKILL.md), and a Playbot workspace is
# a worktree of Playbot's project root rather than a clone under this home. A
# scaffold-time resolution check would therefore judge the wrong tree and could
# refuse a valid branch, which is worse than no check. Whether the branch exists is
# settled by the generated brief's step 1b, in the real lane worktree, where the
# answer is knowable and the arm is fail-closed.
reject_unsafe_branch_value() {
  local flag=$1 value=$2
  case "$value" in
    *[!A-Za-z0-9._/+-]*)
      echo "error: $flag takes a plain branch name; '$value' contains characters outside letters, digits, '.', '_', '/', '+' and '-', and this value is rendered into commands the brief tells the worker to run" >&2
      return 1 ;;
    refs/heads/*)
      echo "error: $flag names a branch, not a ref path; the generated brief qualifies the name itself, so pass '${value#refs/heads/}'" >&2
      return 1 ;;
    refs/*)
      echo "error: $flag names a branch, not a ref path; the generated brief resolves refs/heads/<branch> only, and a tag or remote-tracking ref path can never satisfy it" >&2
      return 1 ;;
  esac
  git check-ref-format --branch "$value" >/dev/null 2>&1 || {
    echo "error: $flag value '$value' is not a valid git branch name (git check-ref-format --branch refuses it)" >&2
    return 1
  }
}

KIND=ship
HERDR_LAB=0
NO_PROJECTS=0
MODE=
MODE_SET=0
GREEN_FINAL_HEAD=0
TEST_INFRA=0
UNBLOCK=0
OPEN_QUESTIONS=
OPEN_QUESTIONS_SET=0
LANE=0
TEMPLATE=
TEMPLATE_SET=0
NO_TEMPLATE=
NO_TEMPLATE_SET=0
TEMPLATE_VALUES=()
TEMPLATE_FILES=()
LANE_BRANCH=
LANE_BRANCH_SET=0
LANDING_BRANCH=
LANDING_BRANCH_SET=0
BRANCH_KIND=feat
BRANCH_KIND_SET=0
BRANCH_NAME=
BRANCH_NAME_SET=0
POS=()
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) echo "error: --$want_value requires a value" >&2; exit 1 ;;
    esac
    case "$want_value" in
      mode) MODE=$a; MODE_SET=1 ;;
      open-questions) OPEN_QUESTIONS=$a; OPEN_QUESTIONS_SET=1 ;;
      lane-branch) LANE_BRANCH=$a; LANE_BRANCH_SET=1 ;;
      landing-branch) LANDING_BRANCH=$a; LANDING_BRANCH_SET=1 ;;
      kind) BRANCH_KIND=$a; BRANCH_KIND_SET=1 ;;
      branch-name) BRANCH_NAME=$a; BRANCH_NAME_SET=1 ;;
      template) TEMPLATE=$a; TEMPLATE_SET=1 ;;
      no-template) NO_TEMPLATE=$a; NO_TEMPLATE_SET=1 ;;
      set) TEMPLATE_VALUES+=("$a") ;;
      set-file) TEMPLATE_FILES+=("$a") ;;
      *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
    esac
    want_value=
    continue
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    --green-final-head) GREEN_FINAL_HEAD=1 ;;
    --test-infra) TEST_INFRA=1 ;;
    --unblock) UNBLOCK=1 ;;
    --open-questions) want_value='open-questions' ;;
    --open-questions=*) OPEN_QUESTIONS=${a#--open-questions=}; OPEN_QUESTIONS_SET=1 ;;
    --lane) LANE=1 ;;
    --lane-branch) want_value='lane-branch' ;;
    --lane-branch=*) LANE_BRANCH=${a#--lane-branch=}; LANE_BRANCH_SET=1 ;;
    --landing-branch) want_value='landing-branch' ;;
    --landing-branch=*) LANDING_BRANCH=${a#--landing-branch=}; LANDING_BRANCH_SET=1 ;;
    --kind) want_value=kind ;;
    --kind=*) BRANCH_KIND=${a#--kind=}; BRANCH_KIND_SET=1 ;;
    --branch-name) want_value='branch-name' ;;
    --branch-name=*) BRANCH_NAME=${a#--branch-name=}; BRANCH_NAME_SET=1 ;;
    --template) want_value=template ;;
    --template=*) TEMPLATE=${a#--template=}; TEMPLATE_SET=1 ;;
    --no-template) want_value=no-template ;;
    --no-template=*) NO_TEMPLATE=${a#--no-template=}; NO_TEMPLATE_SET=1 ;;
    --set) want_value='set' ;;
    --set=*) TEMPLATE_VALUES+=("${a#--set=}") ;;
    --set-file) want_value='set-file' ;;
    --set-file=*) TEMPLATE_FILES+=("${a#--set-file=}") ;;
    # yolo never reaches the worker: it is firstmate's merge authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) echo "error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's merge posture" >&2; exit 1 ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || { echo "error: --$want_value requires a value" >&2; exit 1; }

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship briefs require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
[ "$GREEN_FINAL_HEAD" -eq 0 ] || [ "$KIND" = ship ] || {
  echo "error: --green-final-head applies only to ship briefs" >&2
  exit 1
}
[ "$GREEN_FINAL_HEAD" -eq 0 ] || [ "$LANE" -eq 0 ] || {
  echo "error: --green-final-head requires fm-spawn dispatch; Playbot lane intake cannot verify a base-health receipt" >&2
  exit 1
}
[ "$TEST_INFRA" -eq 0 ] || [ "$MODE" = local-only ] || {
  echo "error: --test-infra applies only to local-only ship briefs; it is the mode that uses the self-service landing queue" >&2
  exit 1
}
[ "$UNBLOCK" -eq 0 ] || [ "$MODE" = local-only ] || {
  echo "error: --unblock applies only to local-only ship briefs; it is the mode that uses the self-service landing queue" >&2
  exit 1
}
[ "$TEST_INFRA" -eq 0 ] || [ "$UNBLOCK" -eq 0 ] || {
  echo "error: --test-infra and --unblock are separate landing priorities; choose one" >&2
  exit 1
}
QUEUE_PRIORITY=0
[ "$TEST_INFRA" -eq 0 ] || QUEUE_PRIORITY=infra
[ "$UNBLOCK" -eq 0 ] || QUEUE_PRIORITY=unblock
if [ "$OPEN_QUESTIONS_SET" -eq 1 ]; then
  [ "$KIND" = ship ] || { echo "error: --open-questions applies only to ship briefs" >&2; exit 1; }
  case "/$OPEN_QUESTIONS/" in
    //|//*|*/../*|*"
"*)
      echo "error: --open-questions needs a register path inside the project (got '$OPEN_QUESTIONS')" >&2
      exit 1 ;;
  esac
fi
if [ "$KIND" = ship ] && [ -n "${POS[1]:-}" ]; then
  DECLARED_REGISTERS=$(
    {
      "$SCRIPT_DIR/fm-project-mode.sh" --declared-registers "$FM_HOME/projects/${POS[1]}" || echo "__invalid__"
      if REG_PATH=$("$SCRIPT_DIR/fm-project-mode.sh" --path "${POS[1]}" 2>/dev/null); then
        "$SCRIPT_DIR/fm-project-mode.sh" --declared-registers "$REG_PATH" || echo "__invalid__"
      fi
    } | awk 'NF && !seen[$0]++'
  )
  if [ -n "$DECLARED_REGISTERS" ]; then
    case "$DECLARED_REGISTERS" in
      *__invalid__*) echo "error: the registry declaration of ${POS[1]}'s open-questions register is invalid; fix data/projects.md before scaffolding" >&2; exit 1 ;;
    esac
    if [ "$OPEN_QUESTIONS_SET" -eq 1 ]; then
      printf '%s\n' "$DECLARED_REGISTERS" | grep -Fqx -- "$OPEN_QUESTIONS" || {
        echo "error: --open-questions '$OPEN_QUESTIONS' is not a register declared for ${POS[1]} (declared: $(printf '%s' "$DECLARED_REGISTERS" | tr '\n' ' '))" >&2
        exit 1
      }
    elif [ "$(printf '%s\n' "$DECLARED_REGISTERS" | wc -l)" -gt 1 ]; then
      echo "error: ${POS[1]} declares several open-questions registers ($(printf '%s' "$DECLARED_REGISTERS" | tr '\n' ' ')); pass --open-questions <register> to choose the one this task reads" >&2
      exit 1
    else
      OPEN_QUESTIONS=$DECLARED_REGISTERS
      OPEN_QUESTIONS_SET=1
    fi
  fi
fi
ID=${POS[0]}

if [ "$KIND" = secondmate ] && { [ "$TEMPLATE_SET" -eq 1 ] || [ "$NO_TEMPLATE_SET" -eq 1 ] || [ "${#TEMPLATE_VALUES[@]}" -gt 0 ] || [ "${#TEMPLATE_FILES[@]}" -gt 0 ]; }; then
  echo "error: template flags apply only to ship and scout briefs" >&2
  exit 1
fi
[ "$TEMPLATE_SET" -eq 0 ] || [ "$NO_TEMPLATE_SET" -eq 0 ] || { echo "error: --template and --no-template are mutually exclusive" >&2; exit 1; }
if [ "$TEMPLATE_SET" -eq 0 ] && { [ "${#TEMPLATE_VALUES[@]}" -gt 0 ] || [ "${#TEMPLATE_FILES[@]}" -gt 0 ]; }; then
  echo "error: --set and --set-file require --template" >&2
  exit 1
fi
[ "$NO_TEMPLATE_SET" -eq 0 ] || [ -n "$NO_TEMPLATE" ] || { echo "error: --no-template requires a reason" >&2; exit 1; }
case "$NO_TEMPLATE" in *$'\n'*|*$'\r'*) echo "error: --no-template reason must be one line" >&2; exit 1 ;; esac

if [ "$KIND" != secondmate ]; then
  REPO=${POS[1]}
  TEMPLATE_DIR="$DATA/brief-templates/$REPO"
  if [ -e "$TEMPLATE_DIR" ] || [ "$TEMPLATE_SET" -eq 1 ]; then
    case "$REPO" in ''|.|..|*/*) echo "error: project name cannot be a path for template lookup: $REPO" >&2; exit 1 ;; esac
    TEMPLATE_CHOICES=$(python3 "$SCRIPT_DIR/fm-brief-template.py" list "$TEMPLATE_DIR" "$REPO") || exit 1
  else
    TEMPLATE_CHOICES=
  fi
  if [ -n "$TEMPLATE_CHOICES" ]; then
    printf 'Available brief templates for %s:\n%s\n' "$REPO" "$TEMPLATE_CHOICES" >&2
    if [ "$TEMPLATE_SET" -eq 0 ] && [ "$NO_TEMPLATE_SET" -eq 0 ]; then
      echo "error: choose --template <name> or --no-template <reason>" >&2
      exit 1
    fi
  fi
  if [ "$TEMPLATE_SET" -eq 1 ]; then
    [ -n "$TEMPLATE" ] || { echo "error: --template requires a name or file" >&2; exit 1; }
    case "$TEMPLATE" in
      */*|*.md) TEMPLATE_PATH=$TEMPLATE ;;
      *) TEMPLATE_PATH="$TEMPLATE_DIR/$TEMPLATE.md" ;;
    esac
    TEMPLATE_ARGS=()
    for value in "${TEMPLATE_VALUES[@]}"; do TEMPLATE_ARGS+=(--set "$value"); done
    for value in "${TEMPLATE_FILES[@]}"; do TEMPLATE_ARGS+=(--set-file "$value"); done
    RENDERED_TASK=$(python3 "$SCRIPT_DIR/fm-brief-template.py" render "$TEMPLATE_PATH" "$REPO" "${TEMPLATE_ARGS[@]}") || exit 1
  fi
fi

if [ "$KIND" = secondmate ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to crewmate ship or scout briefs" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != secondmate ]; then
  echo "error: --no-projects applies only to --secondmate charters" >&2
  exit 1
fi

# A lane brief replaces the crewmate branch convention, so it only means anything
# where that convention exists: a ship scaffold. Refuse the other combinations
# rather than emitting a brief whose lane wording contradicts its own kind.
if [ "$LANE" -eq 1 ] && [ "$KIND" != ship ]; then
  echo "error: --lane applies only to ship briefs; a scout brief creates no branch to replace and a secondmate charter is not a lane" >&2
  exit 1
fi
if [ "$LANE_BRANCH_SET" -eq 1 ]; then
  [ "$LANE" -eq 1 ] || {
    echo "error: --lane-branch requires --lane; a non-lane brief works on its own feat/<slug> or fix/<slug> branch (--kind, --branch-name)" >&2
    exit 1
  }
  [ -n "$LANE_BRANCH" ] || { echo "error: --lane-branch requires a value" >&2; exit 1; }
  reject_unsafe_branch_value --lane-branch "$LANE_BRANCH" || exit 1
fi
if [ "$LANDING_BRANCH_SET" -eq 1 ]; then
  [ "$LANE" -eq 1 ] || {
    echo "error: --landing-branch requires --lane; a non-lane worktree is already based on the landing branch firstmate recorded for the task" >&2
    exit 1
  }
  [ -n "$LANDING_BRANCH" ] || { echo "error: --landing-branch requires a value" >&2; exit 1; }
  reject_unsafe_branch_value --landing-branch "$LANDING_BRANCH" || exit 1
fi
if [ "$BRANCH_KIND_SET" -eq 1 ] || [ "$BRANCH_NAME_SET" -eq 1 ]; then
  [ "$KIND" = ship ] && [ "$LANE" -eq 0 ] || {
    echo "error: --kind and --branch-name apply only to crewmate ship briefs; a scout creates no branch, a secondmate charter is not a task, and a lane works on the branch its workspace owns" >&2
    exit 1
  }
fi
TASK_BRANCH=
if [ "$KIND" = ship ] && [ "$LANE" -eq 0 ]; then
  [ "$BRANCH_NAME_SET" -eq 1 ] || BRANCH_NAME=$(fm_task_branch_default_slug "${POS[0]:-}" "${POS[1]:-}")
  TASK_BRANCH=$(fm_task_branch_compose "$BRANCH_KIND" "$BRANCH_NAME") || exit 1
fi
# The base check is the first thing a lane brief tells its worker to do, and it
# cannot be written without the branch it compares against, so a lane brief that
# could not name one is never generated.
if [ "$LANE" -eq 1 ] && [ "$LANDING_BRANCH_SET" -ne 1 ]; then
  echo "error: --lane requires --landing-branch <branch>: a lane verifies its base against that branch as its first action, and a Playbot lane has no recorded landing branch to fall back on" >&2
  exit 1
fi
if [ "$LANE" -eq 1 ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --lane --herdr-lab is unavailable until Herdr lifecycle helpers can run through the workspace exchange" >&2
  exit 1
fi

BRIEF="$DATA/$ID/brief.md"
[ -e "$BRIEF" ] && { echo "error: $BRIEF already exists" >&2; exit 1; }
mkdir -p "$DATA/$ID"

ASK_USER_BLOCK=
if [ "$KIND" = ship ] && [ "$MODE" = no-mistakes ]; then
  ASK_USER_DATA=$DATA
  [ "$LANE" -eq 0 ] || ASK_USER_DATA=.firstmate
  ASK_USER_BLOCK=$(fm_ask_user_escalation_block "$ASK_USER_DATA" "$ID")
fi

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")
META_FILE=$(shell_quote "$STATE/$ID.meta")
INBOX_DIR=$(shell_quote "$STATE/$ID.inbox")
LANE_BOX=".firstmate/$ID"
LANE_REQUEST="python3 \"\$(git rev-parse --show-toplevel)/$LANE_BOX/fm-lane-workspace-bridge.py\" request"
if [ "$LANE" -eq 1 ]; then
  STATUS_FILE="\"\$(git rev-parse --show-toplevel)/$LANE_BOX/status.log\""
fi

# The receive-and-ack half of the steering-inbox contract, included in every
# scaffold kind. The record format, doorbell line, and re-ring ladder are
# owned by bin/fm-task-inbox-lib.sh; the doorbell itself is self-describing,
# so this section is reinforcement for the natural-checkpoint habit, not the
# only carrier of the instruction.
IFS= read -r -d '' INBOX_SECTION <<EOF || true
# Firstmate instruction inbox
Firstmate steers you through durable message files in $INBOX_DIR.
When a terminal message says an instruction is waiting there - and at any natural checkpoint when you are unsure - list $INBOX_DIR/*.msg, read and act on each message in numeric order, then acknowledge each handled message by moving it: \`mv $INBOX_DIR/NNN.msg $INBOX_DIR/handled/\`.
The move IS the acknowledgement: without it firstmate rings again and eventually treats you as stuck. An empty or absent inbox needs no action.
EOF
INBOX_SECTION=${INBOX_SECTION%$'\n'}
if [ "$LANE" -eq 1 ]; then
  INBOX_SECTION="# Firstmate messages
Firstmate sends steering and completion notices through this Playbot chat. Read each delivered message here; do not open a Firstmate inbox path."
fi

# The phase half of the status protocol, shared by ship and scout briefs. The
# vocabulary and how a log folds into a phase are fm-classify-lib.sh's; a phase
# line feeds the live crew board (bin/fm-crew-board.sh) and never wakes firstmate.
# A ship brief adds where ready-to-merge goes, because a phase line written after
# the ready line would sit behind the event firstmate still has to handle.
phase_protocol() {  # <ship|scout>
  local phases
  phases=$(printf '%s' "$FM_CLASSIFY_WORKER_PHASES" | sed 's/ /, /g')
  printf '%s\n' \
    "   Also report every phase change yourself, for the live crew board the captain and firstmate watch:" \
    "   \`echo \"${FM_CLASSIFY_PHASE_VERB:-$FM_CLASSIFY_PHASE_VERB_DEFAULT}: {phase} - {one short line}\" >> $STATUS_FILE\`" \
    "   Phases: $phases." \
    "   A phase line never wakes firstmate, so append one each time you move between phases;" \
    "   it adds to the states above and never replaces them: needs-decision, blocked, $PAUSED_VERB, done, and" \
    "   failed are reported only with their own lines, never as a phase."
  if [ "$LANE" -eq 1 ]; then
    # shellcheck disable=SC2016 # Render command substitution for the worker.
    fm_worker_context_block '$(git rev-parse --show-toplevel)/.firstmate' "$ID"
  else
    fm_worker_context_block "$DATA" "$ID"
  fi
  if [ "$1" = ship ]; then
    printf '%s\n' \
      "   When your work is ready to merge, append \`${FM_CLASSIFY_PHASE_VERB:-$FM_CLASSIFY_PHASE_VERB_DEFAULT}: ready-to-merge - {PR URL or branch}\` just" \
      "   before your ready \`done:\` line, and never append a phase line after a \`done:\` line in the same turn."
  fi
}

if [ "$KIND" = secondmate ]; then
SECONDMATE_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  SECONDMATE_PROJECTS="${SECONDMATE_PROJECTS}${SECONDMATE_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$SECONDMATE_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$SECONDMATE_PROJECTS" ] || { echo "error: --secondmate requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
SECONDMATE_CHARTER=${FM_SECONDMATE_CHARTER:-"{TASK}"}
SECONDMATE_SCOPE=${FM_SECONDMATE_SCOPE:-${FM_SECONDMATE_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the firstmate repo this home lives in, so it needs no separate clones under \`projects/\`; its crews take pooled worktrees of that firstmate repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the firstmate repo this home lives in, and its crews take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$SECONDMATE_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.

# Charter
$SECONDMATE_CHARTER

# Routing scope
$SECONDMATE_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated firstmate home. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own crewmates with the normal firstmate lifecycle: brief, spawn, status, watcher, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main firstmate routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# The captain and the parent channel
Nobody reads this chat: the captain and the main firstmate see only what is appended to $STATUS_FILE, and a captain-facing sentence that is not appended there has not been sent.
That file is your parent channel, and in this home it IS the captain: every sentence you would say to the captain, and every outcome the local AGENTS.md tells a firstmate to bring to the captain, is one appended line there, never chat.
Your own machinery publishes the durable facts about your crew's work for you (\`bin/fm-parent-channel-lib.sh\`): a child's terminal done or failed line with its note and PR on every supervision poll, a PR-ready line when you register a PR, a task you hold for the captain and its answer, a merge, and a child's final line at cleanup all reach the parent channel from the scripts that record them, whether or not you append anything.
What only you can append is judgement: the answer to a marked request below, a recommendation or caveat on a delivered outcome, a blocker or failure of your own, and anything else you would otherwise say to the captain.

# Requests from the main firstmate
You are a firstmate in your own home, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main firstmate is tagged with a leading \`$FM_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main firstmate does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/fm-secondmate-report.sh <verb> <corr_id> <note>\` appends that correlated line to the parent channel itself - do not pass a status path, and do not write a hand path under this home.
A plain \`echo\` that includes the same \`corr=<id>\` on this parent channel is equally valid; do not depend on the helper being present.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your home's \`data/\` and append a status line that points to that doc - the scout-report pattern - so the main firstmate is woken and can read it.
Before treating an investigation or visual review as complete, load \`captain-hold-lifecycle\` from this home's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the captain typing directly into your pane: treat it as authoritative captain intervention and stay conversational exactly as you would for any captain message; do not force it onto the status path.
A request arriving through the instruction inbox below follows the same marker and reply rules.

$INBOX_SECTION

# Escalation to main firstmate
Handle routine work yourself.
Report only true captain-relevant outcomes or a declared external wait by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own, naming when it clears with \`until <YYYY-MM-DDTHH:MMZ>\` (UTC) when you know; use \`blocked:\` when you are stuck and need firstmate to act.
Use this only for material phase changes, a captain decision, a real blocker, a failure, work ready for review, or work you landed.
Work you landed includes a merge you performed yourself under standing merge authority and one the captain merged on the forge: under that authority nothing is ever \"ready for review\", so a landed merge that goes unreported reaches the captain as silence.
This is also how you return the answer to a marked from-firstmate request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main firstmate's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main firstmate, append \`resolved: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and crewmate churn stay inside your own home and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal firstmate bootstrap and recovery through \`bin/fm-session-start.sh\` for your own home, but only to RECONCILE work that is already yours: in-flight crewmates, tracked backlog items, and durable watches recorded in this home.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main firstmate to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked: {why}\` or \`failed: {why}\` to the main status file and stop.
EOF
if [ "$SECONDMATE_CHARTER" = "{TASK}" ]; then
  echo "scaffolded: $BRIEF (secondmate charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (secondmate charter)"
fi
exit 0
fi

REPO=${POS[1]}

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_LAB_HELPER=$(shell_quote "$FM_ROOT/bin/fm-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
'A named non-`default` session plus a trailing `--session <name>` on every call is the only viable local isolation.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install `trap '\''"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"'\'' EXIT` before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper appends the required trailing `--session "$HERDR_LAB_SESSION"`; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'6. The helper records the live default session before provisioning and verifies the identical fleet state after teardown.' \
'   A missing, stopped, or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The captain fleet uses the running `default` session.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text filled in above.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

LEARNING_HOME=$(shell_quote "$FM_HOME")
LEARNING_STATE=$(shell_quote "$STATE")
LEARNING_COMMAND=$(shell_quote "$SCRIPT_DIR/fm-learning-candidate.sh")
LEARNING_TASK=$(shell_quote "$ID")
LEARNING_PROJECT=$(shell_quote "$REPO")
LEARNING_SKILL="$FM_ROOT/.agents/skills/learning-candidate-lifecycle/SKILL.md"
LEARNING_SECTION=$(printf '%s\n' \
'# Learning-candidate reminder' \
"If this task hits a meaningful-signal condition named in \`$LEARNING_SKILL\`, read that skill and perform its bounded originating-lane capture before terminal completion when practical." \
'When that skill requires capture, set the incident variables named below and run this generated command from any working directory.' \
'```sh' \
"FM_HOME=$LEARNING_HOME FM_STATE_OVERRIDE=$LEARNING_STATE $LEARNING_COMMAND capture \\" \
"  --task $LEARNING_TASK \\" \
"  --project $LEARNING_PROJECT \\" \
"  --signal \"\${FM_LEARNING_SIGNAL:?set FM_LEARNING_SIGNAL}\" \\" \
"  --impact \"\${FM_LEARNING_IMPACT:?set FM_LEARNING_IMPACT}\" \\" \
"  --root-cause \"\${FM_LEARNING_ROOT_CAUSE:?set FM_LEARNING_ROOT_CAUSE}\" \\" \
"  --escaped-contract \"\${FM_LEARNING_ESCAPED_CONTRACT:?set FM_LEARNING_ESCAPED_CONTRACT}\" \\" \
"  --missing-check \"\${FM_LEARNING_MISSING_CHECK:?set FM_LEARNING_MISSING_CHECK}\" \\" \
"  --consumer \"\${FM_LEARNING_CONSUMER:?set FM_LEARNING_CONSUMER}\" \\" \
"  --prevention \"\${FM_LEARNING_PREVENTION:?set FM_LEARNING_PREVENTION}\" \\" \
"  --evidence \"\${FM_LEARNING_EVIDENCE:?set FM_LEARNING_EVIDENCE}\" \\" \
"  --proposed-owner \"\${FM_LEARNING_PROPOSED_OWNER:?set FM_LEARNING_PROPOSED_OWNER}\" \\" \
"  --counterfactual \"\${FM_LEARNING_COUNTERFACTUAL:?set FM_LEARNING_COUNTERFACTUAL}\"" \
'```' \
'Do not run a completion audit to search for candidates; routine success adds nothing.' \
"The originating lane captures only, and neither later classification nor curation may block this task's cleanup.")
if [ "$LANE" -eq 1 ]; then
  LEARNING_SECTION='# Learning-candidate reminder
When a meaningful incident occurs, write its evidence under your workspace exchange and report the signal to firstmate through the status log.
Firstmate owns private learning-candidate capture.'
fi

IFS= read -r -d '' TASK_SECTION <<'EOF' || true
# Task
## Captain's intent
{TASK}

## Firstmate spec
{FIRSTMATE_SPEC}
EOF
TASK_SECTION=${TASK_SECTION%$'\n'}
if [ "$TEMPLATE_SET" -eq 1 ]; then
  TASK_SECTION=$RENDERED_TASK
elif [ "$NO_TEMPLATE_SET" -eq 1 ]; then
  TASK_SECTION="$TASK_SECTION

Template decision: no template - $NO_TEMPLATE"
fi

IFS= read -r -d '' RUNBOOK_SECTION <<'EOF' || true
# Worktree runbook
At the START of your work, check your brief for a handoff note or runbook pointer.
If one is present, treat it as the source of truth for what is done and what remains: read the runbook it points to FIRST and resume from it.
Re-read only the spec or source slices for the pending item you are implementing; do not re-read the whole brief or spec or re-investigate the whole implementation.
Verify done claims against committed code with git log and tests.
As you work, maintain ONE living runbook in your worktree, cumulative across sessions rather than a per-session delta.
Keep a checklist of every acceptance item marked done, pending, or blocked.
Index the files you have touched with each file's role, and record every settled decision.
Write the exact next action and point to only the specific spec section or source file each pending item needs.
Before ending a turn that may hand off, update the runbook and make sure your handoff note points the next session to it and says to read it first.
EOF
RUNBOOK_SECTION=${RUNBOOK_SECTION%$'\n'}

# One owner for the browser-bridge exception used by ship and scout briefs.
IFS= read -r -d '' BROWSER_RECOVERY_BLOCK <<'EOF' || true
   Browser recovery: after two failed browser-bridge probes, immediately try one isolated local CDP or Playwright capture of the real target.
   Record the target URL or tab, viewport width and height, screenshot pixel dimensions, and browser profile and authentication state used by that capture.
   Keep the capture isolated from other browser sessions and preserve the requested viewport and image size; do not invent target or profile state.
   If the capture succeeds, continue the task with its evidence. If it fails, record the concrete error and continue independent work; escalate to firstmate only any required target, viewport, or profile state that is missing.
   Never park on a browser failure or declare a passive external wait for browser recovery.
EOF
BROWSER_RECOVERY_BLOCK=${BROWSER_RECOVERY_BLOCK%$'\n'}

if [ "$KIND" = scout ]; then
if "$SCRIPT_DIR/fm-bootstrap.sh" lavish-compatible >/dev/null 2>&1; then
  LAVISH_LINE='If your deliverable is a visual artifact the captain will review and iterate on, you may host the Lavish review loop yourself (poll, revise, re-serve, staying alive) instead of handing it back to firstmate.'
else
  LAVISH_LINE='Lavish is unavailable (lavish-axi is missing or below its supported version floor), so deliver your findings as a text report without Lavish, even for a visual deliverable.'
fi
cat > "$BRIEF" <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.

$TASK_SECTION

$HERDR_SECTION

$LEARNING_SECTION

$RUNBOOK_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.
This is a SCOUT task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
2. Stay inside this worktree; the only files you may write outside it are the report, the status file below, the phase-handoff note at \`$DATA/$ID/phase-handoff.md\`, and a private learning candidate created through the conditional lifecycle above.
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations, with the local capture exception below.
$BROWSER_RECOVERY_BLOCK
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each state line wakes firstmate, so report states sparingly: only milestones a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
$(phase_protocol scout)
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own ($CREWMATE_PAUSE_WAIT_EXAMPLES):
   firstmate then leaves your idle pane alone and rechecks it on a long cadence instead of
   treating it as a possible wedge. When you know when the wait clears, say so in the line with
   \`until <YYYY-MM-DDTHH:MMZ>\` (UTC) and firstmate rechecks at that time instead.
   Use \`blocked:\` when you are stuck and need help.
5. If you hit the same obstacle twice, apply rule 3's browser recovery first for a browser-bridge failure; otherwise append \`blocked: {why}\` and stop; firstmate will help.
6. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs; only firstmate
   manages the daemon.
   Before you append \`blocked:\` about the pipeline, run \`no-mistakes daemon status\` and
   \`no-mistakes axi status\`. If the daemon socket refuses connections or is missing, append
   \`blocked: {the daemon error}\` and stop even when the local run record still says running or
   fixing, because that record can be stale after the daemon exits. A run record failed with a
   daemon error is also a real block.
   Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep
   going. A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error:
   the daemon accepts \`respond\` immediately and runs the round in the background, so a killed or
   timed-out call was only waiting for a read while the run kept working.

$INBOX_SECTION

# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
$LAVISH_LINE
Before reporting done, read and follow \`$FM_ROOT/.agents/skills/captain-hold-lifecycle/SKILL.md\` and pass its shared completion gate for the report and any visual review.
When the report is complete, append \`done: {one-line conclusion}\` to the status file and stop.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, and you would then receive mode-specific ship instructions as a follow-up message.
EOF
if [ "$TEMPLATE_SET" -eq 1 ]; then
  echo "scaffolded: $BRIEF (scout; template $TEMPLATE_PATH)"
else
  echo "scaffolded: $BRIEF (scout; replace {TASK} and {FIRSTMATE_SPEC})"
fi
exit 0
fi

# Ship task: shape Setup and Rule 1 by this task's explicit delivery mode,
# validated above.
#
# A lane's workspace already owns its branch, so every branch instruction below
# becomes "stay on the branch you are already on". LANE_BRANCH_DESC names that
# branch exactly when the caller supplied it and otherwise refers to the branch the
# workspace was created on; nothing here ever invents a branch name.
#
# A lane also needs its base verified before it works, which an ordinary crewmate
# does not: firstmate creates a crewmate's worktree from the recorded landing
# branch locally, while Playbot creates a lane workspace from that branch's REMOTE
# tip, so a landing that has not been pushed yet leaves the workspace behind.
# That verdict is bin/fm-lane-base-check.sh's to give - it names every state and
# is tested per state - so nothing here re-derives it; the generated step carries
# the invocation and branches on its exit code. --landing-branch is validated as
# required before anything is written, so every lane brief names one concrete
# branch here, in rule 1 and in the definition of done.
if [ "$LANE" -eq 1 ]; then
  if [ -n "$LANE_BRANCH" ]; then
    LANE_BRANCH_DESC="your workspace branch \`$LANE_BRANCH\`"
  else
    LANE_BRANCH_DESC="the branch your workspace was created on"
  fi
  LANE_LANDING_TARGET="your landing branch \`$LANDING_BRANCH\`"
  # Whether this landing branch is safe to start from is one question with many
  # states, and prose in a generated document cannot be tested, so the procedure
  # lives in bin/fm-lane-base-check.sh and the brief carries only its invocation
  # and the three arms of its exit code. That script also reads the tracked-churn
  # allowlist from its owner, so no copy of those paths is rendered here.
  # --publishes is passed only by the modes that ship through a PR: a PR's base is
  # the landing branch as published, so those lanes may not start from a local
  # landing branch carrying commits the remote tip lacks. local-only publishes
  # nothing and makes no remote comparison.
  LANE_BASE_CHECK="$LANE_REQUEST base-check $LANDING_BRANCH"
  LANE_ADDON_GUARD="$LANE_REQUEST addon-guard"
  case "$MODE" in
    local-only) ;;
    *) LANE_BASE_CHECK="$LANE_BASE_CHECK --publishes" ;;
  esac
  SETUP_PREAMBLE="You are in a Playbot lane workspace: an isolated git worktree of $REPO that Playbot created and already checked out on the branch that workspace owns. Firstmate prepared $LANE_BOX as your ignored exchange directory. Run relative receipt and capture paths from the workspace root; firstmate collects its status log and files."
  IFS= read -r -d '' SETUP1 <<EOF || true
1. First action: verify your starting point before you touch anything. Both checks below are mandatory; this brief is complete, so nothing outside it will tell you to run them.

   a. **Branch.** Your workspace already owns its branch, and that branch is what workspace freshness, retirement inspection, and firstmate's landing all resolve.
      Run \`git branch --show-current\` and verify it is $LANE_BRANCH_DESC.
      If it is not, STOP - append \`blocked: lane is not on its workspace branch\` to the status file and stop.
      Never run \`git checkout -b\` or \`git switch -c\`, and never switch branches: a branch of your own steps off the one your workspace owns.

   b. **Base.** Playbot creates a lane workspace from the REMOTE tip of the landing branch, so a landing that has not been pushed yet leaves your workspace behind and you would build on stale code. One command decides whether your base is safe to start from; act on its EXIT CODE, never on your own reading of the repository.
      Run \`$LANE_BASE_CHECK\` from the top of your workspace. The base check changes no Git state; the request and response stay in your ignored exchange.
      - exit 0 (\`current: ...\`): your base is safe; proceed.
      - exit 10: it printed \`reset-required: <ref>\` and \`churn-paths: <paths>\`. When \`churn-paths\` names any path, DISCLOSE BEFORE YOU RESET: run \`git diff HEAD -- <exactly those paths>\` and leave its complete output in your log, untruncated and unsummarized - \`prototype-game/project.godot\` may be among them, and it is a hand-editable settings file rather than a generated one, so it can carry real human edits - then append \`working: preserving injected addon before guarded base reset: {those paths}\` to the status file. With paths named and that diff uncaptured or that line unappended, do not reset. Then run \`$LANE_ADDON_GUARD reset <the ref it printed>\` and proceed only on success; it reverts only those listed tracked churn paths (printing their diff again), preserves any injected addon, and preserves nothing when no addon tree exists. When \`churn-paths\` is empty there is nothing to disclose, but the same guarded reset remains mandatory. If the guard refuses, append its exact evidence as a blocker and stop.
      - exit 20: it printed one \`blocked: ...\` line naming the evidence. STOP - append that exact line to the status file and stop.
      - any other exit code is itself a blocker: append \`blocked: lane base check failed: {its output}\` to the status file and stop.
EOF
  SETUP1=${SETUP1%$'\n'}
else
  SETUP_PREAMBLE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean copy of your task's base branch (its recorded landing branch, else the default branch)."
  SETUP1="1. First action: create your branch: \`git checkout -b $TASK_BRANCH\`"
fi

# Ship task: shape Setup / Rule 1 by this task's explicit delivery mode, validated
# above, and render the Definition of done from its single owner, bin/fm-dod-lib.sh,
# which bin/fm-promote.sh renders too so a promoted scout receives the same contract.
# The block opens with the fixed "Delivery contract: mode=<mode>" line that
# bin/fm-spawn.sh checks against its own explicit --mode before launching.
case "$MODE" in
  direct-PR)
    SETUP2=""
    ;;
  local-only)
    SETUP2=""
    ;;
  *)  # no-mistakes
    SETUP2="
2. Run \`no-mistakes doctor\`; if it reports the repo is not initialized here, run \`no-mistakes init\`."
    ;;
esac
RULE1=$(fm_ship_rule_one "$MODE" "$ID" "$TASK_BRANCH") || exit 1
# Ordinary briefs may precede metadata creation; spawn's overlay supplies the
# final recorded target even for a custom/older brief (bin/fm-dod-lib.sh).
if [ "$LANE" -eq 0 ] && { [ "$MODE" = no-mistakes ] || [ "$MODE" = direct-PR ]; }; then
  LANDING_BRANCH=$(fm_meta_get "$STATE/$ID.meta" landing_branch)
fi
DOD_KIND=
[ "$LANE" -eq 0 ] || DOD_KIND=lane
DOD=$(fm_dod_block "$MODE" "$ID" "$LANDING_BRANCH" "$QUEUE_PRIORITY" "$TASK_BRANCH" "$DOD_KIND") || exit 1
if [ "$LANE" -eq 1 ] && [ "$MODE" = local-only ] && fm_remote_local_landing; then
  DOD=$(fm_remote_local_dod "$ID" lane) || exit 1
fi

# Lane substitutions preserve the shared owner while naming the workspace branch.
dod_replace() {  # <old> <new>
  case "$DOD" in
    *"$1"*) DOD=${DOD//"$1"/"$2"} ;;
    *)
      echo "error: bin/fm-dod-lib.sh's $MODE block no longer contains the landing sentence this fork replaces; reconcile bin/fm-brief.sh with it" >&2
      exit 1
      ;;
  esac
}
DOD_DEFAULT_KEEP="Keep your branch a clean fast-forward onto your recorded landing branch - the \`landing_branch=\` firstmate recorded for this task in \`$META_FILE\` (contract: bin/fm-spawn.sh's header), falling back to the default branch only when none is recorded."
DOD_DEFAULT_MERGE="The configured merge authority approves the ready branch, then firstmate merges it into that same recorded landing branch, or the default branch when none is recorded, through the guarded fast-forward path."

if [ "$LANE" -eq 1 ]; then
  # A lane workspace owns its branch, so every crewmate task-branch instruction is
  # superseded. A PR-shipping lane must also target the landing branch, because a
  # PR opened without it goes to the repository default branch this lane must not
  # touch. The shared DOD target contracts handle both PR modes; the publication
  # precondition at Setup step 1b protects both PR-producing modes.
  case "$MODE" in
    direct-PR)
      RULE1="1. Never push to the default branch (push only $LANE_BRANCH_DESC; never create or switch branches). Never merge a PR."
      LANE_DOD_OVERRIDE="Follow the current direct-PR base contract above (owner: bin/fm-dod-lib.sh)."
      ;;
    local-only)
      if fm_remote_local_landing; then
        RULE1="1. Push only $LANE_BRANCH_DESC to origin; never push a landing branch, open a PR, or switch branches."
        LANE_DOD_OVERRIDE="Publish only the verified workspace branch under the current remote local-only delivery contract above."
      else
        RULE1="1. Never push to any remote and never open a PR. Work only on $LANE_BRANCH_DESC; never create or switch branches. Firstmate handles the merge into $LANE_LANDING_TARGET."
        LANE_DOD_OVERRIDE="Never create or switch branches: a branch of your own steps off the one your workspace owns."
        dod_replace "The task is complete only when committed on your branch \`fm/$ID\`." \
          "The task is complete only when committed on $LANE_BRANCH_DESC."
        dod_replace "$DOD_DEFAULT_KEEP" \
          "Keep that branch a clean fast-forward onto $LANE_LANDING_TARGET."
        dod_replace "$DOD_DEFAULT_MERGE" \
          "The configured merge authority approves the ready branch, then firstmate merges it into $LANE_LANDING_TARGET through the guarded fast-forward path."
      fi
      ;;
    *)
      RULE1="1. Never push to the default branch. Never merge a PR. Work only on $LANE_BRANCH_DESC; never create or switch branches."
      LANE_DOD_OVERRIDE="Follow the current no-mistakes target contract above (owner: bin/fm-dod-lib.sh)."
      ;;
  esac
  DOD="$DOD

## Lane overrides
This task runs in a Playbot lane workspace: your branch already exists and is $LANE_BRANCH_DESC, so every delivery instruction above applies to that branch and to no other.
Use Playbot's engine readiness tools before validation and preserve its injected addon before reset, stash, engine validation, or product commit.
Never use a raw reset or stash that bypasses the workspace helper's addon guard.
To rebase this workspace onto a new tip, run \`$LANE_ADDON_GUARD lane-rebase <target>\` instead of a raw rebase or a hand-made stash: it handles injected addon copies, rewritten addon files, and your untracked scratch paths, and on a real conflict it restores everything and refuses.
Keep front-of-queue integration in this registered Playbot workspace so the engine's project path and the submitted Git head stay together.
Before the front rebase, run \`$LANE_REQUEST uid-collisions check <target_sha>\` in this workspace; if it reports generated UID collisions, run its \`preserve <target_sha>\` action and keep the printed ignored backup and manifest until every preserved UID is accounted for.
The helper refuses other untracked collisions; never overwrite a newly tracked UID or move the branch to another worktree.
After a rebase removes or renames scripts, call \`reset_engine_workspace_cache\` with this workspace and the full committed HEAD, then confirm \`get_engine_readiness\` and run the affected tests through that engine.
Before farm certification, run the affected tests locally on the exact head you will submit; if the engine remains unavailable, submit the affected tests as a focused farm request first, record the engine blocker and selected tests, and require that request to pass on the same head.
$LANE_DOD_OVERRIDE"
fi

# A lane brief must need no dispatch-time restatement of its delivery mode: the
# incident this guards is a lane that ran the no-mistakes pipeline on a local-only
# project, after which firstmate began restating the mode in every dispatch
# message. The prominent block repeats only the machine-readable contract line and
# the one prohibition that mode implies, then points at the Definition of done as
# the single authority, so the two copies cannot drift into different contracts.
# bin/fm-spawn.sh reads the first "Delivery contract: mode=" line, which is this
# one, and both are rendered from the same validated $MODE.
LANE_CONTRACT_BLOCK=""
if [ "$LANE" -eq 1 ]; then
  case "$MODE" in
    direct-PR)
      LANE_CONTRACT_RULE="You push your branch and open the PR yourself with \`gh-axi\`. Never run /no-mistakes on this task." ;;
    local-only)
      if fm_remote_local_landing; then
        LANE_CONTRACT_RULE="Push only your verified workspace branch to origin for main-home import; never open a PR or run /no-mistakes."
      else
        LANE_CONTRACT_RULE="No remote, no PR, no pipeline: never push, never open a PR, never run /no-mistakes. Firstmate lands your branch."
      fi ;;
    *)
      LANE_CONTRACT_RULE="Implement and commit, then start /no-mistakes yourself and continue through the PR and green checks; follow the Definition of done below." ;;
  esac
  IFS= read -r -d '' LANE_CONTRACT_BLOCK <<EOF || true

# Delivery contract - READ THIS BEFORE YOU SHIP ANYTHING
Delivery contract: mode=$MODE
$LANE_CONTRACT_RULE
\`# Definition of done\` at the end of this brief is the full contract and the only delivery authority. Do not infer a different path from habit, from what another lane did, or from anything said when this task was handed to you: this brief is complete and needs no dispatch-time override.
EOF
fi

WORKSPACE_KIND=crewmate
[ "$LANE" -eq 0 ] || WORKSPACE_KIND=lane
RULE2="2. Stay inside this worktree; modify nothing outside it except the phase-handoff note at \`$DATA/$ID/phase-handoff.md\` and a private learning candidate created through the conditional lifecycle above."
PROJECT_MEMORY="If \`AGENTS.md\` or \`CLAUDE.md\` already exists, or if this task produced durable project-intrinsic knowledge, run \`$FM_ROOT/bin/fm-ensure-agents-md.sh .\` in the worktree.
Record only project knowledge useful to almost every future session.
For anything the codebase already shows, prefer a pointer to the authoritative file, command, or doc over copying the detail.
If you touch a project \`AGENTS.md\`, follow \`$FM_ROOT/bin/fm-ensure-agents-md.sh\`'s self-governance contract in the same pass.
Keep it proportionate: skip \`AGENTS.md\` edits for trivial tasks that produced no durable project knowledge."
if [ "$LANE" -eq 1 ]; then
  RULE2="2. Work inside this Playbot workspace. Write status and phase lines to \`$LANE_BOX/status.log\`, a handoff to \`$LANE_BOX/phase-handoff.md\`, receipts to \`$LANE_BOX/receipts/\`, and captures to \`$LANE_BOX/captures/\`. Firstmate collects them."
  PROJECT_MEMORY="If project memory needs checking, run \`$LANE_REQUEST ensure-agents\` from this workspace. Keep project knowledge proportionate."
fi
BRANCH_CONTRACT_LINE=
[ -z "$TASK_BRANCH" ] || BRANCH_CONTRACT_LINE="
$FM_TASK_BRANCH_CONTRACT_PREFIX$TASK_BRANCH"
TEST_SERVICE_GUIDANCE=
TEST_SERVICE_PROJECT=$(FM_HOME="$FM_HOME" python3 "$FM_ROOT/bin/fm-test-service.py" project-for-repo "$REPO" 2>/dev/null) || TEST_SERVICE_PROJECT=
if [ -n "$TEST_SERVICE_PROJECT" ]; then
  TEST_SERVICE_RECEIPT="$DATA/$ID/suite.receipt"
  TEST_SERVICE_COMMAND="FM_HOME=$(shell_quote "$FM_HOME") $FM_ROOT/bin/fm-test-service.py submit $TEST_SERVICE_PROJECT \"\$PWD\" \"\$(git rev-parse HEAD)\" --task '$ID'"
  TEST_SERVICE_DOC="See \`$FM_ROOT/docs/test-service.md\` for the full contract."
  TEST_SERVICE_MESSAGE='the service sends your steering inbox the request id, final state, SHA, receipt path, and first failure.'
  if [ "$LANE" -eq 1 ]; then
    TEST_SERVICE_RECEIPT="$LANE_BOX/receipts/suite.receipt"
    TEST_SERVICE_COMMAND="$LANE_REQUEST test-service submit $TEST_SERVICE_PROJECT"
    TEST_SERVICE_DOC='Firstmate runs the service request from its controller and collects the receipt into this workspace exchange.'
    TEST_SERVICE_MESSAGE='firstmate sends the request id and final result through this Playbot chat. If the bridge prints pending, use its lookup command with the printed bridge request id until the final answer arrives; request test-service lookup <project> <full-sha> lists farm ids and states for this task and SHA. Never resubmit a pending request.'
  fi
  TEST_SERVICE_RECEIPT_ARG=$(shell_quote "$TEST_SERVICE_RECEIPT")
  TEST_SERVICE_OPENING="When this ship's test step calls for the full suite and device play-through, commit the exact version first, then submit through the Firstmate test service with explicit FM_HOME."
  TEST_SERVICE_PREJOIN='In a landing train, submit the full suite and device play-through before joining on your branch rebased onto the current tip.'
  TEST_SERVICE_FULL_OPTIONS='--suite --device-gate any'
  TEST_SERVICE_PHONE_GUIDANCE=
  if [ "$MODE" = local-only ]; then
    TEST_SERVICE_OPENING='Commit the exact version first, then submit the editor suite and short phone check separately through the Firstmate test service with explicit FM_HOME.'
    TEST_SERVICE_PREJOIN='Run the editor suite and short phone check on your own rebased branch before joining the landing line; workers prepare those checks independently, without waiting for other cars.
The line then runs the editor suite followed by its short phone check on the exact replayed candidate SHA before landing.'
    TEST_SERVICE_FULL_OPTIONS='--suite'
    # shellcheck disable=SC2016 # The backticks are literal generated brief text.
    TEST_SERVICE_PHONE_GUIDANCE='After the editor suite passes, submit `--suite --check quick --target <pre-queue-tip-sha> --device-gate any --receipt <quick-receipt-path>` on the same head; its passed result supplies the phone evidence for the configured landing gate.'
  fi
  if [ "$LANE" -eq 1 ]; then
    TEST_SERVICE_OPENING='Commit the exact version first, then submit through the workspace helper; firstmate runs the test-service command for this lane.'
  fi
  TEST_SERVICE_GUIDANCE="# Test service gate
$TEST_SERVICE_OPENING
$TEST_SERVICE_PREJOIN
When \`landing_queue status\` reports \`candidate_sha\`, the queue builds and tests the candidate itself; after joining, wait for its status and do not rebase or submit the front check.
When status has no \`candidate_sha\`, submit a quick check on the rebased front head unless queue status requires a full rerun.
Use \`$TEST_SERVICE_COMMAND $TEST_SERVICE_FULL_OPTIONS --receipt $TEST_SERVICE_RECEIPT_ARG\`.
$TEST_SERVICE_PHONE_GUIDANCE
For the front quick check, read \`gate_exemption\` and \`rebase_basis\` from the current \`landing_queue status\` after acknowledging any rebase.
When \`rebase_basis\` is a SHA and \`gate_exemption=-\`, submit \`--suite --check quick --target <front-target-sha> --device-gate any --suite-exemption exempt --receipt <quick-receipt-path>\` and wait for its green result; the farm runs the touched editor tests and short phone command.
Then submit \`--suite --check quick --target <front-target-sha> --device-gate any --rebase-basis <rebase_basis> --receipt <quick-receipt-path>\` on that exact rebased head and wait for its result; the farm runs the configured short phone command and the queue settles this final request, not the exempt quick request.
If the farm refuses the basis at submit, show its exact error, then run the exact-head full editor suite with \`--suite --receipt <full-receipt-path>\`, followed by \`--suite --check quick --target <front-target-sha> --device-gate any --receipt <quick-receipt-path>\` on the same head. Give the green quick receipt to \`landing_queue receipt\` with the current head and target.
The farm alone verifies that its full-suite result for the basis and exact-head quick result are green and that the rebased patch is unchanged; the queue's \`rebase_basis\` is only a candidate from its retained admission receipt.
When \`rebase_basis=-\` and \`gate_exemption=-\`, use \`--suite --check quick --target <front-target-sha> --device-gate any --receipt <quick-receipt-path>\` instead of the full check options.
When \`gate_exemption\` names a real-phone exemption, use \`--suite --check quick --target <front-target-sha> --receipt <quick-receipt-path>\` so the quick check runs the suite without a device gate.
Follow the Long-suite and evidence snapshot contract below to pause and end your turn; $TEST_SERVICE_MESSAGE
On success, the service automatically writes \`$TEST_SERVICE_RECEIPT\` in exactly this three-line form for the tested full SHA:
\`\`\`text
schema=fm-full-suite.v1
sha=<full tested SHA>
failures=0
\`\`\`
Add \`--scenario <name>\` or \`--harness <committed-relative-path>\` for any scenario or benchmark you wrote.
$TEST_SERVICE_DOC
"
fi
HEALTH_MARKER=
# The durable long-suite and evidence snapshot contract is rendered into every
# ship brief; its text and its supervision counterpart are owned elsewhere.
LONG_SUITE_KIND=
[ "$LANE" -eq 0 ] || LONG_SUITE_KIND=lane
LONG_SUITE_SECTION=$(fm_long_suite_block "$LONG_SUITE_KIND")
if [ "$GREEN_FINAL_HEAD" -eq 1 ]; then
  HEALTH_MARKER='Final-head health: green'
  if [ -z "$TEST_SERVICE_PROJECT" ]; then
    if [ "$LANE" -eq 1 ]; then
      HEALTH_MARKER="$HEALTH_MARKER
No test-service project is configured; report a blocker to firstmate before submitting the final head."
    else
    HEALTH_MARKER="$HEALTH_MARKER
The final-head suite receipt belongs at \`$DATA/$ID/suite.receipt\`.
Its sanctioned producer is the Firstmate test service, \`$FM_ROOT/bin/fm-test-service.py\`, which writes exactly this three-line form for the full tested head SHA:
\`\`\`text
schema=fm-full-suite.v1
sha=<full tested SHA>
failures=0
\`\`\`
No test-service project is configured for this repository; ask firstmate to configure one before submitting the final head."
    fi
  fi
fi
OPEN_QUESTIONS_SECTION=
if [ "$OPEN_QUESTIONS_SET" -eq 1 ]; then
  OPEN_QUESTIONS_SECTION="# Open-question dependencies
Open-question register: $OPEN_QUESTIONS
{OPEN_QUESTION_DEPENDENCIES}
Each line above names a register question this work depends on and how it stands; a provisional default holds only within its stated scope.
"
fi
LOCAL_VALIDATION_ENTRY=
if [ "$LANE" -eq 0 ]; then
  LOCAL_VALIDATION_ENTRY="Where the checkout uses \`tests/*.test.sh\`, \`$FM_ROOT/bin/fm-local-validation.py\` can run and record these checks from a per-change manifest; its header owns the manifest format."
fi
if [ "$LANE" -eq 1 ]; then
  ALREADY_LANDED_CHECK='Before resuming work or re-validating a ticket, send its exact ticket IDs and candidate PR URLs to firstmate for a merged-PR and Main ownership check on the recorded landing branch.'
else
  ALREADY_LANDED_CHECK="Before resuming work or re-validating a ticket, find candidate PR URLs with \`gh-axi\` and run \`$FM_ROOT/bin/fm-ticket-pr-check.sh <owner/repo> <landing-branch> <ticket-ids> <pr-url> [<pr-url>...]\` for the exact ticket IDs; then compare the merged diff and evidence against every acceptance item and ask firstmate to reconcile Main's ownership record."
fi
cat > "$BRIEF" <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.
Execution contract: workspace=$WORKSPACE_KIND$BRANCH_CONTRACT_LINE

$TASK_SECTION
For a data-driven or tooling deliverable, the task specification must name the authoritative input and expected source counts; follow the evidence gate in the Definition of done below.
For local validation, select tests mechanically from changed files and named nodes or symbols, and run the docs/PR check before opening a PR.
For each visible change, compare a rendered frame with its reference against the ticket before review and retain both images and the verdict.
$ALREADY_LANDED_CHECK
A title or body mention alone, a PR merged to another branch, partial coverage of a multi-card task, and unavailable evidence do not establish delivery.
If firstmate confirms complete prior coverage and Main ownership, stop duplicate validation and report the merged PR URL and covered ticket IDs; otherwise continue only the work whose coverage remains unproven.
Smoke changed test or capture tooling through its real entry point before downstream tests depend on it; start phone fixtures from a real saved player state.
$LOCAL_VALIDATION_ENTRY
$HEALTH_MARKER
$OPEN_QUESTIONS_SECTION
$TEST_SERVICE_GUIDANCE

$LANE_CONTRACT_BLOCK
$HERDR_SECTION

$LEARNING_SECTION

$RUNBOOK_SECTION

# Setup
$SETUP_PREAMBLE

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked: launched in primary checkout, not an isolated worktree\` to the status file and stop.

$SETUP1$SETUP2

# Rules
$RULE1
$RULE2
3. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations, with the local capture exception below.
$BROWSER_RECOVERY_BLOCK
4. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each state line wakes firstmate, so report states sparingly: only milestones a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   firstmate reads your pane for that.
$(phase_protocol ship)
   Whenever you mention a PR anywhere - a status line, your terminal, a summary - write its full
   https:// URL exactly as the forge printed it, never a bare number such as "PR 108"; firstmate
   copies that URL from your line rather than assembling one.
   A mid-task \`working:\` line (including setup complete) is nonterminal: continue the same stage
   until a defined \`done:\` gate under Definition of done, except at a context handoff above.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own ($CREWMATE_PAUSE_WAIT_EXAMPLES):
   firstmate then leaves your idle pane alone and rechecks it on a long
   cadence instead of treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
5. If you hit the same obstacle twice, apply rule 3's browser recovery first for a browser-bridge failure; otherwise append \`blocked: {why}\` and stop; firstmate will help.
6. If a decision belongs above the implementation worker (product choices, destructive actions),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will reply with the decision.
$ASK_USER_BLOCK
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
7. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs; only firstmate
   manages the daemon.
   Before you append \`blocked:\` about the pipeline, run \`no-mistakes daemon status\` and
   \`no-mistakes axi status\`. If the daemon socket refuses connections or is missing, append
   \`blocked: {the daemon error}\` and stop even when the local run record still says running or
   fixing, because that record can be stale after the daemon exits. A run record failed with a
   daemon error is also a real block.
   Only after ruling out socket refusal, if the run is still running or fixing, reattach and keep
   going. A drive-call error, timeout, slow read, or generic unreachability is NOT a daemon error:
   the daemon accepts \`respond\` immediately and runs the round in the background, so a killed or
   timed-out call was only waiting for a read while the run kept working.

$INBOX_SECTION

# Project memory
$PROJECT_MEMORY

$LONG_SUITE_SECTION

# Evidence and access
Before answering a no-mistakes gate, account for its complete outstanding finding set and include every authorized repair in one response; if no gate remains for a known finding, report it to firstmate instead of editing during a run.
For an MCP OAuth sign-in blocker, ask firstmate to have the owner authenticate in this worker session first; a relayed link can expire after five minutes.
FrogPile's \`tests/task_evidence/*.log\` files are gitignored; when this task requires one, add it with \`git add -f\` and confirm it appears in \`git ls-files\` before reporting done.

$DOD
EOF
if [ "$TEMPLATE_SET" -eq 1 ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE; template $TEMPLATE_PATH)"
elif [ "$LANE" -eq 1 ] && [ "$OPEN_QUESTIONS_SET" -eq 1 ]; then
  echo "scaffolded: $BRIEF (ship lane, mode=$MODE; replace {TASK}, {FIRSTMATE_SPEC}, and {OPEN_QUESTION_DEPENDENCIES})"
elif [ "$LANE" -eq 1 ]; then
  echo "scaffolded: $BRIEF (ship lane, mode=$MODE; replace {TASK} and {FIRSTMATE_SPEC})"
elif [ "$OPEN_QUESTIONS_SET" -eq 1 ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE; replace {TASK}, {FIRSTMATE_SPEC}, and {OPEN_QUESTION_DEPENDENCIES})"
else
  echo "scaffolded: $BRIEF (ship, mode=$MODE; replace {TASK} and {FIRSTMATE_SPEC})"
fi
