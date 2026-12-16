---
name: captain-hold-lifecycle
description: >-
  Agent-only policy for self and owner holds, timed re-asks, and preserving unresolved decisions.
  Load before creating or reviewing a hold, on a hold-clock wake, when a directly driven worker needs owner approval, before completing an investigation or visual review, when routing an answer, and on RECORD DIVERGENCE.
user-invocable: false
metadata:
  internal: true
---

# Captain-hold lifecycle

A decision is not a separate thing: it is simply a task waiting on the captain.
The one primitive is an ordinary backlog task held for the captain through `bin/fm-captain-hold.sh hold`; its identity is the task id, and that wrapper owns the deterministic mechanics this policy relies on.
The agent performs the semantic inventory because scripts must not infer captain calls from report prose, visual-review artifacts, terminal output, or chat.

## Policy

Before holding work because of an owner instruction, apply the [owner-authority](../owner-authority/SKILL.md) evidence procedure.

Every hold declares `self` or `owner` and names the work it gates.
A self hold is the session's judgment: name a concrete failing gate, its observed evidence, and a next-check time.
Existing WP3 authority or a standing rule cannot be overridden by a self hold without that failing gate.
At its deadline, renew only with fresh evidence that the gate still fails; a resolved or unestablished gate lapses the self hold.
Lapse grants no authority: re-evaluate the standing rule, current owner records, and all other gates before acting, and start already-cleared independent work without another approval request.

An owner hold requires the owner's answer, never elapsed time or a gate observation.
Ask it once as a standalone question in the reply's separate decisions block, including the waiting work and its cost per hour; explicitly say when that cost is unknown.
The hold command projects that same question into `data/captain-questions.md`.
Relay it by the next reply, and relay a due reminder again outside its recorded quiet window while work waits.
The watcher queues the due re-ask through WP1; record its delivered question as a tracked wait with owner, hold reference and next-check before acknowledging it.
Neither a reminder nor acknowledgement executes the waiting action.
When an approval request is seen in a worker the owner drives directly, immediately register it as an owner hold with that worker as its origin and relay the standalone question; do not leave it buried in the worker's chat.
On the first worker `needs-decision` event, inspect the cited sources and the work the choice gates in that supervision turn.
When the authoritative source conflicts with the ticket's requested behavior and neither has already settled precedence, register an owner hold on the gated task immediately with the conflicting citations, concrete options, and the worker as origin; a secondmate must do this in its own home so `hold` publishes the keyed question to Main in the same turn.
Do not wait for the worker's report or review to end before registering that call, and do not turn an access failure, validation error, or other technical blocker into an owner hold without a genuine owner choice.

Every unresolved question that belongs to the captain and is discovered while producing, reading, presenting, or ending an investigation or visual review must be carried by a captain-held task in the authoritative backlog of the home that owns the originating work before that work or review may be treated as complete.
Prefer holding the work item the question gates over minting a new row; create a new task only when no work item exists to hold.
Put the question and its options in the hold reason, and keep one held task per genuine gate: a multi-question review is one held task pointing at its report, not a row per question. Represent that task with exactly one board card that consolidates its questions and options; never fan one task id into duplicate same-key cards.
Register or re-hold through `bin/fm-captain-hold.sh hold` with explicit owner kind, which is idempotent per task id.
After inventorying the whole report and review surface, run `bin/fm-captain-hold.sh complete` with every captain-held task id, or with `--none` only when the reviewed surface leaves nothing waiting on the captain.
A completed investigation and an ended visual review use this same owner and completion command; a visual tool, including Lavish, never owns a parallel completion policy.
Run the command in the originating work's authoritative `FM_HOME`; secondmate-owned work registers in that secondmate home's backlog, and a question already held anywhere is never re-registered as a second row.
Do not close a captain-held task merely because the originating investigation completed, its report was archived, its visual review ended, or its task was torn down.
Holding the work item the question gates is safe for exactly that reason: cleanup keeps such a row open with the finished work's deliverable recorded and returns it to the queue, so it still reads as the captain's own call.
Only `answer` with the captain's words may resolve an explicit owner hold.

