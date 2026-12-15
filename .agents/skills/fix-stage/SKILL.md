---
name: fix-stage
description: >-
  Operate an explicitly enrolled per-fix capture and approval workflow.
  Load before enrolling a fix, advancing a state/<id>.stage journal, or handling a fix-stage stale wake.
user-invocable: false
metadata:
  internal: true
---

# Fix stages

Use the per-fix workflow when capture approval or script-checked acceptance evidence is required for the named fix.
Existing tasks without a journal retain their delivery workflow.
`bin/fm-fix-stage.py --help` owns enrollment, supported forge, record schema, stage order, exact commands, time limits and retry mechanics.

The capture command must invoke the real producer for the enrolled worktree and retain its review artifact.
Record approval only after receiving explicit approval of those captures; supply the actual decision words through the decision file.
This records capture approval, not standing merge authority, and never releases an existing captain hold.
Use the existing captain-answer intake to record or release a held task separately.
A generic hold release can answer many kinds of questions and must not be interpreted automatically as approval of a fix.

Create the PR through the enrolled creation entrypoint, then register it through the existing PR registration tool.
For early PR enrollment, the PR registration reports review availability while acceptance is pending; use the script's evidence and ready boundaries, then repeat PR registration to publish acceptance readiness.
Continue to use the existing merge helper and normal merge authority.
When code or captures change, rebuild and repeat capture approval before proceeding.
For a stale wake, inspect the journal and actual producer or forge state, finish the omitted step through its tool, and retry partial-success operations with matching arguments.
Never advance a record merely to silence its age alarm.
The existing bearings board draws its fix-review rows from the journal on each build.
