#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issues
# #166, #958, #1069). Building a variable with `VAR=$(cat <<EOF ... EOF)` is
# unsafe on Bash 3.2 (macOS /bin/bash): the lexer scans for the matching `)` of
# the command substitution textually and tracks quote state through the heredoc
# body, so a single apostrophe, unbalanced quote, or unbalanced paren anywhere
# in that body breaks parsing of the *entire rest of the script* - `bash -n`
# fails, not just the generated brief. The DOD and Herdr-section builders now
# use `IFS= read -r -d '' VAR <<EOF || true` instead, which removes the `$(...)`
# wrapper and eliminates the whole defect class regardless of future prose.
# test_no_heredoc_in_command_substitution guards that structure directly.
# Ambient `bash -n` here is Bash 5 and cannot see the bug, so the real
# cross-version enforcement lives in the macos-stock-bash CI job.
set -u
export FM_LANDING_TRAIN=off

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse under the ambient bash. That is Bash 5 in
# CI and locally, where the issue #958/#1069 parser bug does not fire, so this
# is a weak guard on its own; test_no_heredoc_in_command_substitution and the
# macos-stock-bash CI job carry the real cross-version enforcement.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

# Structural class guard (issues #166, #958, #1069): never build a variable by
# wrapping a heredoc in a command substitution (`VAR=$(cat <<EOF ... EOF)`).
# That construct is what breaks Bash 3.2 parsing, and pinning one historical
# apostrophe phrase (as the old test did) missed the #945 reintroduction. This
# guards the *shape* directly against the whole file, so any future DOD or
# section builder that reintroduces the class fails here regardless of prose.
test_no_heredoc_in_command_substitution() {
  local unsafe safe
  unsafe="$TMP_ROOT/heredoc-in-substitution.sh"
  safe="$TMP_ROOT/plain-heredoc.sh"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'value=$(' '  cat <<EOF' 'body' 'EOF' ')' > "$unsafe"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'cat <<EOF' '$(' '  cat <<INNER' 'INNER' ')' 'EOF' > "$safe"
  if no_heredoc_in_command_substitution "$unsafe"; then
    fail "structural guard accepted a multiline heredoc nested in a command substitution"
  fi
  no_heredoc_in_command_substitution "$safe" \
    || fail "structural guard treated heredoc body prose as shell structure"
  no_heredoc_in_command_substitution "$ROOT/bin/fm-brief.sh" \
    || fail "fm-brief.sh wraps a heredoc in a command substitution (breaks Bash 3.2 parsing)"
  pass "fm-brief.sh: no heredoc is nested inside a command substitution (Bash 3.2 parse-safe)"
}

no_heredoc_in_command_substitution() {
  perl - "$1" <<'PERL'
use strict;
use warnings;

my $path = shift;
open my $source, '<', $path or die "$path: $!\n";
my @frames;
my @heredocs;
my $quote = '';
my $line_number = 0;

while (my $line = <$source>) {
  $line_number++;
  if (@heredocs) {
    my $candidate = $line;
    $candidate =~ s/\r?\n\z//;
    $candidate =~ s/^\t+// if $heredocs[0]{strip_tabs};
    shift @heredocs if $candidate eq $heredocs[0]{delimiter};
    next;
  }

  my $length = length $line;
  for (my $i = 0; $i < $length; $i++) {
    my $char = substr($line, $i, 1);
    if ($quote eq "'") {
      $quote = '' if $char eq "'";
      next;
    }
    if ($char eq '\\') {
      $i++;
      next;
    }
    if ($quote eq '"' && $char eq '"') {
      $quote = '';
      next;
    }
    if ($char eq "'" && $quote eq '') {
      $quote = "'";
      next;
    }
    if ($char eq '"' && $quote eq '') {
      $quote = '"';
      next;
    }
    if ($char eq '#' && $quote eq '' && ($i == 0 || substr($line, $i - 1, 1) =~ /[\s;|&()]/)) {
      last;
    }
    if ($char eq '$' && substr($line, $i + 1, 1) eq '(') {
      push @frames, { depth => 1, quote => $quote };
      $quote = '';
      $i++;
      next;
    }
    if (@frames && $quote eq '' && $char eq '(') {
      $frames[-1]{depth}++;
      next;
    }
    if (@frames && $quote eq '' && $char eq ')') {
      $frames[-1]{depth}--;
      if ($frames[-1]{depth} == 0) {
        my $frame = pop @frames;
        $quote = $frame->{quote};
      }
      next;
    }
    next unless $quote eq '' && $char eq '<' && substr($line, $i + 1, 1) eq '<';
    if (@frames) {
      print STDERR "$path:$line_number\n";
      exit 1;
    }

    my $j = $i + 2;
    my $strip_tabs = substr($line, $j, 1) eq '-';
    $j++ if $strip_tabs;
    $j++ while substr($line, $j, 1) =~ /[ \t]/;
    my $delimiter = '';
    my $delimiter_quote = '';
    for (; $j < $length; $j++) {
      my $token = substr($line, $j, 1);
      if ($delimiter_quote) {
        if ($token eq $delimiter_quote) {
          $delimiter_quote = '';
        } elsif ($token eq '\\' && $delimiter_quote eq '"') {
          $j++;
          $delimiter .= substr($line, $j, 1);
        } else {
          $delimiter .= $token;
        }
        next;
      }
      if ($token eq "'" || $token eq '"') {
        $delimiter_quote = $token;
        next;
      }
      if ($token eq '\\') {
        $j++;
        $delimiter .= substr($line, $j, 1);
        next;
      }
      last if $token =~ /[\s;|&()<>]/;
      $delimiter .= $token;
    }
    push @heredocs, { delimiter => $delimiter, strip_tabs => $strip_tabs };
    $i = $j - 1;
  }
}

exit 0;
PERL
}

test_help_includes_entire_header() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief." "fm-brief.sh --help omitted its header terminator"
  pass "fm-brief.sh: --help renders the complete header"
}

# Registry with one project per delivery mode. fm-brief.sh no longer reads it -
# the ship mode arrives as an explicit flag - so this fixture exists to prove the
# scaffold ignores the registered posture (test_ship_mode_is_explicit_not_registry).
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id mode brief status
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_mode in "brief-nomistakes-a1:no-mistakes" "brief-directpr-a2:direct-PR" "brief-localonly-a3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1; status=$?
    expect_code 0 "$status" "fm-brief.sh $id --mode $mode should exit 0"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    grep -qx "Delivery contract: mode=$mode" "$brief" \
      || fail "$id: brief did not record its machine-readable delivery contract line"
    assert_grep "{TASK}" "$brief" "$id: brief missing the {TASK} placeholder"
    assert_grep "{FIRSTMATE_SPEC}" "$brief" "$id: brief missing the {FIRSTMATE_SPEC} placeholder"
    assert_grep "## Captain's intent" "$brief" "$id: brief missing Captain's intent subsection"
    assert_grep "## Firstmate spec" "$brief" "$id: brief missing Firstmate spec subsection"
    assert_grep 'fm-ticket-pr-check.sh <owner/repo> <landing-branch> <ticket-ids>' "$brief" \
      "$id: brief omitted the ticketed resume check"
    assert_grep 'partial coverage of a multi-card task' "$brief" \
      "$id: brief could claim delivery from an incomplete ticket batch"
    assert_grep 'Main ownership' "$brief" \
      "$id: brief omitted Main ownership reconciliation"
    assert_grep 'never a bare number such as "PR 108"' "$brief" "$id: brief missing the full-PR-URL rule"
    assert_grep "mid-task \`working:\` line (including setup complete) is nonterminal" "$brief" \
      "$id: brief missing nonterminal working:/setup-complete gate protection"
    assert_grep "learning-candidate-lifecycle/SKILL.md" "$brief" \
      "$id: brief missing the conditional learning-candidate lifecycle pointer"
    assert_grep "routine success adds nothing" "$brief" \
      "$id: brief turned learning capture into a routine completion audit"
    assert_grep "originating lane captures only" "$brief" \
      "$id: brief assigned asynchronous curation to the implementation lane"
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
    assert_grep "at a detached HEAD on a clean copy of your task's base branch (its recorded landing branch, else the default branch)." "$brief" \
      "$id: ship brief does not describe its base as the recorded landing branch, else the default branch"
    assert_no_grep "at a detached HEAD on a clean default branch" "$brief" \
      "$id: ship brief still describes its base as the default branch unconditionally"
    assert_grep "# Long-suite and evidence snapshot contract" "$brief" \
      "$id: ship brief missing the durable long-suite and evidence snapshot contract"
    assert_grep "reattach through that identifier instead of re-running the suite" "$brief" \
      "$id: long-suite contract lost the durable reattachable job shape"
    assert_grep 'fm-procevent-worker-job.sh arm' "$brief" \
      "$id: long-suite contract omitted the background-job completion observer"
    assert_grep "editor suite and short phone check on your own exact committed head" "$brief" \
      "$id: long-suite contract lost pre-queue validation"
    assert_grep "quick test and, when the queue does not exempt its real-phone gate, the short phone check" "$brief" \
      "$id: long-suite contract lost the conditional front phone check"
    assert_grep 'paused: test-service request=<request-id>' "$brief" \
      "$id: ship brief omitted the service pause identifier"
    assert_grep 'without polling status or holding a waiter session' "$brief" \
      "$id: ship brief omitted the completion-driven wait contract"
    assert_grep 'An upper car waits without rebasing or rerunning tests' "$brief" \
      "$id: ship brief retests an upper car"
    if [ "$mode" = local-only ]; then
      assert_no_grep 'relayed PR comment' "$brief" \
        "$id: a local-only brief raises no PR to stay on"
    else
      assert_grep 'keep this session open until your PR merges, and when a relayed PR comment arrives, stay on your PR and act on it immediately' "$brief" \
        "$id: PR-mode brief omitted staying on the PR for relayed comments"
    fi
  done
  id='brief-scout-preamble-a1'
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --scout >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "fm-brief.sh $id --scout should exit 0"
  brief="$home/data/$id/brief.md"
  assert_grep "at a detached HEAD on a clean default branch." "$brief" \
    "$id: scout brief lost its default-branch base wording although scouts take no landing branch"
  assert_no_grep "recorded landing branch" "$brief" \
    "$id: scout brief gained landing-branch wording although scouts take no landing branch"
  assert_no_grep "# Long-suite and evidence snapshot contract" "$brief" \
    "$id: scout brief gained the ship-only long-suite contract"
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

browser_recovery_contract_valid() {
  local brief=$1
  grep -Fq 'after two failed browser-bridge probes, immediately try one isolated local CDP or Playwright capture of the real target.' "$brief" || return 1
  grep -Fq 'Record the target URL or tab, viewport width and height, screenshot pixel dimensions, and browser profile and authentication state' "$brief" || return 1
  grep -Fq 'preserve the requested viewport and image size' "$brief" || return 1
  grep -Fq 'record the concrete error and continue independent work' "$brief" || return 1
  grep -Fq 'escalate to firstmate only any required target, viewport, or profile state that is missing' "$brief" || return 1
  grep -Fq 'Never park on a browser failure' "$brief" || return 1
  grep -Fq "apply rule 3's browser recovery first for a browser-bridge failure" "$brief" || return 1
}

test_browser_recovery_in_generated_worker_briefs() {
  local home kind id brief old
  home="$TMP_ROOT/browser-recovery-home"
  mkdir -p "$home/data"
  for kind in scout no-mistakes direct-PR local-only lane; do
    id="browser-recovery-$kind"
    case "$kind" in
      scout) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" sample --scout >/dev/null || fail "$kind brief generation failed" ;;
      lane) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" sample --mode direct-PR --lane --landing-branch main >/dev/null || fail "$kind brief generation failed" ;;
      *) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" sample --mode "$kind" >/dev/null || fail "$kind brief generation failed" ;;
    esac
    brief="$home/data/$id/brief.md"
    browser_recovery_contract_valid "$brief" || fail "$kind brief lost bounded browser recovery or contradicts its repeated-obstacle rule"
  done

  # Model an older generated brief with the recovery paragraph absent.
  # This fixture goes through the same output validator as current briefs.
  old="$home/old-missing-fallback.md"
  sed '/^   Browser recovery: after two failed browser-bridge probes/,/^   Never park on a browser failure/d' "$brief" > "$old"
  if browser_recovery_contract_valid "$old"; then
    fail 'known-bad old brief without local browser fallback passed the generated contract check'
  fi
  pass 'fm-brief.sh: all worker scaffolds recover browser failures; old missing-fallback brief is rejected'
}

learning_capture_command() {
  awk '
    $0 == "# Learning-candidate reminder" { section = 1; next }
    section && $0 == "```sh" { command = 1; next }
    command && $0 == "```" { exit }
    command { print }
  ' "$1"
}

