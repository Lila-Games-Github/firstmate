---
name: model-adoption
description: Apply a completed mechanical qualification recommendation under the captain's private adoption limits, then reconcile probation evidence.
user-invocable: false
metadata:
  internal: true
---

# Model adoption

Load this after a completed mechanical qualification result or a probation incident.
Read the current private `config/model-adoption.json` and the result or verified incident before running `bin/fm-model-adopt.py`.
The command and `docs/configuration.md` own the exact schema and state transitions.
Discovery alone never starts a trial.
Do not infer mechanical scope from a routine-check label, and do not route a judgement task through an authorized mechanical rule.
Relay an `adopted`, `recommendation`, `suspended`, `rolled-back`, or `manual-change-preserved` command result to the captain once; `already-reviewed` needs no repeat message.
Reconcile a suspension from evidence before considering another automatic promotion.
