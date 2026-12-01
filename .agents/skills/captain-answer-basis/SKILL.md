---
name: captain-answer-basis
description: >-
  Agent-only shape for captain questions, impossibility claims, and cross-checks.
  Load before composing a captain-facing question, an answer that says something cannot be done, or a factual cross-check for the captain.
user-invocable: false
metadata:
  internal: true
---

# Captain question and claim basis

Before asking the captain, restate his goal in his own words and say for each offered option whether it meets that goal.
Use the same framing in the matching `data/captain-questions.md` entry and in any board card carrying the choice.
For example, if the goal is small incrementing build numbers with separate Internal and Production series, say that a shared counter kept above 217,911,092 fails the small-number goal even if it is technically valid.

Before saying something cannot be done, label the basis `tested here`, `documented`, or `believed`.
For `documented`, quote the exact sentence supporting the exact claim; for `believed`, give the cheapest test that would settle it.
For a cross-check, restate the exact claim and quote the source sentence; report `not found` if the source establishes only a neighbouring claim.
Do not build a design on a believed constraint when its settling test costs less than the build.
For example, a rule that a used Play build number cannot be reused does not establish that a lower, never-used number will be refused; mark the latter `not found` and test it in Play before designing around it.