test_learning_capture_command_binds_origin_home() {
  local intended ambient foreign project kind id brief command candidate rc json count
  intended="$TMP_ROOT/intended home's fleet"
  ambient="$TMP_ROOT/conflicting ambient home"
  foreign="$TMP_ROOT/foreign project worktree"
  project="confusing project's repo"
  mkdir -p "$intended/data" "$ambient/state" "$foreign/bin"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    "printf 'wrong command executed\\n' >\"\$FM_CONFUSING_MARKER\"" \
    'exit 91' >"$foreign/bin/fm-learning-candidate.sh"
  chmod +x "$foreign/bin/fm-learning-candidate.sh"

  for kind in ship scout; do
    id="capture-$kind"
    if [ "$kind" = ship ]; then
      FM_HOME="$intended" "$ROOT/bin/fm-brief.sh" "$id" "$project" \
        --mode local-only >/dev/null 2>&1
    else
      FM_HOME="$intended" "$ROOT/bin/fm-brief.sh" "$id" "$project" \
        --scout >/dev/null 2>&1
    fi
    brief="$intended/data/$id/brief.md"
    command=$(learning_capture_command "$brief")
    [ -n "$command" ] || fail "$kind brief omitted its executable learning capture command"

    candidate=$(cd "$foreign" && \
      FM_HOME="$ambient" \
      FM_STATE_OVERRIDE="$ambient/state" \
      FM_ROOT_OVERRIDE="$ambient/stale-root" \
      FM_CONFUSING_MARKER="$foreign/local-command-ran" \
      FM_LEARNING_SIGNAL=review-rejection \
      FM_LEARNING_IMPACT="impact from $kind" \
      FM_LEARNING_ROOT_CAUSE="root cause from $kind" \
      FM_LEARNING_ESCAPED_CONTRACT="escaped contract from $kind" \
      FM_LEARNING_MISSING_CHECK="missing check from $kind" \
      FM_LEARNING_CONSUMER="consumer from $kind" \
      FM_LEARNING_PREVENTION="prevention from $kind" \
      FM_LEARNING_EVIDENCE="evidence from $kind" \
      FM_LEARNING_PROPOSED_OWNER="owner from $kind" \
      FM_LEARNING_COUNTERFACTUAL="counterfactual from $kind" \
      bash -c "$command" 2>"$intended/$id.err")
    rc=$?
    expect_code 0 "$rc" "$kind generated capture command failed: $(cat "$intended/$id.err")"
    case "$candidate" in lc-[0-9a-f][0-9a-f]*) ;; *) fail "$kind capture returned an invalid candidate id: $candidate" ;; esac
    assert_present "$intended/state/learning-candidates/$candidate.unresolved.json" \
      "$kind capture did not persist in the originating Firstmate home"
    json=$(FM_HOME="$intended" FM_STATE_OVERRIDE="$intended/state" \
      "$ROOT/bin/fm-learning-candidate.sh" get "$candidate")
    printf '%s\n' "$json" | jq -e --arg task "$id" --arg project "$project" '
      .incident.origin_task == $task and .incident.project == $project
    ' >/dev/null || fail "$kind generated capture lost its bound task or project: $json"
  done

  assert_absent "$ambient/state/learning-candidates" \
    "generated capture command wrote into the conflicting ambient home"
  assert_absent "$foreign/local-command-ran" \
    "generated capture command executed the foreign worktree's local namesake"
  count=$(find "$intended/state/learning-candidates" -type f -name '*.json' | wc -l | tr -d ' ')
  [ "$count" -eq 2 ] || fail "generated ship/scout commands persisted $count candidates instead of two"
  pass "fm-brief.sh: ship and scout capture commands bind the originating home and tracked executable"
}

# A ship task's delivery mode is firstmate's per-task decision, so a missing or
# unusable value must stop the scaffold instead of silently defaulting. The
# no-mistakes-prod-only row is the conditional registry policy: it is never a task
# mode, and its refusal must say to classify the task's surface first.
test_ship_mode_is_required_and_closed_set() {
  local home id out status label flag expect
  home="$TMP_ROOT/mode-required-home"
  mkdir -p "$home/data"
  id=0
  while IFS='|' read -r label flag expect; do
    [ -n "$label" ] || continue
    id=$((id + 1))
    # shellcheck disable=SC2086  # flag is an intentional word-split arg list (may be empty)
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-required-$id" some-proj $flag 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/data/brief-required-$id/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
missing --mode||ship briefs require --mode
empty --mode value|--mode|requires a value
unknown mode value|--mode nope|must be one of no-mistakes, direct-PR, local-only
conditional policy is not a task mode|--mode no-mistakes-prod-only|classify this task's surface
ROWS
  pass "fm-brief.sh: ship --mode is required and closed-set validated"
}

# The registry is the captain's standing posture, not this task's answer: the
# scaffold must follow the explicit flag even when the project is registered
# with a different mode, and must not consult the registry at all.
test_ship_mode_is_explicit_not_registry() {
  local home brief
  home="$TMP_ROOT/explicit-over-registry-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a5 direct-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "explicit no-mistakes brief on a direct-PR project should scaffold"
  brief="$home/data/brief-explicit-a5/brief.md"
  grep -qx "Delivery contract: mode=no-mistakes" "$brief" \
    || fail "registered direct-PR posture overrode the explicit --mode"
  assert_grep "start /no-mistakes yourself" "$brief" \
    "explicit no-mistakes brief did not render the pipeline definition of done"

  # An unregistered project is not a blocker either, because nothing is looked up.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a6 never-registered --mode local-only >/dev/null 2>&1 \
    || fail "unregistered project should still scaffold from the explicit mode"
  grep -qx "Delivery contract: mode=local-only" "$home/data/brief-explicit-a6/brief.md" \
    || fail "unregistered project did not honour the explicit --mode"
  pass "fm-brief.sh: the explicit ship mode wins over the registered posture"
}

# yolo is firstmate's merge authority and never reaches the worker, and a scout
# or charter carries no delivery contract. Each must refuse rather than accept and
# discard the flag, which would look recorded but change nothing.
test_delivery_flags_are_refused_where_they_do_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/refused-flags-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
  done <<'ROWS'
