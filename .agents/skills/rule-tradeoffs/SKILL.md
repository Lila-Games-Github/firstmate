---
name: rule-tradeoffs
description: >-
  Agent-only procedure for introducing a new operational rule or checking a returning signal after a rule change.
user-invocable: false
metadata:
  internal: true
---

# Rule tradeoffs

Load before filing or changing an operational rule, and when an observed signal may show a changed rule has restored an older problem.

Use `bin/fm-rule-tradeoffs.py --home "$FM_HOME" propose --input <rule.json>` as the registration boundary.
The script's header owns the rule schema, exact limit vocabulary, output, and command syntax.
Write the rule's prevented problem and a stable signal key that an actual producer can report.
If there is no credible way to observe that signal, do not claim the follow-up watch is in place; resolve the producer before activation.

When `propose` returns `held`, leave the proposal inactive and present the new rule and every returned older rule side by side to the product owner once through the normal captain-question path.
Only call `decide` after that answer is recorded, using its exact durable answer source.
A rejected proposal id remains spent; make a new id for a materially revised rule.

Route a real returning signal through `observe` with a unique observation id and source, or process a producer's JSONL events through `check`.
Relay each newly returned report with the older rule, activating change, and observation evidence.
The seven-day watch starts at activation; observations outside it do not produce reports.
