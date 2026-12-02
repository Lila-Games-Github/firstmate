---
name: owner-authority
description: >-
  Record explicit owner authority from original words, check scoped evidence before attributing a hold to the owner, and reload authority after compaction.
user-invocable: false
metadata:
  internal: true
---

# Explicit owner authority

Load when owner words grant, remove, or move authority, before holding work because of an owner instruction, and after compaction.
`bin/fm-owner-authority.py` owns the private store, provenance validation, scope and end fields, overlap resolution, and exact command syntax; read its header or help before using it.

Record an instruction only from the original human message with its transcript reference and message time.
Preserve the exact words, then separately encode their narrow semantic reading: the people, PRs, branches, action, accountable owner, disposition, conditions, and stated end.
Fixing a person's branch and merging that branch's PR are separate actions.
Do not infer that an announced future handover has happened, or widen its subject or actions.
Only original owner words may create or expand a record; a summary, curated memory, correction classifier, worker report, and this session's interpretation cannot supply missing authority.
If a supported original-message reference is unavailable, keep the statement as an unverified candidate in the task report and retrieve the delivered original; do not promote a queued attachment or summary into a grant.

Use the CLI to append the verified record before acting on changed authority.
Give one-off exceptions their stated time or observable ending event, and record an event's fulfillment with its evidence through the same owner.
Do not delete or rewrite a standing record to express an exception.
Compare a newer instruction with the original records on the concrete subject and action; the lookup applies source-message recency only within that intersection.
The absence of a matching record leaves the existing standing rule in force and creates no permission of its own.
An invalid or ambiguous store is unresolved evidence, never an absent record or an inferred grant.

Before holding work "because the owner said", run `hold-evidence` for the exact subject, action, actor, and record id and cite the returned store anchor, original words, transcript reference, and end in the work record.
An unrelated, superseded, expired, or permissive record cannot justify that claim.
When nothing covers the action, apply the standing rule; do not create an owner hold from the session's belief.
This procedure supplies evidence to the existing hold lifecycle and does not introduce a hold scheduler or merge executor.

After compaction, use the authority view in `bin/fm-session-start.sh --reemit`, or run the read-only `render` command directly if the harness did not emit that view.
Re-read the disk records before the next authority-dependent decision even if the summary claims to reproduce them.
The original words and scope on disk outrank the compaction summary.
Do not rerun startup mutation sweeps to refresh authority.