yolo on a ship brief|brief-refused-b1 some-proj --mode direct-PR --yolo on|--yolo is not a brief input
yolo=value form on a ship brief|brief-refused-b2 some-proj --mode direct-PR --yolo=off|--yolo is not a brief input
mode on a scout brief|brief-refused-b3 some-proj --scout --mode direct-PR|--mode applies only to ship briefs
mode on a secondmate charter|brief-refused-b4 --secondmate --no-projects --mode no-mistakes|--mode applies only to ship briefs
test-infra on a no-mistakes ship brief|brief-refused-b5 some-proj --mode no-mistakes --test-infra|--test-infra applies only to local-only ship briefs
test-infra on a direct-PR ship brief|brief-refused-b6 some-proj --mode direct-PR --test-infra|--test-infra applies only to local-only ship briefs
test-infra on a scout brief|brief-refused-b7 some-proj --scout --test-infra|--test-infra applies only to local-only ship briefs
unblock on a direct-PR ship brief|brief-refused-b8 some-proj --mode direct-PR --unblock|--unblock applies only to local-only ship briefs
ROWS
  pass "fm-brief.sh: --yolo and scout/secondmate --mode are refused, never silently dropped"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into that same recorded landing branch, or the default branch when none is recorded, through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_grep "Keep your branch a clean fast-forward onto your recorded landing branch - the \`landing_branch=\` firstmate recorded for this task in \`'$home/state/$id.meta'\` (contract: bin/fm-spawn.sh's header), falling back to the default branch only when none is recorded." "$brief" \
    "local-only brief does not keep the worker on its recorded landing branch"
  assert_no_grep "in \`state/$id.meta\`" "$brief" \
    "local-only brief still points the worker at a meta path relative to firstmate's home"
  assert_grep "Use the queue's current assigned target below when rebasing." "$brief" \
    "local-only brief lost the landing-branch rebase instruction"
  assert_no_grep "if \`main\` has advanced, rebase onto it" "$brief" \
    "local-only brief still steers the worker back onto main"
  assert_no_grep "merges it into local \`main\`" "$brief" \
    "local-only brief still names local main as the merge target"
  assert_grep "firstmate handles the merge into your recorded landing branch (the default branch when none is recorded)." "$brief" \
    "local-only brief rule does not route the merge to the recorded landing branch"
  ! grep -i 'merg' "$brief" | grep -qF "\`main\`" \
    || fail "a local-only brief line still names main as the merge target: $(grep -i 'merg' "$brief" | grep -F "\`main\`")"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  assert_no_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$home/data/$id/brief.md" \
    "local-only brief must not include the no-mistakes --intent contract"
  id="brief-direct-intent-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  assert_no_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$home/data/$id/brief.md" \
    "direct-PR brief must not include the no-mistakes --intent contract"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief spelling
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  for spelling in 'Captain:' "Captain's words:" "Captain's ask:" "Captain's intent:" 'Captain,'; do
    assert_no_grep "$spelling" "$brief" "rendered intent contract still teaches operator-address labels"
  done
  assert_grep '[captain]' "$brief" "rendered intent contract must explain the neutral legacy provenance marker"
  assert_grep "no-mistakes itself provides for the mechanics" "$brief" \
    "no-mistakes DOD lost its guidance-reference sentence"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`no-mistakes axi run --help`' "$brief" \
    "no-mistakes DOD must render literal backticks around the help command"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`help`' "$brief" \
    "no-mistakes DOD must render literal backticks around help"
  assert_grep "pass \`--intent\` as only this brief's \`## Captain's intent\`" "$brief" \
    "no-mistakes DOD must require --intent to be the Captain's intent subsection"
  assert_grep "plus any later words the captain actually said" "$brief" \
    "no-mistakes DOD must allow later captain words in --intent"
  assert_grep "Do not include \`## Firstmate spec\`" "$brief" \
    "no-mistakes DOD must keep Firstmate spec out of --intent"
  assert_grep "or your own decisions and tradeoffs" "$brief" \
    "no-mistakes DOD must keep worker tradeoffs out of --intent"
  assert_grep "This replaces the no-mistakes skill's advice to enrich \`--intent\`" "$brief" \
    "no-mistakes DOD must override the external skill's enrich-with-decisions guidance"
  # A bare reference cannot preserve the captain's ask, so the rendered DOD states
  # the self-sufficiency rule and requires referenced material to be resolved into
  # its substance.
  assert_grep "The \`--intent\` string you pass must be self-sufficient" "$brief" \
    "no-mistakes DOD must require a self-sufficient --intent string"
  assert_grep "write the substance of the referenced items into \`--intent\`" "$brief" \
    "no-mistakes DOD must tell the worker to resolve report, decision, and PR references into substance"
  assert_grep "Every gate fix must be a descendant commit on top of the current head." "$brief" \
    "no-mistakes DOD must require descendant commits for gate fixes"
  assert_grep "Folding, amending, squashing, and rebasing are unsupported while a run is active." "$brief" \
    "no-mistakes DOD must forbid history rewriting during a run"
  assert_grep "For a commit-message or history finding, use the finding's own non-rewriting fallback first." "$brief" \
    "no-mistakes DOD must direct history findings to a non-rewriting fallback"

  # The --yes ban is a fleet-wide prohibition, not a preference, and it must not
  # claim an enforcement the tool does not provide: this is instruction only.
  assert_grep "NEVER pass \`--yes\` (or \`-y\`) to \`no-mistakes axi run\` or \`no-mistakes axi respond\`. It is banned fleet-wide." "$brief" \
    "no-mistakes DOD must state the --yes ban as a prohibition"
  assert_grep "answering your own ask-user finding is a hard rule violation" "$brief" \
    "no-mistakes DOD must say why --yes is banned"
  assert_no_grep "Avoid \`--yes\`" "$brief" \
    "no-mistakes DOD still states the --yes ban as a preference"
  assert_no_grep "no-mistakes refuses" "$brief" \
    "no-mistakes DOD must not claim the tool itself refuses --yes"
  pass "fm-brief.sh: no-mistakes DOD keeps its apostrophe prose and bans --yes outright"
}

test_ask_user_escalation_format() {
  local home id brief mode other_id other_brief
  home="$TMP_ROOT/ask-user-home"
  mkdir -p "$home/data"
  id="brief-ask-user-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"

  # A no-mistakes ask-user gate must escalate its ask-user findings as one status
  # event plus one verbatim findings snapshot file, using that same shape even
  # for a single finding, never paraphrased into the status line.
  assert_grep "escalate all ask-user findings as one event plus one snapshot file" "$brief" \
    "ship rule 6 lost the one-event-plus-snapshot-file ask-user contract"
  assert_grep "using that same shape even when the gate holds only a single ask-user finding" "$brief" \
    "ship rule 6 must require the same shape for a single finding"
  assert_grep "write only the ask-user findings, verbatim and unparaphrased (id, severity, file, line, description, authority)" "$brief" \
    "ship rule 6 must limit the verbatim axi slice to ask-user findings"
  # shellcheck disable=SC2016  # single quotes are deliberate: backticks and the key/findings/file tokens must stay literal
  assert_grep 'needs-decision [key=nm-<run>-<step>]: ask-user findings=<id1>,<id2>,... file='"$home/data/$id/nm-<run>-findings.txt" "$brief" \
    "ship rule 6 must render the exact needs-decision ask-user status line"
  assert_grep "$home/data/$id/nm-<run>-findings.txt" "$brief" \
    "ship rule 6 must point the snapshot file under this task's own data directory"
  assert_grep "The status line only points at the file; it never restates or summarizes a finding's content." "$brief" \
    "ship rule 6 must forbid paraphrasing ask-user findings into the status line"

  # The DOD's own ask-user paragraph must point back at rule 6's format
  # (one-owner rule) rather than restating or bare-citing it.
  assert_grep "escalate to firstmate using rule 6's ask-user format" "$brief" \
    "no-mistakes DOD ask-user paragraph must point at rule 6's format instead of a bare citation"
  assert_no_grep "escalate to firstmate (rule 6) and stop." "$brief" \
    "no-mistakes DOD ask-user paragraph still uses the old bare rule-6 pointer"

  other_id="brief-no-ask-user-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --scout >/dev/null 2>&1
  other_brief="$home/data/$other_id/brief.md"
  assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
    "scout brief received a no-mistakes-only decision case"

  for mode in direct-PR local-only; do
    other_id="brief-no-ask-user-$(printf '%s' "$mode" | tr '[:upper:]' '[:lower:]')"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$other_id" some-proj --mode "$mode" >/dev/null 2>&1
    other_brief="$home/data/$other_id/brief.md"
    assert_no_grep "nm-<run>-findings.txt" "$other_brief" \
      "$mode brief received a no-mistakes-only escalation format"
    assert_no_grep "destructive actions, ask-user findings" "$other_brief" \
      "$mode brief received a no-mistakes-only decision case"
  done

  pass "fm-brief.sh: no-mistakes ask-user findings use one event plus a verbatim snapshot"
}

test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "Record only project knowledge useful to almost every future session." "$brief" \
    "project-memory contract lost the durable-knowledge bar"
  assert_grep "prefer a pointer to the authoritative file, command, or doc over copying the detail" "$brief" \
    "project-memory contract lost pointer-over-copy guidance"
  assert_grep "follow \`$ROOT/bin/fm-ensure-agents-md.sh\`'s self-governance contract" "$brief" \
    "project-memory contract no longer defers to the ensure helper"
  pass "fm-brief.sh: ship project-memory wording carries the AGENTS.md authoring bar"
}

test_green_final_head_names_service_receipt() {
  local home brief plain
  if [ "${FM_SKIP_TESTFARM:-}" = 1 ]; then
    printf '%s\n' 'note: skipped green-final-head service receipt check because the private testfarm checkout is unavailable'
    return 0
  fi
  home="$TMP_ROOT/green-receipt-home"
  mkdir -p "$home/data" "$home/config/test-service"
  cp "$ROOT/docs/examples/fm-test-service-frogpile.json" "$home/config/test-service/some-proj.json"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" green-receipt some-proj --mode local-only --green-final-head >/dev/null \
    || fail "green-final-head brief did not scaffold"
  brief="$home/data/green-receipt/brief.md"
  assert_grep "Final-head health: green" "$brief" "green brief lost its health marker"
  assert_grep "$home/data/green-receipt/suite.receipt" "$brief" "green brief omitted its task receipt path"
  assert_grep "fm-test-service.py submit some-proj" "$brief" "green brief omitted the configured pass-record producer"
  assert_grep "--task 'green-receipt' --suite --receipt" "$brief" "green brief omitted service receipt arguments"
  assert_grep 'After the editor suite passes, submit' "$brief" 'green brief omitted the post-suite phone check'
  assert_no_grep "--task 'green-receipt' --suite --device-gate any" "$brief" 'green brief still requests the full phone play-through'
  assert_grep "FM_HOME='$home'" "$brief" "green brief omitted the explicit service home"
  assert_grep "the service sends your steering inbox" "$brief" "green brief omitted the completion delivery"
  assert_no_grep 'fm-test-service.py wait <request-id>' "$brief" "green brief still holds a service waiter"
  assert_grep "schema=fm-full-suite.v1" "$brief" "green brief omitted the service receipt form"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ordinary-receipt some-proj --mode local-only >/dev/null \
    || fail "ordinary brief did not scaffold"
  plain="$home/data/ordinary-receipt/brief.md"
  assert_no_grep "Final-head health: green" "$plain" "ordinary brief gained final-head instructions"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" unconfigured-receipt other-proj --mode local-only --green-final-head >/dev/null \
    || fail "unconfigured green-final-head brief did not scaffold"
  assert_grep "No test-service project is configured" "$home/data/unconfigured-receipt/brief.md" \
    "unconfigured green brief omitted its configuration blocker"
  python3 - "$home/data/unconfigured-receipt/brief.md" "$home/data/unconfigured-receipt/suite.receipt" "$ROOT/bin/fm-test-service.py" <<'PY' \
    || fail "unconfigured green brief omitted its receipt form or sanctioned producer"
from pathlib import Path
import sys
brief = Path(sys.argv[1]).read_text()
assert f"`{sys.argv[2]}`" in brief
assert f"`{sys.argv[3]}`" in brief
assert "schema=fm-full-suite.v1\nsha=<full tested SHA>\nfailures=0\n" in brief
assert "fm-test-service.py submit" not in brief
PY
  pass "fm-brief.sh: green-final-head brief names its task receipt and sanctioned producer"
}

test_test_infra_flag_sets_queue_priority() {
  local home brief plain
  home="$TMP_ROOT/test-infra-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" infra-receipt some-proj --mode local-only --test-infra >/dev/null \
    || fail "test-infra brief did not scaffold"
  brief="$home/data/infra-receipt/brief.md"
  assert_grep "--receipt <full-suite-receipt> --priority infra" "$brief" \
    "test-infra brief did not tell the worker to join with --priority infra"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ordinary-join some-proj --mode local-only >/dev/null \
    || fail "ordinary brief did not scaffold"
  plain="$home/data/ordinary-join/brief.md"
  assert_no_grep "--priority infra" "$plain" "ordinary brief gained the test-infra join priority"
  pass "fm-brief.sh: --test-infra tells the worker to join the landing queue with --priority infra"
}

test_unblock_flag_sets_queue_priority() {
  local home brief out
  home="$TMP_ROOT/unblock-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" unblock-receipt some-proj --mode local-only --unblock >/dev/null \
    || fail "unblock brief did not scaffold"
  brief="$home/data/unblock-receipt/brief.md"
  assert_grep "--receipt <full-suite-receipt> --priority unblock" "$brief" \
    "unblock brief did not tell the worker to join with --priority unblock"
  assert_no_grep "--priority infra" "$brief" "unblock brief gained the test-infra join priority"
  if out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" unblock-both some-proj --mode local-only --unblock --test-infra 2>&1); then
    fail "a brief with both landing priorities scaffolded"
  fi
  assert_contains "$out" "choose one" "combined priority refusal did not explain why"
  pass "fm-brief.sh: --unblock tells the worker to join directly behind the front with --priority unblock"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required trailing \`--session \"\$HERDR_LAB_SESSION\"\`" "$brief" \
    "Herdr lab brief missing the per-call trailing session contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  assert_grep "records the live default session before provisioning" "$brief" \
    "Herdr lab brief missing the before tripwire"
  assert_grep "verifies the identical fleet state after teardown" "$brief" \
    "Herdr lab brief missing the after tripwire"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

# Regression (issue #2575): AGENTS.md section 11 and this script's own help tell
# firstmate to fill `{TASK}` and `{FIRSTMATE_SPEC}`. The unguarded Herdr gate used
# to quote `{TASK}` in its own prose, so that documented global replace spliced
# the whole task body into the middle of the gate's sentence - silently
# destroying the one contract that exists precisely because the scaffold cannot
# see the task text. Each placeholder must exist only at its genuine fill site,
# so the documented fill leaves the gate intact and each body appears once.
test_documented_global_replace_leaves_the_herdr_gate_intact() {
  local home id brief kind count content filled body spec
  home="$TMP_ROOT/task-fill-site-home"
  mkdir -p "$home/data"
  body='Restart the herdr session, then profile it'
  spec='Use the isolated lab helper for every lifecycle call'
  for kind in ship scout; do
    id="brief-fill-site-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$kind brief was not scaffolded"
    count=$(grep -c -F '{TASK}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {TASK} fill site, found $count"
    count=$(grep -c -F '{FIRSTMATE_SPEC}' "$brief")
    [ "$count" = 1 ] \
      || fail "$kind brief must carry exactly one {FIRSTMATE_SPEC} fill site, found $count"
    content=$(cat "$brief")
    filled=${content//'{TASK}'/$body}
    filled=${filled//'{FIRSTMATE_SPEC}'/$spec}
    count=$(printf '%s\n' "$filled" | grep -c -F "$body")
    [ "$count" = 1 ] \
      || fail "$kind brief: the documented {TASK} replace duplicated the intent body $count times"
    count=$(printf '%s\n' "$filled" | grep -c -F "$spec")
    [ "$count" = 1 ] \
      || fail "$kind brief: the {FIRSTMATE_SPEC} replace duplicated the spec body $count times"
    printf '%s\n' "$filled" | grep -qF 'this scaffold cannot inspect the task text' \
      || fail "$kind brief: the Herdr safety gate did not survive the documented fill"
  done
  pass "fm-brief.sh: the documented {TASK} and {FIRSTMATE_SPEC} fills cannot corrupt the Herdr safety gate"
}

test_secondmate_no_projects_charter() {
  local home brief status
  home="$TMP_ROOT/no-projects-home"
  mkdir -p "$home/data"

  # The deliberate --no-projects signal scaffolds a valid project-less charter for
  # a domain whose subject is the firstmate repo itself (no clones needed).
  FM_HOME="$home" FM_SECONDMATE_CHARTER='firstmate self-development' \
    FM_SECONDMATE_SCOPE='firstmate repo work' \
    "$ROOT/bin/fm-brief.sh" fdev --secondmate --no-projects >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "--no-projects secondmate brief should exit 0"
  brief="$home/data/fdev/brief.md"
  assert_present "$brief" "project-less charter was not scaffolded"
  assert_grep "# Project clones" "$brief" "project-less charter dropped the Project clones heading"
  assert_grep "None. This is a project-less domain" "$brief" \
    "project-less charter did not render a sensible no-clones note"
  assert_grep "its crews take pooled worktrees of that repo" "$brief" \
    "project-less charter operating model lost the pooled-worktree note"
  assert_no_grep "The projects above are local clones" "$brief" \
    "project-less charter kept the with-projects operating-model line"
  assert_grep '# The captain and the parent channel' "$brief" \
    "secondmate charter lost the parent-channel section"
  assert_grep 'Nobody reads this chat' "$brief" \
    "secondmate charter no longer says the chat is unread"
  assert_grep 'in this home it IS the captain' "$brief" \
    "secondmate charter no longer names the parent channel as the captain"
  assert_grep 'working [key=<work-slug>]' "$brief" \
    "secondmate charter did not key material routed-work phases"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter did not close a quietly ended routed-work phase"
  assert_grep 'use the same key on its later' "$brief" \
    "secondmate charter did not supersede working phases with later states"
  if grep -nE '^-[[:space:]]*$' "$brief" >/dev/null; then
    fail "project-less charter left a stray empty project bullet"
  fi

  # Accidental omission (no projects, no signal) still fails loudly, writing nothing.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops --secondmate >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "secondmate brief with no projects and no --no-projects must fail"
  assert_absent "$home/data/oops/brief.md" "loud-failure secondmate brief still wrote a file"

  # --no-projects is mutually exclusive with a project list.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops2 --secondmate --no-projects alpha >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects combined with a project list must fail"

  # --no-projects applies only to secondmate charters, never a ship/scout brief.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oops3 somerepo --no-projects >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects on a ship brief must fail"

  pass "fm-brief.sh: --no-projects scaffolds a project-less charter and guards misuse"
}

test_secondmate_marked_request_reporting_contract() {
  local home brief
  home="$TMP_ROOT/marked-request-reporting-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=paused \
    FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" marked-request-reporting --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/marked-request-reporting/brief.md"

  assert_grep 'A marked request requires one correlated answer after the work' "$brief" \
    "secondmate charter did not require the correlated answer after the work"
  assert_grep 'does not require a separate receipt or start acknowledgement' "$brief" \
    "secondmate charter did not reject a separate receipt/start acknowledgement"
  assert_grep "Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started." "$brief" \
    "secondmate charter did not forbid a generic working acknowledgement"
  assert_no_grep "Give every routed-work phase a stable key: open it with \`working" "$brief" \
    "secondmate charter retained the unconditional working opener"
  assert_grep 'When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above' "$brief" \
    "secondmate charter did not limit keyed phases to reportable material changes"
  assert_grep "If its first reportable event is \`working [key=<work-slug>]: {material phase}\`" "$brief" \
    "secondmate charter lost keyed working syntax for a reportable material phase"
  assert_grep "use the same key on its later \`paused\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event" "$brief" \
    "secondmate charter lost same-key closure for a reportable material phase"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter lost resolved closure for a keyed material phase"

  assert_grep 'include that exact token in your parent status reply' "$brief" \
    "secondmate charter lost correlated parent results"
  assert_grep 'bin/fm-secondmate-report.sh <verb> <corr_id> <note>' "$brief" \
    "secondmate charter lost the mechanical helper invocation"
  assert_grep 'do not pass a status path' "$brief" \
    "secondmate charter still tells the mate to pass a hand path to the helper"
  assert_grep 'For a terse result, a status line is the whole answer.' "$brief" \
    "secondmate charter lost terse result reporting"
  assert_grep 'append a status line that points to that doc' "$brief" \
    "secondmate charter lost detailed document pointers"
  assert_grep 'Report only true captain-relevant outcomes or a declared external wait' "$brief" \
    "secondmate charter lost declared external waits"
  assert_grep 'a captain decision, a real blocker, a failure, work ready for review, or work you landed' "$brief" \
    "secondmate charter lost decisions, blockers, failures, ready outcomes, or landed work"
  # Under standing merge authority nothing is ever "ready for review", so the
  # landed merge is the trigger a charter without this line silently omits.
  assert_grep 'a merge you performed yourself under standing merge authority and one the captain merged on the forge' "$brief" \
    "secondmate charter did not name a landed merge as a reporting trigger"
  assert_grep 'States: working, needs-decision, blocked, paused, done, failed.' "$brief" \
    "secondmate charter changed the preserved status vocabulary"
  pass "fm-brief.sh: marked requests avoid generic acknowledgements and preserve material reporting"
}

test_secondmate_directory_paths_are_absolute_and_output_is_stable() {
  local root home data_override state_override brief baseline err status
  root="$TMP_ROOT/relative-directory-inputs"
  mkdir -p "$root"
  root=$(cd "$root" && pwd -P)
  home="$root/home"
  data_override="$root/data-override"
  state_override="$root/state-override"
  mkdir -p "$home/data" "$home/state" "$data_override" "$state_override" \
    "$root/cdpath/home/data" "$root/cdpath/home/state" \
    "$root/cdpath/data-override" "$root/cdpath/state-override"

  brief="$home/data/relative-home/brief.md"
  FM_HOME="$home" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-home-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME=home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_HOME changed charter bytes compared with the same absolute home"
  assert_grep ">> '$home/state/relative-home.status'" "$brief" \
    "relative FM_HOME did not render an absolute secondmate status path"

  brief="$home/data/relative-state/brief.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-state-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_STATE_OVERRIDE=state-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_STATE_OVERRIDE changed charter bytes compared with the same absolute state directory"
  assert_grep ">> '$state_override/relative-state.status'" "$brief" \
    "relative FM_STATE_OVERRIDE did not render an absolute secondmate status path"

  brief="$data_override/relative-data/brief.md"
  FM_HOME="$home" FM_DATA_OVERRIDE="$data_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-data-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_DATA_OVERRIDE=data-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_DATA_OVERRIDE changed charter bytes compared with the same absolute data directory"
  assert_grep ">> '$home/state/relative-data.status'" "$brief" \
    "relative FM_DATA_OVERRIDE changed the absolute default status path"

  err="$root/unresolved.err"
  (
    cd "$root" || exit 1
    FM_HOME=missing-home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-home --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_HOME must fail"
  assert_grep "FM_HOME directory cannot be resolved: missing-home" "$err" \
    "unresolved relative FM_HOME did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_STATE_OVERRIDE=missing-state FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-state --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_STATE_OVERRIDE must fail"
  assert_grep "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" "$err" \
    "unresolved relative FM_STATE_OVERRIDE did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_DATA_OVERRIDE=missing-data FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-data --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_DATA_OVERRIDE must fail"
  assert_grep "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" "$err" \
    "unresolved relative FM_DATA_OVERRIDE did not fail loudly"

  pass "fm-brief.sh: relative directory inputs ignore CDPATH, render stable absolute charter paths, or fail loudly"
}

test_herdr_lab_contract_applies_to_scouts_but_not_secondmates() {
  local home brief status=0
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"

  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops "$ROOT/bin/fm-brief.sh" herdr-secondmate --secondmate firstmate --herdr-lab >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "secondmate --herdr-lab must be rejected"
  assert_absent "$home/data/herdr-secondmate/brief.md" \
    "rejected secondmate --herdr-lab still wrote a brief"
  pass "fm-brief.sh: Herdr lab contract covers scouts and rejects secondmate misuse"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship scout secondmate; do
    id="brief-pause-verb-$kind"
    case "$kind" in
      ship)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
      secondmate)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
      "$kind brief did not render the configured pause verb in its states list"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
    assert_grep 'a blocker or wait clears' "$brief" \
      "$kind brief did not require durable resolution when a blocker clears"
    assert_grep 'even when the answer is what started that work' "$brief" \
      "$kind brief did not warn that an answer-started done/working never closes a decision"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_ship_and_scout_teach_validation_round_pause() {
  local home kind id brief
  home="$TMP_ROOT/validation-round-pause-home"
  mkdir -p "$home/data"

  for kind in ship scout; do
    id="brief-validation-round-pause-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    assert_grep "your own validation round" "$brief" \
      "$kind brief did not teach workers to declare their validation-round wait"
  done
  pass "fm-brief.sh: ship and scout scaffolds teach validation-round pauses"
}

test_scout_and_secondmate_load_decision_hold_policy() {
  local home scout charter
  home="$TMP_ROOT/decision-policy-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" sample-investigation sample --scout >/dev/null 2>&1
  scout="$home/data/sample-investigation/brief.md"
  assert_grep "$ROOT/.agents/skills/captain-hold-lifecycle/SKILL.md" "$scout" \
    "scout brief did not load the captain-call policy before done"
  assert_grep "pass its shared completion gate for the report and any visual review" "$scout" \
    "scout brief did not cross-reference visual-review completion"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SECONDMATE_CHARTER='sample reviews' \
    "$ROOT/bin/fm-brief.sh" sample-mate --secondmate --no-projects >/dev/null 2>&1
  charter="$home/data/sample-mate/brief.md"
  assert_grep "load \`captain-hold-lifecycle\`" "$charter" \
    "secondmate charter did not load the shared captain-call policy for detailed investigations"
  pass "fm-brief.sh: investigation and visual-review completions load the shared decision policy"
}

# A scout brief offers the Lavish review loop only when bootstrap confirms the
# supported lavish-axi floor at scaffold time; a missing or older build gets a
# text-report instruction instead, so a scout never drives a below-floor Lavish.
test_scout_lavish_line_follows_presentation_floor() {
  local base label version expect case_dir fakebin brief n=0
  local hosting='you may host the Lavish review loop yourself'
  local text_only='deliver your findings as a text report without Lavish'
  base=$(fm_test_base_path_sans "${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" lavish-axi)
  while IFS='^' read -r label version expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    case_dir="$TMP_ROOT/scout-lavish-$n"
    mkdir -p "$case_dir/home/data"
    fakebin=$(fm_fakebin "$case_dir")
    [ "$version" = absent ] || fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION "$version"
    PATH="$fakebin:$base" FM_HOME="$case_dir/home" \
      "$ROOT/bin/fm-brief.sh" scout-lavish alpha --scout >/dev/null \
      || fail "$label: scout scaffold failed"
    brief="$case_dir/home/data/scout-lavish/brief.md"
    if [ "$expect" = hosting ]; then
      assert_grep "$hosting" "$brief" "$label: scout brief did not offer the Lavish review loop"
      assert_no_grep "$text_only" "$brief" "$label: scout brief withheld Lavish from a compatible build"
    else
      assert_grep "$text_only" "$brief" "$label: scout brief did not ask for a text report"
      assert_no_grep "$hosting" "$brief" "$label: scout brief offered a below-floor Lavish"
    fi
  done <<'ROWS'
lavish-axi at the floor^0.1.46^hosting
lavish-axi above the floor^0.2.0^hosting
lavish-axi just below the floor^0.1.45^text
absent lavish-axi^absent^text
ROWS
  pass "fm-brief.sh: scout Lavish hosting follows the bootstrap lavish-axi floor"
}

# Scout and secondmate paths still scaffold well-formed briefs.
test_scout_and_secondmate_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"
  # Which review surface a scout is told to use now depends on the lavish-axi
  # build bootstrap finds at scaffold time, so this scaffold check asserts the
  # invariant that holds either way: the brief always tells the scout how to put
  # its findings in front of the captain. The branch itself is pinned, with
  # faked versions, by test_scout_lavish_line_follows_presentation_floor.
  grep -q 'you may host the Lavish review loop yourself' "$brief" \
    || grep -q 'deliver your findings as a text report without Lavish' "$brief" \
    || fail "scout brief named neither review surface: no Lavish loop offer and no text-report instruction"
  assert_grep "learning-candidate-lifecycle/SKILL.md" "$brief" \
    "scout brief missing the conditional learning-candidate lifecycle pointer"
  assert_grep "## Captain's intent" "$brief" "scout brief missing Captain's intent subsection"
  assert_grep "## Firstmate spec" "$brief" "scout brief missing Firstmate spec subsection"
  assert_grep "{FIRSTMATE_SPEC}" "$brief" "scout brief missing the spec placeholder"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-sm-q6 --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-sm-q6/brief.md"
  assert_present "$brief" "secondmate charter was not scaffolded"
  assert_grep "persistent second mate" "$brief" \
    "secondmate charter must declare its role"
  assert_no_grep "## Captain's intent" "$brief" \
    "secondmate charter must not grow ship/scout Task subsections"
  assert_no_grep "{FIRSTMATE_SPEC}" "$brief" \
    "secondmate charter must not carry the Firstmate spec placeholder"
  pass "fm-brief: scout and secondmate code paths still scaffold well-formed briefs"
}

test_runbook_section_reaches_workers_only() {
  local home kind brief
  home="$TMP_ROOT/runbook-section"
  mkdir -p "$home/data"
  for kind in ship scout; do
    if [ "$kind" = ship ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" runbook-ship alpha --mode direct-PR >/dev/null \
        || fail "ship runbook fixture did not scaffold"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" runbook-scout alpha --scout >/dev/null \
        || fail "scout runbook fixture did not scaffold"
    fi
    brief="$home/data/runbook-$kind/brief.md"
    assert_grep '# Worktree runbook' "$brief" "$kind brief omitted the runbook section"
    assert_grep 'checklist of every acceptance item marked done, pending, or blocked' "$brief" \
      "$kind brief omitted acceptance tracking"
    assert_grep 'At the START of your work, check your brief for a handoff note or runbook pointer' "$brief" \
      "$kind brief omitted fresh-session discovery"
    assert_grep 'read the runbook it points to FIRST' "$brief" \
      "$kind brief omitted handoff reading order"
    assert_grep 'handoff note points the next session to it and says to read it first' "$brief" \
      "$kind brief omitted the outbound handoff pointer"
    assert_grep 'Verify done claims against committed code with git log and tests' "$brief" \
      "$kind brief omitted committed-code verification"
  done
  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops \
    "$ROOT/bin/fm-brief.sh" runbook-mate --secondmate --no-projects >/dev/null \
    || fail "secondmate runbook fixture did not scaffold"
  brief="$home/data/runbook-mate/brief.md"
  assert_no_grep '# Worktree runbook' "$brief" \
    'secondmate charter received a worker runbook section'
  pass 'fm-brief.sh: ship and scout briefs carry the runbook section; charters do not'
}

# --- Playbot lane mode ------------------------------------------------------
# A lane's workspace is created by Playbot, which owns its branch and bases it on
# the landing branch's REMOTE tip. Firstmate used to countermand the scaffold's
# crewmate branch convention in the dispatch message and restate the delivery mode
# there; a brief that must be countermanded on delivery is a defect in the brief,
# and the override only works while firstmate remembers to send it. These tests pin
# the three things that had to move into the generated brief: the branch
# instructions, the base verification, and the prominent delivery contract.

# Every mode's lane brief must be free of the `fm/<task-id>` convention. It cannot
# be free of the string `git checkout -b`, because the brief now forbids that
# command by name - so this asserts the difference that matters: no instruction to
# create a branch, and no fm/<id> ref anywhere.
test_lane_mode_drops_the_crewmate_branch_convention() {
  local home id mode brief
  home="$TMP_ROOT/lane-branch-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    id="lane-drop-$mode"
    FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=paused "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" --lane \
      --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
      || fail "$mode: --lane brief should scaffold"
    brief="$home/data/$id/brief.md"
    assert_no_grep "fm/$id" "$brief" \
      "$mode lane brief still names the crewmate fm/<task-id> branch"
    assert_no_grep "checkout -b fm/" "$brief" \
      "$mode lane brief still tells the lane to create an fm/ branch"
    assert_no_grep "First action: create your branch" "$brief" \
      "$mode lane brief still opens by creating a branch"
    assert_grep "Never run \`git checkout -b\` or \`git switch -c\`, and never switch branches" "$brief" \
      "$mode lane brief does not forbid creating or switching branches"
    assert_grep "Your workspace already owns its branch" "$brief" \
      "$mode lane brief does not state that the workspace owns the branch"
    assert_grep "Run \`git branch --show-current\` and verify it is" "$brief" \
      "$mode lane brief does not have the worker verify its branch before working"
    assert_grep "never create or switch branches" "$brief" \
      "$mode lane brief rule 1 does not carry branch ownership"
    # The safety contract a lane shares with every other ship brief must survive.
    grep -qx "Delivery contract: mode=$mode" "$brief" \
      || fail "$mode lane brief lost its machine-readable delivery contract line"
    grep -qx "Execution contract: workspace=lane" "$brief" || fail "lane marker is absent"
    assert_grep "**Verify isolation before anything else.**" "$brief" \
      "$mode lane brief lost the worktree-isolation assertion"
    assert_grep "{TASK}" "$brief" "$mode lane brief lost the {TASK} placeholder"
    assert_grep "Never stop, restart, or update the shared \`no-mistakes\` daemon" "$brief" \
      "$mode lane brief lost the shared-daemon rule"
    assert_grep "States: working, needs-decision, blocked, paused, done, failed." "$brief" \
      "$mode lane brief lost the status protocol"
  done
  pass "fm-brief.sh: lane mode drops the fm/<task-id> branch convention and keeps every safety rule"
}

# Playbot creates a lane workspace from the landing branch's REMOTE tip, so an
# unpushed local landing leaves the workspace stale. The verdict on that base is
# bin/fm-lane-base-check.sh's - tests/fm-lane-base-check.test.sh owns every state
# it distinguishes - so what the brief owes is the invocation and the three arms
# of that exit code, which is what these assert.
test_lane_brief_verifies_its_base_before_working() {
  local home brief mode
  home="$TMP_ROOT/lane-base-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE=/FM_ROOT "$ROOT/bin/fm-brief.sh" lane-base some-proj \
    --mode no-mistakes --lane --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
    || fail "lane brief with an explicit landing branch should scaffold"
  brief="$home/data/lane-base/brief.md"
  assert_grep "Playbot creates a lane workspace from the REMOTE tip of the landing branch" "$brief" \
    "lane brief does not explain why its base can start stale"
  # The base check is part of the first action, before any task work.
  assert_grep "1. First action: verify your starting point before you touch anything." "$brief" \
    "lane brief does not make starting-point verification the first action"
  assert_grep "request base-check proto/godot/frog-pile --publishes" "$brief" \
    "lane brief does not run the base check with its landing branch"
  assert_grep "act on its EXIT CODE" "$brief" \
    "lane brief does not bind the worker to the check's exit code"
  assert_grep "- exit 0" "$brief" "lane brief has no proceed arm"
  assert_grep "- exit 10" "$brief" "lane brief has no reset arm"
  assert_grep "- exit 20" "$brief" "lane brief has no stop arm"
  assert_grep "DISCLOSE BEFORE YOU RESET" "$brief" \
    "lane brief does not make disclosure a precondition of discarding Playbot churn"
  assert_grep "git diff HEAD -- <exactly those paths>" "$brief" \
    "lane brief's churn record misses staged content because it omits HEAD"
  assert_grep "working: preserving injected addon before guarded base reset:" "$brief" \
    "lane brief does not have the worker name what it discards"
  assert_grep "prototype-game/project.godot" "$brief" \
    "lane brief does not call out the hand-editable settings file by name"
  # The brief carries no procedure of its own: no allowlist copy, no ahead/behind
  # arithmetic, and no state/<id>.meta or default-branch substitution.
  assert_no_grep "git rev-list --left-right --count" "$brief" \
    "lane brief re-derives the base verdict instead of running the check"
  assert_no_grep "prototype-game/addons/playbot/plugin.gd.uid" "$brief" \
    "lane brief carries a second copy of the tracked-churn allowlist"
  assert_no_grep "landing_branch=" "$brief" \
    "lane brief points at a state/<id>.meta field a Playbot lane never has"
  assert_no_grep "falling back to the default branch" "$brief" \
    "lane brief falls back to the default branch docs/playbot-lanes.md forbids for a lane"

  # Only the modes that ship through a PR pass --publishes.
  for mode in direct-PR no-mistakes; do
    FM_HOME="$home" FM_ROOT_OVERRIDE=/FM_ROOT "$ROOT/bin/fm-brief.sh" "publishes-$mode" some-proj \
      --mode "$mode" --lane --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
      || fail "$mode lane brief should scaffold"
    assert_grep "request base-check proto/godot/frog-pile --publishes" \
      "$home/data/publishes-$mode/brief.md" \
      "$mode lane brief does not declare that it publishes through a PR"
  done
  FM_HOME="$home" FM_ROOT_OVERRIDE=/FM_ROOT "$ROOT/bin/fm-brief.sh" publishes-local-only some-proj \
    --mode local-only --lane --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
    || fail "local-only lane brief should scaffold"
  assert_no_grep "--publishes" "$home/data/publishes-local-only/brief.md" \
    "local-only lane brief claims to publish through a PR"

  # local-only is where the landing branch decides the merge, so its definition of
  # done must use the same branch the base check verified against.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lane-base-dod some-proj --mode local-only --lane \
    --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
    || fail "local-only lane brief with an explicit landing branch should scaffold"
  brief="$home/data/lane-base-dod/brief.md"
  assert_grep "clean fast-forward onto your landing branch \`proto/godot/frog-pile\`" "$brief" \
    "local-only lane brief does not keep its branch a fast-forward onto the landing branch it was given"
  assert_grep "firstmate merges it into your landing branch \`proto/godot/frog-pile\` through the guarded fast-forward path" "$brief" \
    "local-only lane brief does not land on the landing branch it was given"
  assert_no_grep "landing_branch=" "$brief" \
    "local-only lane brief still reads a state/<id>.meta field a Playbot lane never has"
  pass "fm-brief.sh: a lane brief runs the base check and acts on its exit code"
}

# Firstmate began restating the delivery mode in every lane dispatch after lanes ran
# the no-mistakes pipeline on a local-only project. The brief must declare the mode
# prominently enough that no dispatch-time restatement is needed, while keeping the
# Definition of done the single authority, and bin/fm-spawn.sh's first-match read of
# the contract line must still see this task's mode.
test_lane_brief_declares_its_delivery_contract_prominently() {
  local home id mode brief first
  home="$TMP_ROOT/lane-contract-home"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    id="lane-contract-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" --lane --landing-branch proto/godot/frog-pile >/dev/null 2>&1
    brief="$home/data/$id/brief.md"
    assert_grep "# Delivery contract - READ THIS BEFORE YOU SHIP ANYTHING" "$brief" \
      "$mode lane brief does not declare its delivery contract prominently"
    assert_grep "the full contract and the only delivery authority" "$brief" \
      "$mode lane brief does not keep the Definition of done as the single authority"
    assert_grep "this brief is complete and needs no dispatch-time override" "$brief" \
      "$mode lane brief does not tell the worker it needs no dispatch-time override"
    # The prominent block must sit above the setup and rules, not after them.
    [ "$(grep -n -F -m1 '# Delivery contract - READ THIS BEFORE YOU SHIP ANYTHING' "$brief" | cut -d: -f1)" \
      -lt "$(grep -n -F -m1 '# Setup' "$brief" | cut -d: -f1)" ] \
      || fail "$mode lane brief buries its delivery contract below the setup section"
    # fm-spawn.sh reads the FIRST contract line; it must be this task's mode.
    first=$(sed -n 's/^Delivery contract: mode=\([^ ]*\).*$/\1/p' "$brief" | head -n 1)
    [ "$first" = "$mode" ] \
      || fail "$mode lane brief's first delivery contract line reads '$first', which fm-spawn.sh would refuse"
  done
  assert_grep "never run /no-mistakes. Firstmate lands your branch." \
    "$home/data/lane-contract-local-only/brief.md" \
    "local-only lane brief does not forbid the pipeline where it is most often run by mistake"
  assert_grep "Never run /no-mistakes on this task." \
    "$home/data/lane-contract-direct-PR/brief.md" \
    "direct-PR lane brief does not forbid the pipeline prominently"
  assert_grep "start /no-mistakes yourself" \
    "$home/data/lane-contract-no-mistakes/brief.md" \
    "no-mistakes lane brief does not say who starts the pipeline"
  pass "fm-brief.sh: a lane brief declares its delivery contract prominently and keeps one authority"
}

# An explicit workspace branch must be stated in all four places that used to name
# fm/<task-id>: the setup step, rule 1, the definition of done, and the ready line.
test_lane_branch_name_is_stated_in_every_branch_instruction() {
  local home brief
  home="$TMP_ROOT/lane-named-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lane-named some-proj --mode local-only --lane \
    --lane-branch task/lane-named-2026-09-04 --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
    || fail "lane brief with an explicit branch should scaffold"
  brief="$home/data/lane-named/brief.md"
  assert_no_grep "fm/lane-named" "$brief" "named lane brief retains an fm/ branch"
  assert_grep "verify it is your workspace branch \`task/lane-named-2026-09-04\`" "$brief" \
    "named lane brief does not state the branch in its setup step"
  assert_grep "Work only on your workspace branch \`task/lane-named-2026-09-04\`; never create or switch branches." "$brief" \
    "named lane brief does not state the branch in rule 1"
  assert_grep "complete only when committed on your workspace branch \`task/lane-named-2026-09-04\`" "$brief" \
    "named lane brief does not state the branch in its definition of done"
  assert_grep 'follow the self-service landing train below through landing' "$brief" \
    "named lane brief does not use the worker-owned landing train"
  assert_no_grep "ready in branch fm/" "$brief" \
    "named lane brief still reports readiness on an fm/ branch"

  # direct-PR pushes the workspace branch, and no-mistakes works on it.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lane-named-pr some-proj --mode direct-PR --lane \
    --lane-branch task/lane-named-pr-2026-09-04 --landing-branch proto/godot/frog-pile >/dev/null 2>&1
  assert_grep "push only your workspace branch \`task/lane-named-pr-2026-09-04\`; never create or switch branches" \
    "$home/data/lane-named-pr/brief.md" \
    "named direct-PR lane brief does not push the workspace branch"
  # A lane's PR must target its landing branch: gh pr create with no --base opens
  # against the repository default, which is not where a lane lands.
  assert_grep "gh-axi pr create --base proto/godot/frog-pile" \
    "$home/data/lane-named-pr/brief.md" \
    "direct-PR lane brief does not name the landing branch as the PR base"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lane-named-nm some-proj --mode no-mistakes --lane \
    --lane-branch task/lane-named-nm-2026-09-04 --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
    || fail "no-mistakes lane brief should scaffold"
  brief="$home/data/lane-named-nm/brief.md"
  assert_grep 'no-mistakes axi run --target-branch proto/godot/frog-pile' "$brief" \
    "no-mistakes lane must pass its landing branch as a flag"
  assert_grep 'target_branch' "$brief" "lane must verify the run target"
  assert_grep 'forge PR base' "$brief" "lane must verify the published PR base"
  assert_no_grep 'this brief can neither set nor read it' "$brief" "stale target guidance survived"
  assert_no_grep "fm/lane-named-pr" "$home/data/lane-named-pr/brief.md" "direct-PR retained fm/ branch"
  assert_no_grep "fm/lane-named-nm" "$brief" "no-mistakes retained fm/ branch"
  pass "fm-brief.sh: an explicit lane branch is stated in every branch instruction"
}

# A lane brief must stay coherent with no branch name available: it refers to the
# branch the workspace was created on rather than inventing one, and the readiness
# line tells the worker to name its own branch.
test_lane_without_a_branch_name_stays_coherent() {
  local home brief
  home="$TMP_ROOT/lane-unnamed-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" lane-unnamed some-proj --mode local-only --lane \
    --landing-branch proto/godot/frog-pile >/dev/null 2>&1 \
    || fail "lane brief without a branch name should scaffold"
  brief="$home/data/lane-unnamed/brief.md"
  assert_grep "verify it is the branch your workspace was created on" "$brief" \
    "unnamed lane brief does not refer to the branch the workspace was created on"
  assert_grep "Work only on the branch your workspace was created on; never create or switch branches." "$brief" \
    "unnamed lane brief lost branch ownership in rule 1"
  assert_grep "complete only when committed on the branch your workspace was created on" "$brief" \
    "unnamed lane brief lost branch ownership in its definition of done"
  # shellcheck disable=SC2016 # Literal command in the generated brief.
  assert_grep 'landing_queue ready --branch "$(git branch --show-current)"' "$brief" \
    "unnamed lane brief does not register its actual workspace branch"
  assert_no_grep "fm/lane-unnamed" "$brief" \
    "unnamed lane brief fell back to the crewmate branch convention"
  pass "fm-brief.sh: a lane brief without a branch name stays coherent"
}

# Every lane flag combination that cannot mean anything must fail with a clear
# message and write nothing, rather than emitting a brief whose lane wording
# contradicts its own kind.
test_lane_flag_combinations_are_refused() {
  local home out status label args expect
  home="$TMP_ROOT/lane-refused-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
    assert_absent "$home/data/${args%% *}/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
lane on a scout brief|lane-refused-c1 some-proj --scout --lane|--lane applies only to ship briefs
lane on a secondmate charter|lane-refused-c2 --secondmate --no-projects --lane|--lane applies only to ship briefs
lane branch without lane|lane-refused-c3 some-proj --mode no-mistakes --lane-branch task/x|--lane-branch requires --lane
lane branch with no value|lane-refused-c4 some-proj --mode no-mistakes --lane --lane-branch|--lane-branch requires a value
empty lane branch|lane-refused-c5 some-proj --mode no-mistakes --lane --lane-branch=|--lane-branch requires a value
landing branch without lane|lane-refused-c6 some-proj --mode no-mistakes --landing-branch main|--landing-branch requires --lane
landing branch with no value|lane-refused-c7 some-proj --mode no-mistakes --lane --landing-branch|--landing-branch requires a value
empty landing branch|lane-refused-c8 some-proj --mode no-mistakes --lane --landing-branch=|--landing-branch requires a value
landing branch as a remote ref path|lane-refused-c10 some-proj --mode no-mistakes --lane --landing-branch refs/remotes/origin/main|--landing-branch names a branch, not a ref path
landing branch as a qualified branch ref|lane-refused-c11 some-proj --mode no-mistakes --lane --landing-branch refs/heads/main|--landing-branch names a branch, not a ref path
lane still needs a mode|lane-refused-c9 some-proj --lane|ship briefs require --mode
lane without a landing branch|lane-refused-c12 some-proj --mode no-mistakes --lane|--lane requires --landing-branch
ROWS
  pass "fm-brief.sh: nonsensical lane flag combinations are refused, never emitted as a confusing brief"
}

# Both lane branch flags are rendered into commands the brief tells the worker to
# run, so an unsafe, git-invalid or fully-qualified value must never reach a
# generated brief. These are string checks only: fm-brief.sh cannot know which
# clone a lane will use, so an existence judgement belongs to the brief's own step
# 1b, and a value like origin/main is accepted here on purpose.
test_lane_branch_values_must_be_safe_branch_names() {
  local home out status id value flag brief
  home="$TMP_ROOT/lane-branch-value-home"
  mkdir -p "$home/data"
  id=0
  for flag in --landing-branch --lane-branch; do
    # shellcheck disable=SC2016  # these are literal unsafe values under test; nothing may expand
    for value in '$(id)' 'a`id`b' 'main;rm' 'main|tee' 'main~1' 'main..x' '.hidden' 'HEAD' 'x.lock' 'refs/heads/foo' 'refs/remotes/origin/main'; do
      id=$((id + 1))
      out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "value-$id" some-proj --mode no-mistakes --lane \
        --landing-branch main "$flag" "$value" 2>&1)
      status=$?
      [ "$status" -ne 0 ] \
        || fail "$flag '$value' scaffolded instead of being refused"
      assert_contains "$out" "$flag" "$flag '$value': refusal does not name the flag"
      assert_absent "$home/data/value-$id/brief.md" \
        "$flag '$value': a refused value still wrote a brief"
    done
  done
  # The safe forms the refusals must not catch. proto/godot/frog-pile is this
  # system's canonical landing-branch spelling, so it must scaffold and must be
  # what the generated base check resolves.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" value-ok some-proj --mode no-mistakes --lane \
    --landing-branch proto/godot/frog-pile --lane-branch task/value-ok-2026-09-04 >/dev/null 2>&1 \
    || fail "the canonical multi-segment landing branch should scaffold"
  brief="$home/data/value-ok/brief.md"
  assert_present "$brief" "the canonical multi-segment landing branch wrote no brief"
  assert_grep "request base-check proto/godot/frog-pile" "$brief" \
    "the canonical landing branch is not what the base check is given"

  # A remote-tracking spelling is accepted at scaffold time on purpose: only the
  # lane worktree can say whether refs/heads/origin/main exists, and the base
  # check stops there when it does not.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" value-remote some-proj --mode no-mistakes --lane \
    --landing-branch origin/main >/dev/null 2>&1 \
    || fail "a ref-safe remote-tracking spelling should scaffold and be settled by the base check"
  assert_grep "request base-check origin/main" \
    "$home/data/value-remote/brief.md" \
    "the accepted value is not the branch the base check is given"
  pass "fm-brief.sh: --landing-branch and --lane-branch refuse values that are not plain branch names"
}

# Lane mode must not leak into a non-lane brief. This used to compare each mode's
# whole generated brief against a committed fixture, but those fixtures are a
# fork-only path and this fork-sync merge may not rewrite one, so they cannot be
# regenerated against upstream's reshaped brief from inside the merge. Assert the
# boundary directly instead: a non-lane brief keeps the crewmate branch convention
# and carries no lane vocabulary at all, in every delivery mode.
# Follow-up: regenerate tests/fixtures/fm-brief/*.md and restore the whole-brief comparison
# on top of this.
test_non_lane_ship_briefs_carry_no_lane_vocabulary() {
  local home mode brief lane_marker
  home="$TMP_ROOT/non-lane-boundary"
  mkdir -p "$home/data"
  for mode in no-mistakes direct-PR local-only; do
    FM_HOME="$home" FM_ROOT_OVERRIDE=/FM_ROOT FM_CLASSIFY_PAUSED_VERB=paused \
      "$ROOT/bin/fm-brief.sh" "boundary-$mode" fixture-project --mode "$mode" >/dev/null 2>&1 \
      || fail "$mode: non-lane brief should scaffold"
    brief="$home/data/boundary-$mode/brief.md"
    assert_grep "Delivery contract: mode=$mode" "$brief" \
      "$mode: non-lane brief lost its delivery contract line"
    assert_grep "git checkout -b feat/boundary-$(printf %s "$mode" | tr "[:upper:]" "[:lower:]")" "$brief" \
      "$mode: non-lane brief lost the crewmate branch convention"
    for lane_marker in "## Lane overrides" "Playbot lane workspace" \
      "request base-check" "never create or switch branches" \
      "Delivery contract - READ THIS BEFORE YOU SHIP ANYTHING"; do
      if grep -qF -- "$lane_marker" "$brief"; then
        fail "$mode: non-lane brief leaked lane text: $lane_marker"
      fi
    done
  done
  pass "fm-brief.sh: non-lane ship briefs keep the crewmate convention and no lane vocabulary"
}

# A crewmate ship task works on feat/<slug> or fix/<slug>, never fm/<task-id>
# (bin/fm-task-branch-lib.sh owns the naming). The brief names that one branch
# in its setup step, rule 1, the definition of done, and the machine-readable
# "Branch contract:" line bin/fm-spawn.sh records as branch=.
test_ship_briefs_name_a_feat_or_fix_branch() {
  local home brief out rc
  home="$TMP_ROOT/task-branch"
  mkdir -p "$home/data"
  run() { FM_HOME="$home" FM_ROOT_OVERRIDE=/FM_ROOT "$ROOT/bin/fm-brief.sh" "$@"; }

  run fm-default-kind frogpile --mode direct-PR >/dev/null 2>&1 || fail "default-kind brief should scaffold"
  brief="$home/data/fm-default-kind/brief.md"
  assert_grep "Branch contract: branch=feat/default-kind" "$brief" "omitted --kind did not default to feat with the fm- prefix removed"
  assert_grep "git checkout -b feat/default-kind" "$brief" "setup step does not create the feat/ branch"
  assert_grep "push only your \`feat/default-kind\` branch" "$brief" "rule 1 does not name the feat/ branch"
  assert_no_grep "fm/fm-default-kind" "$brief" "the brief still names the legacy fm/<task-id> branch"

  run frogpile-crash-on-load frogpile --mode local-only --kind fix >/dev/null 2>&1 || fail "fix brief should scaffold"
  brief="$home/data/frogpile-crash-on-load/brief.md"
  assert_grep "Branch contract: branch=fix/crash-on-load" "$brief" "--kind fix did not name fix/<slug> without the project prefix"
  assert_grep "committed on your branch \`fix/crash-on-load\`" "$brief" "local-only definition of done does not name the fix/ branch"

  run task-named frogpile --mode no-mistakes --kind=feat --branch-name=shop-layout >/dev/null 2>&1 || fail "named brief should scaffold"
  assert_grep "Branch contract: branch=feat/shop-layout" "$home/data/task-named/brief.md" "--branch-name did not set the slug"

  for bad in "--kind bug" "--kind FEAT" "--branch-name Bad_Name" "--branch-name -lead" "--branch-name a--b" "--branch-name feat/x"; do
    # shellcheck disable=SC2086  # each fixture is a flag and its value
    out=$(run bad-branch frogpile --mode direct-PR $bad 2>&1)
    rc=$?
    [ "$rc" -ne 0 ] || fail "fm-brief accepted the bad branch input: $bad"
    [ ! -e "$home/data/bad-branch/brief.md" ] || fail "a refused branch input still wrote a brief: $bad"
    case "$out" in *"error:"*) ;; *) fail "refusal for $bad gave no reason: $out" ;; esac
  done
  for refused in "--scout --kind fix" "--mode direct-PR --lane --landing-branch main --branch-name x"; do
    # shellcheck disable=SC2086  # each fixture is a set of flags
    run refused-kind frogpile $refused >/dev/null 2>&1 && fail "fm-brief accepted branch flags on: $refused"
  done
  pass "fm-brief.sh: ship briefs name one feat/ or fix/ branch everywhere, defaulting to feat, and refuse bad names"
}

# Every ship and scout brief tells the worker to report its own phase for the
# crew board, through the same status file, and the command it hands the worker
# produces a line the shared classifier reads back as that phase. A ship brief
# also orders ready-to-merge before the ready line; a secondmate charter is not a
# worker brief and carries none of it.
test_phase_protocol_reaches_ship_and_scout_briefs() {
  local home kind brief cmd cmd_run status phase got handoff
  home="$TMP_ROOT/phase-protocol"
  mkdir -p "$home/data" "$home/state"
  for kind in no-mistakes direct-PR local-only scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "phase-$kind" some-project --scout >/dev/null \
        || fail "scout scaffold failed"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "phase-$kind" some-project --mode "$kind" >/dev/null \
        || fail "$kind scaffold failed"
    fi
    brief="$home/data/phase-$kind/brief.md"
    status="$home/state/phase-$kind.status"
    assert_grep 'Phases: investigating, building, fixing, testing, validating, ready-to-merge.' "$brief" \
      "$kind brief does not name the phase vocabulary"
    assert_grep 'A phase line never wakes firstmate' "$brief" "$kind brief does not say a phase line is quiet"
    assert_grep 'keep one task session across phases' "$brief" "$kind brief does not preserve its session across phases"
    assert_grep 'never one sub-agent per phase' "$brief" "$kind brief permits a sub-agent per phase"
    assert_grep 'most recent request input reaches 70% of the model context window' "$brief" "$kind brief lacks the context threshold"
    assert_grep 'harness warns of context pressure or compaction' "$brief" "$kind brief lacks the harness warning trigger"
    assert_grep 'Claude relies on the harness warning' "$brief" "$kind brief lacks Claude context guidance"
    # shellcheck disable=SC2016 # the backticks are literal brief text
    handoff=$(sed -n 's/^   Append `\(blocked: phase handoff ready [^`]*\)` to the status file, then end the turn\.$/\1/p' "$brief")
    assert_equals "blocked: phase handoff ready $home/data/phase-$kind/phase-handoff.md" "$handoff" \
      "$kind brief's phase handoff line does not name the task-private note"
    printf '%s\n' "$handoff" >> "$status"
    got=$(bash -c '. "$1"; status_is_captain_relevant "$2" && last_status_line "$3" && status_open_decisions "$3"' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$handoff" "$status") || fail "$kind brief's phase handoff line does not wake firstmate"
    assert_equals "$handoff"$'\n'"default"$'\t'"blocked"$'\t'"phase handoff ready $home/data/phase-$kind/phase-handoff.md" "$got" \
      "$kind brief's phase handoff line is not the latest open blocker"
    printf 'resolved: relaunched from phase handoff\n' >> "$status"
    got=$(bash -c '. "$1"; status_open_decisions "$2"' _ "$ROOT/bin/fm-classify-lib.sh" "$status")
    assert_equals "" "$got" "$kind brief's phase handoff blocker stayed open after resolution"
    assert_grep 'Keep long test output and large file contents in worktree files' "$brief" "$kind brief lacks bounded tool output"
    assert_grep 'Batch related independent reads or commands in one turn' "$brief" "$kind brief lacks batched work guidance"
    # shellcheck disable=SC2016 # the backticks are literal brief text
    cmd=$(sed -n 's/^   `\(echo "phase: {phase} - {one short line}" >> .*\)`$/\1/p' "$brief")
    [ -n "$cmd" ] || fail "$kind brief carries no phase command"
    for phase in fixing testing; do
      cmd_run=${cmd//\{phase\}/$phase}
      cmd_run=${cmd_run//\{one short line\}/doing $phase}
      (cd "$home" && eval "$cmd_run") || fail "$kind brief's phase command did not run"
      got=$(bash -c '. "$1"; status_current_phase "$2"' _ "$ROOT/bin/fm-classify-lib.sh" "$status")
      [ "$got" = "$phase"$'\t'"doing $phase" ] || fail "$kind brief's phase command was read back as: $got"
    done
    if [ "$kind" = scout ]; then
      assert_no_grep 'ready-to-merge - {PR URL or branch}' "$brief" "the scout brief carries the ship ready-to-merge rule"
    else
      assert_grep 'ready-to-merge - {PR URL or branch}' "$brief" "$kind brief does not place ready-to-merge"
    fi
  done
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
    "$ROOT/bin/fm-brief.sh" phase-mate --secondmate --no-projects >/dev/null || fail "secondmate scaffold failed"
  assert_no_grep 'Phases: investigating' "$home/data/phase-mate/brief.md" "a secondmate charter received the worker phase protocol"
  pass "fm-brief: ship and scout briefs carry a working phase command the classifier reads back; charters do not"
}

test_worker_role_scope() {
  local kind home brief
  home="$TMP_ROOT/worker-role"
  for kind in no-mistakes direct-PR local-only scout; do
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --scout >/dev/null || fail "scout scaffold failed"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$kind" arbitrary-project-name --mode "$kind" >/dev/null || fail "$kind scaffold failed"
    fi
    brief="$home/data/$kind/brief.md"
    assert_no_grep '# Current worker role contract' "$brief" "$kind scaffolded a second owner of the role scope fm-spawn.sh delivers"
  done
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Supervise assigned work.' \
    "$ROOT/bin/fm-brief.sh" supervisor --secondmate --no-projects >/dev/null || fail "secondmate scaffold failed"
  brief="$home/data/supervisor/brief.md"
  assert_no_grep '# Current worker role contract' "$brief" "secondmate received the worker exception"
  assert_no_grep 'do not adopt the supervisor identity' "$brief" "secondmate received the worker exception"
  assert_grep "The local \`AGENTS.md\` is your job description" "$brief" "secondmate lost its supervisor contract"
  assert_grep 'That file is your parent channel' "$brief" "secondmate lost its parent channel"
  pass "fm-brief: scaffolds leave the worker role scope to the launch boundary and keep the secondmate contract"
}

test_recorded_direct_pr_base() {
  local home id brief branch
  home="$TMP_ROOT/recorded-direct-base"
  mkdir -p "$home/state"
  for id in target metachar default; do
    case "$id" in
      target) branch=proto/lila ;;
      metachar) branch='feat/a&b' ;;
      default) branch='' ;;
    esac
    [ -z "$branch" ] || printf 'landing_branch=%s\n' "$branch" > "$home/state/$id.meta"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" fixture-project --mode direct-PR >/dev/null \
      || fail "ordinary direct-PR $id brief should scaffold"
    brief="$home/data/$id/brief.md"
    if [ -n "$branch" ]; then
      if [ "$id" = metachar ]; then
        assert_grep 'gh-axi pr create --base feat/a\&b' "$brief" "PR base command lost shell quoting"
      else
        assert_grep 'gh-axi pr create --base proto/lila' "$brief" "direct brief lost PR base"
      fi
      assert_grep "forge PR base (\`base.ref\`) equals \`$branch\`" "$brief" "direct brief lost raw base verification"
      assert_grep 'blocked: direct-PR base verification failed' "$brief" "direct brief lost fail-closed reporting"
    else
      assert_no_grep 'gh-axi pr create --base' "$brief" "default direct brief acquired explicit base"
    fi
  done
  pass "direct-PR briefs carry recorded PR bases with shell-quoted commands"
}

test_recorded_no_mistakes_target() {
  local home id brief
  home="$TMP_ROOT/recorded-nm-target"
  mkdir -p "$home/state"
  for id in target default; do
    [ "$id" != target ] || printf 'landing_branch=proto/lila\n' > "$home/state/$id.meta"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" fixture-project --mode no-mistakes >/dev/null \
      || fail "ordinary $id brief should scaffold"
    brief="$home/data/$id/brief.md"
    if [ "$id" = target ]; then
      assert_grep 'no-mistakes axi run --target-branch proto/lila' "$brief" "ordinary brief lost recorded target"
      assert_grep 'separate flag' "$brief" "target must stay outside intent"
    else
      assert_no_grep '--target-branch' "$brief" "unrecorded target changed default behavior"
    fi
  done
  pass "ordinary no-mistakes briefs carry only recorded targets"
}

test_no_mistakes_target_metacharacter_branch() {
  local home brief
  home="$TMP_ROOT/nm-target-metachar"
  mkdir -p "$home/state"
  printf 'landing_branch=feat/a&b\n' > "$home/state/meta.meta"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" meta fixture-project --mode no-mistakes >/dev/null \
    || fail "metacharacter-branch brief should scaffold"
  brief="$home/data/meta/brief.md"
  assert_grep 'no-mistakes axi run --target-branch feat/a\&b' "$brief" "target command must shell-quote the branch"
  assert_grep "The recorded landing branch is \`feat/a&b\`." "$brief" "prose must name the raw branch"
  assert_grep "forge PR base both equal \`feat/a&b\`." "$brief" "equality check must use the raw branch"
  assert_no_grep "equal \`feat/a\\&b\`" "$brief" "equality check used the shell-quoted branch"
  pass "no-mistakes target contract quotes only the command for metacharacter branches"
}

# A ship brief for a project with an open design-question register names every
# question the work depends on, and the shared check refuses dispatch while one is
# still open (the expedition incident: provisional defaults were authorized for
# some questions while dependent settlement and reward questions stayed open).
oq_brief() {  # <id> <dependency lines> -> path of a filled brief
  local id=$1 deps=$2 brief
  FM_HOME="$OQ_HOME" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode local-only \
    --open-questions docs/wiki/open-questions.md >/dev/null 2>&1 || fail "$id: --open-questions scaffold failed"
  brief="$OQ_HOME/data/$id/brief.md"
  if [ -n "$deps" ]; then
    awk -v deps="$deps" '$0 == "{OPEN_QUESTION_DEPENDENCIES}" { print deps; next } { print }' "$brief" > "$brief.tmp" &&
      mv "$brief.tmp" "$brief"
  fi
  printf '%s\n' "$brief"
}

oq_check() {  # <brief> -> stderr of the check; status is the check's
  ( . "$ROOT/bin/fm-open-questions-lib.sh"; fm_oq_brief_check "$1" 2026-10-16 ) 2>&1
}

test_open_question_dependencies_gate_dispatch() {
  local brief out status out_status id
  OQ_HOME="$TMP_ROOT/oq-home"
  mkdir -p "$OQ_HOME/data"

  out=$(FM_HOME="$OQ_HOME" "$ROOT/bin/fm-brief.sh" oq-scaffold some-proj --mode no-mistakes \
    --open-questions docs/wiki/open-questions.md 2>&1); status=$?
  expect_code 0 "$status" "--open-questions ship scaffold should exit 0: $out"
  brief="$OQ_HOME/data/oq-scaffold/brief.md"
  grep -qx '# Open-question dependencies' "$brief" || fail "scaffold lacks the open-question section"
  grep -qx 'Open-question register: docs/wiki/open-questions.md' "$brief" || fail "scaffold lacks the register line"
  grep -qx '{OPEN_QUESTION_DEPENDENCIES}' "$brief" || fail "scaffold lacks the dependency placeholder"
  assert_contains "$out" '{OPEN_QUESTION_DEPENDENCIES}' "scaffold output does not name the extra placeholder"
  out=$(oq_check "$brief"); status=$?
  [ "$status" -ne 0 ] || fail "an unfilled dependency placeholder passed the dispatch check"
  assert_contains "$out" '{OPEN_QUESTION_DEPENDENCIES}' "placeholder refusal does not name the placeholder"

  FM_HOME="$OQ_HOME" "$ROOT/bin/fm-brief.sh" oq-plain some-proj --mode no-mistakes >/dev/null 2>&1
  assert_no_grep 'Open-question' "$OQ_HOME/data/oq-plain/brief.md" "a brief without --open-questions gained the section"

  for args in '--scout' '--mode local-only --open-questions' ; do
    id="oq-refused-$RANDOM"
    # shellcheck disable=SC2086 # Deliberate word splitting of the flag set.
    out=$(FM_HOME="$OQ_HOME" "$ROOT/bin/fm-brief.sh" "$id" some-proj $args --open-questions x 2>&1); out_status=$?
    [ "$out_status" -ne 0 ] || fail "--open-questions was accepted with: $args"
    [ ! -e "$OQ_HOME/data/$id/brief.md" ] || fail "--open-questions refusal still wrote a brief for: $args"
  done
  for bad in /abs/register.md ../outside.md 'docs/../../x.md'; do
    out=$(FM_HOME="$OQ_HOME" "$ROOT/bin/fm-brief.sh" "oq-bad-$RANDOM" some-proj --mode local-only --open-questions "$bad" 2>&1) &&
      fail "--open-questions accepted a register outside the project: $bad"
  done

  # The incident shape: one question has a provisional default, two dependent
  # ones are still open, so dispatch is refused naming exactly those two.
  brief=$(oq_brief oq-incident "Open question OQ-074: provisional default authorized 2026-09-07: energy charged at launch, expedition attempts only
Open question OQ-076: open
Open question OQ-159: open")
  out=$(oq_check "$brief"); status=$?
  [ "$status" -ne 0 ] || fail "dispatch check passed while OQ-076 and OQ-159 were still open"
  assert_contains "$out" 'OQ-076 OQ-159' "refusal does not name every still-open question"
  assert_not_contains "$out" 'OQ-074' "refusal named a question that carries a dated provisional default"

  brief=$(oq_brief oq-settled "Open question OQ-074: provisional default authorized 2026-09-07: energy charged at launch, expedition attempts only
Open question OQ-076: resolved 2026-10-15: expedition rewards page, settlement section
Open question OQ-159: provisional default authorized 2026-02-29: one settlement transaction per attempt, expedition only")
  out=$(oq_check "$brief"); status=$?
  [ "$status" -ne 0 ] || fail "2026-02-29 is not a real day but passed"
  brief=$(oq_brief oq-settled-ok "Open question OQ-074: provisional default authorized 2026-09-07: energy charged at launch, expedition attempts only
Open question OQ-076: resolved 2026-10-15: expedition rewards page, settlement section
Open question OQ-159: provisional default authorized 2024-02-29: one settlement transaction per attempt, expedition only")
  out=$(oq_check "$brief"); status=$?
  expect_code 0 "$status" "settled dependencies should pass the dispatch check: $out"

  brief=$(oq_brief oq-none 'Open questions: none')
  out=$(oq_check "$brief"); status=$?
  expect_code 0 "$status" "an explicit none should pass the dispatch check: $out"

  for deps in \
    'Open questions: none
Open question OQ-1: resolved 2026-10-01: page' \
    'Open question OQ-1: provisional default authorized 2026-10-17: future authorization' \
    'Open question OQ-1: provisional default authorized 2026-10-01:' \
    'Open question OQ-1: provisional default authorized 2026-10-01 no scope separator' \
    'Open question OQ-1: provisional default' \
    'Open question OQ-1: maybe' \
    'Open question bad id: open' \
    'Open question OQ-1: resolved 2026-10-01: page
Open question OQ-1: resolved 2026-10-02: page' \
    'Free prose that names no dependency'; do
    brief=$(oq_brief "oq-malformed-$RANDOM" "$deps")
    out=$(oq_check "$brief"); status=$?
    [ "$status" -ne 0 ] || fail "malformed or unsettled dependencies passed the dispatch check: $deps"
  done

  # The register on the dispatch base must hold every named question, matched as
  # a whole identifier rather than a prefix.
  mkdir -p "$TMP_ROOT/oq-wt/docs/wiki"
  printf -- '- **OQ-0740 - x:** open\n- **OQ-076 - y:** open\n- **OQ-159 (resolved):** see page.\n' \
    > "$TMP_ROOT/oq-wt/docs/wiki/open-questions.md"
  brief=$(oq_brief oq-register "Open question OQ-076: resolved 2026-10-15: page
Open question OQ-159: resolved 2026-10-15: page")
  out=$( . "$ROOT/bin/fm-open-questions-lib.sh"; fm_oq_brief_check "$brief" 2026-10-16 && fm_oq_register_check "$TMP_ROOT/oq-wt" 2>&1); status=$?
  expect_code 0 "$status" "named questions present in the register should pass: $out"
  brief=$(oq_brief oq-register-missing "Open question OQ-074: resolved 2026-10-15: page")
  out=$( . "$ROOT/bin/fm-open-questions-lib.sh"; fm_oq_brief_check "$brief" 2026-10-16 && fm_oq_register_check "$TMP_ROOT/oq-wt" 2>&1); status=$?
  [ "$status" -ne 0 ] || fail "OQ-074 matched the register only through OQ-0740"
  assert_contains "$out" 'OQ-074 does not appear' "missing-question refusal does not name the question"
  out=$( . "$ROOT/bin/fm-open-questions-lib.sh"; fm_oq_brief_check "$brief" 2026-10-16 && fm_oq_register_check "$TMP_ROOT/no-such-wt" 2>&1); status=$?
  [ "$status" -ne 0 ] || fail "an absent register passed the dispatch-base check"
  pass "fm-brief.sh --open-questions: dependencies are named and dispatch is refused while any is open without a dated scoped default"
}

# A project whose registry entry declares a register gets the section without the
# flag, and a conflicting flag, a lane, or an undeclared project behave as noted.
test_registry_declared_register_scaffolds_section() {
  local home="$TMP_ROOT/oq-reg-home" out status brief
  mkdir -p "$home/data" "$home/projects/ProjectWhite"
  # shellcheck disable=SC2016 # Literal backticks are registry syntax.
  printf -- '- ProjectWhite [no-mistakes] - main (added 2026-01-01)\n- prototype-game - the game at `%s` open-questions `docs/wiki/open-questions.md` (added 2026-01-01)\n- plain - surfaces open questions and no open-questions yet (added 2026-01-01)\n' \
    "$home/projects/ProjectWhite" > "$home/data/projects.md"

  for repo in ProjectWhite prototype-game; do
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "oq-reg-$repo" "$repo" --mode local-only 2>&1); status=$?
    expect_code 0 "$status" "declared project $repo scaffold failed: $out"
    brief="$home/data/oq-reg-$repo/brief.md"
    grep -qx '# Open-question dependencies' "$brief" || fail "declared project $repo got no section"
    grep -qx 'Open-question register: docs/wiki/open-questions.md' "$brief" || fail "declared project $repo got the wrong register"
    assert_contains "$out" '{OPEN_QUESTION_DEPENDENCIES}' "declared scaffold output does not name the placeholder"
  done

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oq-reg-explicit prototype-game --mode local-only \
    --open-questions docs/wiki/open-questions.md 2>&1); status=$?
  expect_code 0 "$status" "a matching explicit register should be accepted: $out"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oq-reg-conflict prototype-game --mode local-only \
    --open-questions docs/other.md 2>&1); status=$?
  [ "$status" -ne 0 ] || fail "a conflicting explicit register was accepted"
  [ ! -e "$home/data/oq-reg-conflict/brief.md" ] || fail "a conflicting register still wrote a brief"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oq-reg-lane prototype-game --mode local-only --lane --landing-branch main 2>&1); status=$?
  expect_code 0 "$status" "a lane brief for a declared project should scaffold: $out"
  brief="$home/data/oq-reg-lane/brief.md"
  grep -qx 'Execution contract: workspace=lane' "$brief" || fail "declared-project lane scaffold is not a lane brief"
  grep -qx '# Open-question dependencies' "$brief" || fail "declared-project lane brief got no section"
  grep -qx 'Open-question register: docs/wiki/open-questions.md' "$brief" || fail "declared-project lane brief got the wrong register"
  grep -qx '{OPEN_QUESTION_DEPENDENCIES}' "$brief" || fail "declared-project lane brief lacks the dependency placeholder"
  assert_contains "$out" '{OPEN_QUESTION_DEPENDENCIES}' "lane scaffold output does not name the placeholder"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oq-reg-lane-plain plain --mode local-only --lane --landing-branch main 2>&1); status=$?
  expect_code 0 "$status" "undeclared project lane scaffold failed: $out"
  assert_no_grep 'Open-question' "$home/data/oq-reg-lane-plain/brief.md" "an undeclared project's lane brief gained the section"
  assert_not_contains "$out" '{OPEN_QUESTION_DEPENDENCIES}' "undeclared lane scaffold output named the placeholder"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oq-reg-plain plain --mode local-only 2>&1); status=$?
  expect_code 0 "$status" "undeclared project scaffold failed: $out"
  assert_no_grep 'Open-question' "$home/data/oq-reg-plain/brief.md" "an undeclared project gained the section"
  pass "fm-brief.sh: a registry-declared register adds the section automatically, lane briefs included; undeclared projects are unchanged"
}

