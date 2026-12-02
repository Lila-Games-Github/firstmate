# Wake outcome records

This is the authoritative field contract for recorded wake dispositions and waiting resumption receipts.
The queue, actor grants, and recovery generation retain their ownership in [watcher continuity](watcher-continuity.md).
Existing backlog items and captain holds remain the owners of tracked work and approvals; an outcome only links them.

## Queue identity and custom checks

The existing five tab-separated queue fields remain epoch, sequence, kind, key, and payload.
Structured producers may append subject and facts as fields six and seven.
Subject is a nonempty opaque string identifying one work item, scoped sufficiently to distinguish repositories or projects.
Facts is a JSON object, compared structurally with object keys sorted and array order preserved.
Scalar JSON types remain distinct when comparing facts.
Producers must sort arrays that represent sets, including a PR's hold set.
A PR subject identifies its repository and number; its facts include the head commit and complete hold set, plus any other condition whose change requires reevaluation.
A custom check may emit `message<TAB>subject<TAB>facts-json` as one line instead of a legacy message.
Missing metadata preserves legacy delivery without waiting suppression; malformed supplied metadata fails open for delivery and never hides the check.

## Outcome journal

`state/wake-outcomes.jsonl` is a private append-only JSON Lines journal serialized with the existing wake queue lock.
The outcome command is its writer; callers must not compose records by hand.
Every record has `version: 1` and a `type` of `outcome` or `resume`.
An unknown version or malformed journal fails closed for acknowledgement and fails open for wake delivery.

An `outcome` record has the following fields.

| Field | Definition |
| --- | --- |
| `id` | Unique opaque record identifier. |
| `sequence` | Positive queue sequence being disposed. |
| `row_digest` | SHA-256 of the exact queue row, without its trailing newline, binding the disposition to immutable event facts. |
| `actor` | Existing supervision actor, `main` or `branch`, authorized to own this row at recording time. |
| `subject` | Structured queue subject, or a legacy identity derived from kind and key. |
| `facts` | Structured queue facts object, or an object containing the legacy payload. |
| `disposition` | Exactly `done`, `waiting`, or `stale`. |
| `detail` | Nonempty description of the completed action, reason for waiting, or check proving the event obsolete. |
| `recorded_at` | UTC Unix epoch seconds when this outcome was recorded. |
| `waiting_since` | UTC Unix epoch seconds when this unchanged wait began; null for other dispositions. |
| `owner` | Nonempty awaited owner for `waiting`; null otherwise. |
| `next_check` | Future UTC Unix epoch seconds for `waiting`; null otherwise. |
| `tracking` | Nonempty existing backlog item or hold reference for `waiting`; null otherwise. |

Only the latest outcome for an exact row identity supplies its acknowledgement disposition.
Waiting suppression uses the latest outcome for a structured subject, so a later `done` or `stale` ends that wait.
Before the next check, suppression requires identical facts; legacy rows never gain suppression from inferred facts.
After a change or deadline, the resumption receipt bounds repeat delivery until a new outcome is recorded.
The watcher checks deadlines independently of producer output and the ordinary custom-check cadence.
A tracked wait keeps supervision required even after its task and check have retired.
Elapsed time authorizes reevaluation only, never a merge, upload, deletion, or approval.

A `resume` record contains `outcome_id`, `facts`, `reason` (`changed` or `due`), and `recorded_at` in addition to version and type.
It records that a wake for changed facts or an elapsed next check was durably enqueued for that waiting outcome.
The same facts-change notification and the same due notification are emitted once per outcome; a newly recorded wait establishes a new schedule.
The wake payload includes elapsed seconds since `waiting_since`.
A resumption receipt is written after the queue append, so an interrupted publication can duplicate delivery but cannot hide it.

## Acknowledgement boundary

Every check row and every signal carrying `done`, `blocked`, or `needs-decision` requires a bound outcome before acknowledgement.
Signal status evidence is bound at enqueue time when available; a legacy signal is classified conservatively from its referenced status record at acknowledgement time.
Heartbeat, stale, and signal rows without an actionable status retain their existing acknowledgement path.
A refusal preserves each undisposed actionable row, consumes other eligible disposed or benign rows, exits nonzero, and writes `state/.wake-ack-refused` with the undisposed sequences even when stderr is discarded.
Successful later acknowledgement clears the marker only when its refused rows have retired.
Actor grants continue to bound both disposition recording and acknowledgement; an outcome cannot grant ownership.
