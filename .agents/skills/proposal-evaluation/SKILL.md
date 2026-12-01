---
name: proposal-evaluation
description: >-
  Evaluate a proposed fix before committing shared capacity or more than one day of work.
user-invocable: false
metadata:
  internal: true
---

# Proposal evaluation

Use this procedure when a proposed fix would spend a shared limit or cost more than a day.
Apply it before building the fix, and keep its evidence with the task's private report or planning record.

1. State the problem as one measured number and name the measured numbers that must not get worse.
2. List at least three options, including the cheapest plausible intervention and changing nothing.
3. Replay every option against recorded history before building.
   For each option, report how many past failures it would have caught and what load it would add at each affected shared resource.
   If the needed history is unavailable, record the gap rather than inventing a count or treating an untested prediction as evidence.
4. Give a separate worker on a different model the problem and data without the proposed conclusion.
   Ask that worker for failure cases and a cheaper option, then record the challenge and how it changed the comparison.
5. Run a small reversible trial with its stop condition written before the trial starts.
6. Check the problem and guardrail numbers after a week, then keep or revert the change based on the trial's stated criteria.

Do not present an option as evaluated merely because it was described or preferred.