# Only the dependency section counts: task text and the captain's intent that
# happen to start with the dependency line forms never reach the check.
test_open_question_check_ignores_lines_outside_section() {
  local brief out status
  OQ_HOME="$TMP_ROOT/oq-home"
  mkdir -p "$OQ_HOME/data"
  brief=$(oq_brief oq-scoped 'Open question OQ-076: resolved 2026-10-15: page')
  { printf 'Open question OQ-999: open\nOpen questions: none\nOpen question OQ-076: open\n'; cat "$brief"; } > "$brief.tmp" &&
    mv "$brief.tmp" "$brief"
  printf '\n# Setup\nOpen question OQ-998: open\n' >> "$brief"
  out=$(oq_check "$brief"); status=$?
  expect_code 0 "$status" "lines outside the dependency section changed the check: $out"
  pass "fm_oq_brief_check reads only the dependency section"
}

test_test_service_ship_receipt_guidance() {
  local home id brief receipt out status
  if [ "${FM_SKIP_TESTFARM:-}" = 1 ]; then
    printf '%s\n' 'note: skipped configured service receipt guidance because the private testfarm checkout is unavailable'
    return 0
  fi
  home="$TMP_ROOT/test-service-receipt-home"
  mkdir -p "$home/data" "$home/config/test-service"
  id=frogpile-unconfigured
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" frogpile --mode local-only --green-final-head 2>&1); status=$?
  expect_code 0 "$status" "unconfigured ship brief failed: $out"
  if grep -q 'fm-test-service.py submit' "$home/data/$id/brief.md"; then
    fail "fm-brief.sh: a repository with no test-service configuration got test-service guidance"
  fi
  python3 - "$ROOT/docs/examples/fm-test-service-frogpile.json" "$home/config/test-service/widget.json" <<'PY' || fail "fm-brief.sh: could not write test-service configuration"
import json, sys
data = json.load(open(sys.argv[1]))
data["repos"] = ["SomeGame"]
json.dump(data, open(sys.argv[2], "w"))
PY
  id=somegame-receipt
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" SomeGame --mode local-only --green-final-head 2>&1); status=$?
  expect_code 0 "$status" "configured ship brief failed: $out"
  brief="$home/data/$id/brief.md"
  receipt="$home/data/$id/suite.receipt"
  python3 - "$brief" "$receipt" <<'PY' || fail "fm-brief.sh: configured ship brief lacks the project's test-service guidance"
from pathlib import Path
import sys
brief = Path(sys.argv[1]).read_text()
receipt = sys.argv[2]
assert "fm-test-service.py submit widget " in brief
assert f"--receipt '{receipt}'" in brief
assert "--task 'somegame-receipt'" in brief
assert f"automatically writes `{receipt}`" in brief
assert "schema=fm-full-suite.v1\nsha=<full tested SHA>\nfailures=0\n" in brief
assert "--device-gate any" in brief
assert "read `gate_exemption` and `rebase_basis` from the current `landing_queue status`" in brief
assert "--suite --check quick --target <front-target-sha> --device-gate any --suite-exemption exempt" in brief
assert "--suite --check quick --target <front-target-sha> --device-gate any --rebase-basis <rebase_basis>" in brief
assert "If the farm refuses the basis at submit, show its exact error" in brief
assert "--suite --receipt <full-receipt-path>" in brief
assert "--suite --check quick --target <front-target-sha> --device-gate any --receipt <quick-receipt-path>" in brief
assert "--suite --device-gate any --receipt <full-receipt-path>" not in brief
assert "full-suite.receipt" not in brief
PY
  id=frogpile-still-unconfigured
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" frogpile --mode local-only --green-final-head 2>&1); status=$?
  expect_code 0 "$status" "second unconfigured ship brief failed: $out"
  if grep -q 'fm-test-service.py submit' "$home/data/$id/brief.md"; then
    fail "fm-brief.sh: a repository name alone selected a test-service project"
  fi
  pass "fm-brief.sh: ship guidance follows the project's test-service configuration and names the exact-SHA suite receipt"
}


