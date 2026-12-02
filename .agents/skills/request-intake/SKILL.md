---
name: request-intake
description: >-
  Split a product-owner request with more than one action into ordinary backlog
  items with verbatim words, individual start conditions, dependency provenance,
  and scoped blockers, using the existing backlog and captain-hold entrypoints.
user-invocable: false
metadata:
  internal: true
---

# Request intake

Load before filing a product-owner request containing more than one action, or recording a blocker or question against one of its actions.
Interpret the request yourself; the command accepts that interpretation and never extracts actions from prose.
Use the existing home backlog as the sole work store.

## Interpretation and read-back

Create exactly one backlog action for each requested action, keeping the owner's complete words verbatim, their source, the action's verbatim excerpt, its own start condition, and the provenance of every dependency.
Keep interpretation separate from quotations.
Do not invent an extra action for a prerequisite already tracked in the backlog.
The command header of `bin/fm-request-intake.py` owns the structured input format and operation syntax.
Use a private input file under the active home's data directory, then publish it through that command's `add` operation before dispatching any action.
An interrupted publication is resumed with the identical input; changed provenance is reviewed rather than overwritten.

Classify a dependency as `stated` only when the owner's words make it a prerequisite, including an explicit success condition or a declared PR-stack merge order.
Quote the words that establish it in the dependency evidence.
Represent ordinary sequence as an `assumed` dependency of kind `sequence`, recording order of attempt without imposing success.
Represent each action's actual start prerequisites independently, even when several actions share the same prerequisite.
Map a PR-stack parent to its actual merge work item, whose completion records the merge, rather than to an implementation task that can finish with an unmerged PR.
Preserve existing real prerequisites; never clear a stack edge merely because its wording uses order.

Give one line of read-back only when two plausible readings would lead to different actions, stating the reading you are acting on, then proceed within existing authority.
Do not ask for confirmation as an intake gate, and do not turn ordinary follow-ups into numbered lists.
An explicit success condition and a declared stack prerequisite keep their force.

## Dispatch and scoped blockers

Use the intake `ready` operation to obtain the existing backlog's dispatch verdict in request attempt order.
When an upstream attempt blocks, continue any sibling whose own prerequisite is satisfied.
Run the intake `check` operation after filing or changing request dependencies and when checking this request's backlog readiness.
An assumed edge found blocking is an error to correct on that item; it does not justify parking unrelated actions.
Verify its recorded provenance before using the existing backlog `unblock` operation; never remove a stated condition or stack edge as that repair.

Use the intake `block` operation for an external blocker and its `hold` operation for a captain question.
Both attach the hold to the named action and durably name the sibling items the hold does not affect, accounting for any real dependent siblings.
The question path invokes the existing `bin/fm-captain-hold.sh hold` entrypoint; [captain-hold-lifecycle](../captain-hold-lifecycle/SKILL.md) continues to own answer and completion policy.
Report the blocker with the unaffected actions and continue them when ready.
Do not broaden this intake path into new approval, expiry, merge, or standing-authority rules.
