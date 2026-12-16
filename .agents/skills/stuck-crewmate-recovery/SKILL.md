---
name: stuck-crewmate-recovery
description: >-
  Agent-only playbook for stuck or missing ordinary Firstmate direct reports.
  Use when the session-start digest reports an ordinary direct report's endpoint dead or its metadata has no window, or after a stale wake, looping pane, repeated confusion, an answered-by-brief question, an unresponsive crewmate, or a failed steer.
  Also use on the inverse case: a live crewmate reporting the no-mistakes pipeline dead, unreachable, or timed out.
  Reconciles recorded work before escalating from targeted inspection through safe relaunch or failure.
user-invocable: false
metadata:
  internal: true
---

# stuck-crewmate-recovery

Use this playbook when the session-start digest reports an ordinary direct report's endpoint dead or its metadata has no window, or when a direct report is stale, looping, repeatedly confused, asking a question its brief already answers, unresponsive, or when a steer failed to land.

Interrupt, stop, and relaunch a worker through `bin/fm-control.sh <task-id> interrupt|exit|relaunch`, which resolves the recorded runtime itself, verifies each action, and never tears down or discards anything ([`docs/agent-control.md`](../../../docs/agent-control.md)).
That plane covers workers running in this home; a remotely placed secondmate is refused by name and reconciled through `secondmate-provisioning` instead.
Load `harness-adapters` before a resume command or a harness-specific skill invocation, and whenever the adapter's own quirks matter.
The target window's harness is recorded as `harness=` in `state/<id>.meta`.

## Session-start reconciliation for a dead ordinary direct report

This procedure covers ordinary `kind=ship` and `kind=scout` direct reports.
Load `secondmate-provisioning` instead for `kind=secondmate` recovery.

For a REMOTE secondmate, `fm-crew-state` and `fm-peek` read the actual remote endpoint over `fm-on.sh`, and `fm-send` reports a delivered-with-pending-confirmation steer as delivered (their headers own the contracts); an `unknown-remote` read or unreachable-host failure means the remote state could not be read, never that the mate is dead or the send failed.
Recover a genuinely stuck remote mate only through `bin/fm-spawn.sh <id> --secondmate`, never raw herdr pane close/kill surgery, which strands the endpoint binding.

Treat the digest's endpoint result as a presence signal, not proof that the task's work or validation run is gone.
Read the targeted current state with `bin/fm-crew-state.sh <id>` before deciding to relaunch.
A ticketed task needs the already-landed check below before relaunch or another validation attempt.
A no-mistakes run matched to the crew's branch and current code remains authoritative when the endpoint is dead: handle a terminal or parked run through the normal lifecycle, and keep supervising an active run instead of creating a duplicate worker.

### Already-landed ticket check

Read the task's exact ticket IDs and acceptance items from its brief and linked ticket, and resolve the project's recorded landing branch.
Use `gh-axi` to find candidate PR URLs by each exact ticket ID, then run `bin/fm-ticket-pr-check.sh <owner/repo> <landing-branch> <ticket-ids> <pr-url> [<pr-url>...]` to verify the exact references, merge state, and base branch.
Read each candidate's diff and evidence with `gh-axi`.
Compare the changed behavior and validation evidence with every acceptance item, and reconcile the corresponding task in Main's backlog or status records so ownership is explicit.
A ticket in a title or body is only a search lead; a merged PR on another branch, partial coverage of a multi-card task, or unavailable scope or ownership evidence leaves delivery unconfirmed.
When all acceptance items are covered by merged PRs on the landing branch and Main owns that delivered work, stop the duplicate resume or validation attempt and report the ticket IDs, full PR URLs, and ownership source to Main.
When coverage is incomplete or uncertain, preserve the existing worker and evidence, identify the unproven items, and continue the ordinary recovery path for those items.

When no authoritative run accounts for the task, inspect only its recorded backend and worktree inventory.
Use `treehouse status` for treehouse-backed tmux, herdr, zellij, or cmux tasks, and use the recorded `orca_worktree_id=` and `terminal=` for Orca tasks.
Do not sweep another home's endpoints or infer ownership from a matching window label.

Before relaunch, prove that no live agent still owns the recorded task and that the existing worktree remains available.
Preserve its uncommitted changes and commits, keep the same task identity, and resume or relaunch the recorded harness in that existing worktree with the same brief plus a concise progress note.
When the recovery-grade classifier reports the recorded tmux or Herdr endpoint `missing`, use `bin/fm-control.sh <task-id> relaunch --note '<progress so far>'`; it creates a fresh endpoint on the recorded backend in the same worktree and carries the pending steering inbox into the replacement brief.
An ambiguous or unreadable endpoint state still refuses.
Do not use a fresh generic spawn while the recorded worktree is unaccounted for, because allocating another worktree can split one task across two copies.
If the worktree or ownership cannot be reconciled safely, leave all state intact and report the task failed or blocked with the conflicting evidence.

## A live crewmate claiming the pipeline is dead

This is the inverse of the dead-endpoint case above: the worker is alive and the pipeline it declares dead usually is too.
A drive call blocks until the next gate or outcome, far longer than a harness lets one command run, and the daemon accepts a response immediately and runs the round in the background.
So a crewmate's timed-out, killed, or errored drive call leaves it waiting on a read it never got, and the "the daemon is gone" conclusion it draws from that is a guess, not evidence.

Read the two authoritative sources yourself before believing the claim:

1. `no-mistakes daemon status` for the socket.
2. `no-mistakes axi status --run <id>` for the run, or `bin/fm-crew-state.sh <id>`, which already folds this contradiction in and reports a non-socket daemon-or-timeout `blocked:` line over a running or fixing run with fresh activity as superseded because the run is alive.

A refused connection or missing socket from `daemon status` is positive daemon-down evidence and must be escalated even if the persisted run record still says running or fixing; that record can be stale after the daemon exits.
Otherwise, if the run is still running or fixing with recent activity, the claim is wrong: steer the crewmate to reattach with `no-mistakes axi run` from its own worktree, which is safe and idempotent while the run still matches its `HEAD`, and tell it a timeout is not daemon death.
Nothing reaches the captain in that case.

Never restart, stop, or update the shared daemon on a crewmate's claim.
It is one instance serving every lane and home, so a restart kills other lanes' in-flight runs.
Only positive socket refusal or absence is a daemon-down finding; escalate that finding, or a failed run record that names a daemon error, to the captain.

## Pane ownership before a steer to a resumed worker

A restored pane is not evidence of which task it hosts.
Herdr brings each pane back with the session it recorded for that pane, and that mapping has failed across a host restart: a worker's recorded pane came back hosting another task's session, so a firstmate steer meant for one task was delivered into the other and that worker acted on instructions that were never its own.

Ownership is decided by the live agent PROCESS's own working directory, read by `bin/fm-backend.sh`'s `fm_backend_agent_process` as one `<pid>\t<cwd>` line.
Never use a pane's rendered or recorded path: that belongs to the shell the agent was restored under, not to the agent, and it is exactly what hides this failure.
`bin/fm-bootstrap.sh`'s `crew_cwd_reconcile` reads the same fact for every live ship and scout at session start and reports each one found outside its recorded copy as a `CREW_CWD:` line, so a worker it already relaunched is back in its copy and needs no second check.

Read it once before the first steer to any worker whose pane was restored by a host restart or resumed since.
Run this from the firstmate repo root:

```sh
bash -c '. bin/fm-backend.sh; . bin/fm-slot-record-lib.sh; m=<home>/state/<id>.meta
  line=$(fm_backend_agent_process "$(fm_backend_of_meta "$m")" "$(fm_backend_target_of_meta "$m")") || exit 0
  echo "pid=${line%%[[:space:]]*}"
  echo "observed=$(fm_slot_canonical_dir "${line#*[[:space:]]}")"
  echo "recorded=$(fm_slot_canonical_dir "$(fm_meta_get "$m" worktree)")"'
```

Compare only the resolved `observed=` and `recorded=` lines, never the raw process directory against the raw `worktree=` value: `/proc` always reports the physical path, while the record may spell the same copy through a symlinked prefix (Fedora's `/home -> /var/home`), and `fm_slot_canonical_dir` is the same `pwd -P` canonicalisation `crew_cwd_reconcile` applies to both sides.

- `observed=` equal to `recorded=`, or inside it, means the pane is owned: steer normally.
- Any other resolved directory refuses the steer, and this is not a warning to weigh against a pending instruction.
  Nothing downstream can tell the message was misrouted, so whatever session the pane actually hosts will act on instructions written for another task.
  Report the task `blocked:` or `failed:` with the recorded copy, the observed directory, and the pid, then reconcile the pane through `bin/fm-control.sh <task-id> relaunch --note '<progress so far>'` from the escalation ladder below, which returns the task to its own copy.
- A reading that says nothing - no output, no endpoint, no harness process in the pane, an empty `observed=` or `recorded=`, or a backend with no process view - is not evidence of a foreign session.
  Continue through the escalation ladder and leave that verdict to the endpoint-liveness owners.

## Live-endpoint escalation

Prove pane ownership first whenever the pane was restored or resumed (see above); never steer a pane whose live agent is working outside the task's recorded copy.

Escalate in order:

1. Peek the pane, and check the task's steering inbox (`state/<id>.inbox/`) for unhandled `*.msg` records - a stale wake naming an unread firstmate instruction means the worker never acknowledged a durable steer, and the record itself shows exactly what was intended.
2. If the crewmate is waiting on a question its brief already answers, answer in one line via `FM_HOME=<this-firstmate-home> bin/fm-send.sh` from an active firstmate session unless `FM_HOME` is already set to the active firstmate home.
3. If the crewmate is confused or looping, interrupt with `FM_HOME=<this-firstmate-home> bin/fm-control.sh <task-id> interrupt`, then redirect with one corrective line through `fm-send`.
4. If the crewmate is genuinely wedged after redirection, relaunch it with `FM_HOME=<this-firstmate-home> bin/fm-control.sh <task-id> relaunch --note '<progress so far>'`, which stops the agent, carries the brief plus that note into a replacement in the same local copy, and restores the prior record if the replacement cannot start.
   Pass `--harness`, `--model`, or `--effort` on that same command when the worker should come back on a different runtime.
   Genuine wedging means looping, unresponsive, repeating the same obstacle, or truly dead.
   A low context reading is not wedging; modern harnesses auto-compact and keep going.
   The worktree and commits persist, so relaunch is cheap.
5. If a second relaunch fails too, write `failed` to the backlog and tell the captain the plain failure, preserved work, and consequence using `AGENTS.md` section 9; do not mention metadata, harness, window, or worktree unless the path itself is needed for action.