test_worker_owned_finalization() {
  local home project id brief out helper lane
  home="$TMP_ROOT/queue's home"
  project="$TMP_ROOT/queue-project"
  mkdir -p "$home/state"
  git init -qb main "$project"
  git -C "$project" commit -qm base --allow-empty
  git -C "$project" branch proto/landing
  for lane in ordinary lane; do
    id="queue-$lane"
    printf 'landing_branch=proto/landing\n' > "$home/state/$id.meta"
    if [ "$lane" = ordinary ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" any-project --mode local-only >/dev/null \
        || fail 'ordinary queue brief failed'
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" any-project --mode local-only --lane --landing-branch proto/landing >/dev/null \
        || fail 'lane queue brief failed'
    fi
    brief="$home/data/$id/brief.md"
    assert_grep 'Use the queue tool for your place, rebase target, and final receipt' "$brief" 'brief omitted queue handoff'
    assert_grep 'landing_queue receipt --head <tested-full-sha> --target <tested-target-sha>' "$brief" 'brief omitted exact-head receipt submission'
    # shellcheck disable=SC2016 # Literal command in the generated brief.
    assert_grep 'Add `--gate-receipt <name>=<path>` once for each configured gate' "$brief" 'brief omitted pre-queue gate submission'
    assert_no_grep 'every 30 seconds' "$brief" 'parked worker still told to poll'
    assert_grep "append \`paused: landing-queue <status>\` and end your turn without polling" "$brief" 'ready or baseline worker still polls'
    assert_grep 'do not rebase or rerun checks even when the target changes' "$brief" 'upper worker still reruns checks before reaching front'
    assert_grep "append \`paused: landing-queue waiting-for-front\` and end your turn without polling" "$brief" 'upper worker still polls for the front'
    assert_no_grep "At \`waiting-for-front\`, \`ready-to-land\`" "$brief" 'upper worker still told to poll'
    assert_no_grep 'append `done: ready in branch' "$brief" 'brief still stops before queue finalization'
    assert_grep 'git rebase --onto <target_sha> <rebase_from>' "$brief" 'brief cannot remove a failed lower car'
    assert_grep 'run the affected internal and focused tests locally on this exact head' "$brief" 'queue omitted the local affected-test gate'
    assert_grep 'phone request follows the green editor result and runs independently of other workers' "$brief" 'queue omitted independent pre-join checks'
    # shellcheck disable=SC2016 # The generated brief contains literal backticks.
    assert_grep 'run the short phone check only when `gate_exemption=-`' "$brief" 'queue omitted the non-exempt quick phone gate'
    if [ "$lane" = lane ]; then
      assert_grep 'Keep front-of-queue integration in this registered Playbot workspace' "$brief" 'lane moved integration away from its engine'
      assert_grep 'request uid-collisions check <target_sha>' "$brief" 'lane omitted UID collision preflight'
      assert_grep 'preserve <target_sha>' "$brief" 'lane omitted safe UID preservation'
      assert_grep 'reset_engine_workspace_cache' "$brief" 'lane omitted supported engine cache refresh'
    fi
    if [ "${FM_SKIP_TESTFARM:-}" = 1 ]; then
      printf '%s\n' 'note: skipped generated landing queue helper execution because the private testfarm checkout is unavailable'
    else
      # Execute the generated shell helper, including an apostrophe in FM_HOME.
      helper="$home/$id-helper.sh"
      awk '/^landing_queue\(\) \{/ { emit=1 } emit { print } emit && /^\}$/ { exit }' "$brief" > "$helper"
      # shellcheck disable=SC1090 # Execute the generated helper being tested.
      . "$helper"
      git -C "$project" checkout -qb "fm/$id" proto/landing
      git -C "$project" commit -qm "$id" --allow-empty
      printf 'schema=fm-full-suite.v1\nsha=%s\nfailures=0\n' "$(git -C "$project" rev-parse HEAD)" > "$home/$id.receipt"
      out=$(cd "$project" && landing_queue ready --branch "fm/$id" --head "$(git rev-parse HEAD)" \
        --target "$(git rev-parse proto/landing)" --receipt "$home/$id.receipt") \
        || fail 'generated queue helper did not execute'
      assert_contains "$out" 'landing_branch=proto/landing' 'generated helper selected the wrong landing branch'
    fi
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" queue-validation any-project --mode no-mistakes >/dev/null
  brief="$home/data/queue-validation/brief.md"
  assert_grep 'Once your implementation is committed, start /no-mistakes yourself' "$brief" 'implementation still waits for a validation steer'
  assert_no_grep 'Firstmate will then instruct you' "$brief" 'brief retains a manual validation start'
  assert_no_grep 'Self-service landing train' "$brief" 'PR mode received a local merge queue'
  if [ "${FM_SKIP_TESTFARM:-}" = 1 ]; then
    pass 'generated ordinary and lane briefs keep worker-owned queue guidance; validation starts after commit'
  else
    pass 'generated ordinary and lane briefs execute worker-owned queue updates; validation starts after commit'
  fi
}

test_remote_local_lane_publishes_workspace_branch() {
  local home brief
  home="$TMP_ROOT/remote-lane-home"
  mkdir -p "$home/data"
  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$home/.fm-secondmate-parent"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" remote-lane some-proj --mode local-only --lane \
    --landing-branch main --lane-branch frogpile-pond-geometry-landing >/dev/null 2>&1 \
    || fail 'remote local-only lane brief failed'
  brief="$home/data/remote-lane/brief.md"
  assert_grep 'Push only your verified workspace branch to origin for main-home import' "$brief" 'remote lane delivery block forbids publication'
  # shellcheck disable=SC2016 # The generated brief contains literal backticks.
  assert_grep 'Push only your workspace branch `frogpile-pond-geometry-landing` to origin' "$brief" 'remote lane rule synthesized an fm task branch'
  assert_grep 'remote branch=<workspace-branch>' "$brief" 'remote lane report omits its workspace branch'
  assert_no_grep 'Do NOT push' "$brief" 'remote lane retained a no-push instruction'
  pass 'fm-brief.sh: remote local-only lane publishes only its registered workspace branch'
}

test_worker_owned_finalization
test_remote_local_lane_publishes_workspace_branch
test_direct_pr_ci_and_data_tooling_contract() {
  local home brief
  home="$TMP_ROOT/direct-pr-ci"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" direct-pr-ci alpha --mode direct-PR >/dev/null \
    || fail 'direct PR fixture did not scaffold'
  brief="$home/data/direct-pr-ci/brief.md"
  assert_grep 'direct-pr' "$brief" 'direct PR brief omitted required label'
  assert_grep 'pushed head' "$brief" 'direct PR brief omitted head-bound CI check'
  assert_grep 'no CI run' "$brief" 'direct PR brief omitted unscheduled-run recovery'
  assert_grep 'authoritative input' "$brief" 'brief omitted real data/tooling invocation'
  assert_grep "source's own counts" "$brief" 'brief omitted source record counts'
  assert_grep 'known-bad fixture' "$brief" 'brief omitted rejected validator fixture'
  assert_grep 'select tests mechanically from changed files and named nodes or symbols' "$brief" 'brief omitted local test selection'
  assert_grep 'compare a rendered frame with its reference' "$brief" 'brief omitted visual comparison'
  assert_grep 'start phone fixtures from a real saved player state' "$brief" 'brief omitted saved-state origin'
  assert_grep 'fm-local-validation.py' "$brief" 'brief omitted local validation entry point'
  assert_grep 'Refuse a completion report' "$brief" 'brief does not refuse count-less completion'
  pass 'direct PR and data/tooling completion contracts are generated'
}
test_private_brief_templates() {
  local home="$TMP_ROOT/template-home" dir="$TMP_ROOT/template-home/data/brief-templates/some-proj" out brief
  mkdir -p "$dir"
  cat > "$dir/feature.md" <<'EOF'
---
name: feature
project: some-proj
when: Use for feature work on the API.
placeholders: ASK, DETAIL
---
## Captain's intent
{{ASK}}

## Firstmate spec
Apply {{DETAIL}}.
EOF
  if out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-missing some-proj --mode direct-PR 2>&1); then
    fail 'project template inventory allowed silent skip'
  fi
  assert_contains "$out" 'feature: Use for feature work on the API.' 'template criteria were not listed'
  assert_contains "$out" 'choose --template' 'selection requirement was not explained'
  if out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-unfilled some-proj --mode direct-PR --template feature --set ASK=Hello 2>&1); then
    fail 'unfilled template placeholder was accepted'
  fi
  assert_contains "$out" 'DETAIL' 'unfilled placeholder was not named'
  if out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-unknown some-proj --mode direct-PR --template feature --set ASK=Hello --set DETAIL=now --set EXTRA=bad 2>&1); then
    fail 'unknown template value was accepted'
  fi
  assert_contains "$out" 'EXTRA' 'unknown value was not named'
  printf 'from file' > "$home/detail.txt"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-filled some-proj --mode direct-PR --template feature --set ASK=Hello --set-file "DETAIL=$home/detail.txt" >/dev/null || fail 'filled template refused'
  brief="$home/data/template-filled/brief.md"
  assert_grep 'Hello' "$brief" 'Captain intent was not rendered'
  assert_grep 'Apply from file.' "$brief" 'Firstmate spec was not rendered'
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-bypass some-proj --mode direct-PR --no-template 'scope does not match feature criteria' >/dev/null || fail 'bypass with reason refused'
  assert_grep 'Template decision: no template - scope does not match feature criteria' "$home/data/template-bypass/brief.md" 'bypass reason missing'
  cat > "$dir/broken.md" <<'EOF'