Never close anything the captain owns without recording what he actually said: `bin/fm-captain-hold.sh answer` writes his exact words into the task and closes a question-shaped call, while `--release` frees a captain-gated work item to proceed.
A merge approval uses that existing release path because approval permits the merge to proceed; cleanup closes the work only after it lands and records what shipped.
Closing a held row at merge approval instead records completion before landing, so the backlog claims completion before the work actually ships.
When the answer changes what a task must build, follow `AGENTS.md` section 7's Validate contract to preserve the captain's words in the brief and steer the worker.
When the captain says "later", record the reminder deferral through the hold command's quiet window; the owner dispatch hold remains active throughout and after that window.
"A keyed answer resolves its matching captain-held task" is one capability with one owner, `bin/fm-captain-hold.sh answers`, and every channel that carries a captain answer feeds it the same task id and answer; a channel never maps keys to tasks, records a decision, or resolves anything itself.
Chat already feeds it through `bin/fm-send.sh --resolve-key`, and a captured-answer source feeds it once bound with `bin/fm-captain-hold.sh bind <source-id>`; bind before arming the source, and key each structured question by the held task's id.
An unbound source and a key that names no captain-held task both simply feed nothing: the answer is still captured and firstmate is still woken, and closing falls back to the direct command above.
One answer value is reserved and closes nothing: `reconcile` means "go re-check reality", never "the captain answered", so the shared intake refuses it from every channel and creates nothing.
A bound captured source uses a separate seam: its adapter omits reconcile from keyed answers and emits the selected task id through `reconciles`, the generic runner feeds that into `reconcile-requests`, and the intake verifies the source binding and the local captain-held task before filing the durable board request.
A remote-secondmate card whose task is absent from the main backlog therefore remains announced but cannot create a main-home request; owner-aware request and mutation routing to the authoritative secondmate home is a separate follow-up.
Work off that board-created request in the receiving turn with `reconcile note`, preserving an explicit owner hold even if its premise appears moot, and ask the owner to settle it.
The command header owns imported untyped rows' legacy reconciliation compatibility.
Both outcomes refuse unless that task still has the pending request created by the captain's board selection, so neither is a standalone way to mutate a captain call.
A normal captain answer also retires any pending request because the call is settled, including close, release, and idempotent replay paths.
A retirement failure makes the command fail without reversing the already-durable answer, close, or note, and `reconcile list` keeps the surviving request visible for retry.
`reconcile list` names every request still outstanding.
Never present evidence as owner words: `answer` records what the captain said; `reconcile note` records what was verified.
A captain-held task closed outside this owner leaves no durable answer, so the completion gate keeps failing until `answer` records the decision the captain actually gave.
Resolved findings, recommendations that need no captain choice, and prose that merely sounds decision-like do not create held tasks.
Bearings reads the resulting structured state and must never compensate by scraping historical reports, visual-review artifacts, terminal output, chat, or other prose.

A captain call can be written down twice - as the keyed status decision the fold reads, and as the backlog task held for the captain - and those two records can disagree without either surface saying so.
`bin/fm-captain-hold.sh diverged` reports that contradiction and the wake drain prints it as `RECORD DIVERGENCE`; it closes nothing, because a captain call closed wrongly leaves review entirely, which is worse than the noise.
Read such a line as "these two records disagree", never as "the captain ruled and someone forgot to file it": a call can dissolve because its premise was false, or turn out to have been a question of fact rather than the captain's to answer.
Reconcile it with what actually happened - `answer` when the captain's own words exist to record, and a fresh `needs-decision` line re-opening the status decision when that resolution was not the captain's word.
The absence of a routed work item is not a divergence and the guard never requires one: when the decision IS the deliverable there is nothing to route.

## Operating sequence

1. Read the complete investigation result and complete the visual review before declaring either complete.
2. Inventory only genuine unresolved choices that require the captain, and find the task each one gates.
3. Hold that task as owner at its first decision event - or create one captain-held task for the review's open questions - with a concise reason carrying the question and options, scope, cost per hour, and reminder time.
4. Run `complete` with the full captain-held inventory for that review pass.
5. Relay the choices to the captain as decisions from Bearings' Captain's Call section under `AGENTS.md` section 9; do not use the word hold in captain chat.
6. Close an owner call only through `answer` or a channel that feeds `answers`, record reconciliation through `reconcile note`, use `--until` when the captain defers it, or confirm a channel already closed it.
7. Confirm Bearings reflects the outcome: answered or reconciled-moot calls leave Captain's Call, released work resumes, active reconciliations remain held, and deferred calls sit in Charted Next with their date.

`bin/fm-captain-hold.sh --help` owns command syntax, close modes, legacy-identity compatibility, completion attestation, retry behavior, and close ordering.
`docs/captain-hold-lifecycle.md` records the mechanism and regression evidence without restating this policy.