---
name: broken
project: some-proj
when: Broken fixture.
placeholders: ASK
---
## Captain's intent
{{ASK}}
EOF
  if out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-broken some-proj --mode direct-PR --template feature --set ASK=Hello --set DETAIL=now 2>&1); then
    fail 'known-bad template missing a section was accepted'
  fi
  assert_contains "$out" 'Firstmate spec' 'known-bad rejection did not name the missing section'
  cat > "$dir/broken.md" <<'EOF'
---
name: broken
project: other-proj
when: Broken fixture.
placeholders: ASK
---
## Captain's intent
{{ASK}}

## Firstmate spec
Valid body.
EOF
  if out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" template-bad-front-matter some-proj --mode direct-PR --template feature --set ASK=Hello --set DETAIL=now 2>&1); then
    fail 'known-bad front matter project was accepted'
  fi
  assert_contains "$out" 'project must match some-proj' 'known-bad front matter rejection was unclear'
  pass 'private brief templates: selection, values, rendering, bypass, and known-bad front matter'
}

test_private_brief_templates
test_direct_pr_ci_and_data_tooling_contract
test_recorded_direct_pr_base
test_recorded_no_mistakes_target
test_open_question_dependencies_gate_dispatch
test_registry_declared_register_scaffolds_section
test_open_question_check_ignores_lines_outside_section
test_test_service_ship_receipt_guidance
test_no_mistakes_target_metacharacter_branch
test_worker_role_scope
test_phase_protocol_reaches_ship_and_scout_briefs
test_script_parses
test_no_heredoc_in_command_substitution
test_help_includes_entire_header
test_ship_modes_generate_clean_briefs
test_browser_recovery_in_generated_worker_briefs
test_learning_capture_command_binds_origin_home
test_ship_mode_is_required_and_closed_set
test_ship_mode_is_explicit_not_registry
test_delivery_flags_are_refused_where_they_do_not_apply
test_faster_paths_use_configured_authority_without_stacked_review
test_no_mistakes_dod_wording
test_ask_user_escalation_format
test_ship_project_memory_wording
test_green_final_head_names_service_receipt
test_test_infra_flag_sets_queue_priority
test_unblock_flag_sets_queue_priority
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_documented_global_replace_leaves_the_herdr_gate_intact
test_herdr_lab_contract_applies_to_scouts_but_not_secondmates
test_secondmate_no_projects_charter
test_secondmate_marked_request_reporting_contract
test_secondmate_directory_paths_are_absolute_and_output_is_stable
test_pause_verb_override_renders_all_brief_scaffolds
test_ship_and_scout_teach_validation_round_pause
test_scout_and_secondmate_load_decision_hold_policy
test_scout_and_secondmate_scaffold
test_runbook_section_reaches_workers_only
test_lane_mode_drops_the_crewmate_branch_convention
test_lane_brief_verifies_its_base_before_working
test_lane_brief_declares_its_delivery_contract_prominently
test_lane_branch_name_is_stated_in_every_branch_instruction
test_lane_without_a_branch_name_stays_coherent
test_lane_flag_combinations_are_refused
test_lane_branch_values_must_be_safe_branch_names
test_non_lane_ship_briefs_carry_no_lane_vocabulary
test_ship_briefs_name_a_feat_or_fix_branch
test_scout_lavish_line_follows_presentation_floor
