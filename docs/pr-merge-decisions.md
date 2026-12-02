# Guarded PR merge decisions

`bin/fm-pr-decide.sh` evaluates one GitHub candidate immediately before calling the existing merge guard.
Its command help, implemented in [`bin/fm-pr-decide.py`](../bin/fm-pr-decide.py), owns the policy, owner-adapter, receipt and outcome formats.
The [example policy](examples/pr-merge-policy.json) shows development backports using merge commits and teammate feature/fix branches using squash.
Its invented repository and author names must be replaced from the project's written policy; the example grants no merge authority.

The workstation owns its private candidate check and action wiring.
Keep the check read-only: report a canonical PR URL and full head SHA, then invoke the decider as a separate action with the project's policy, WP3 authority resolver, WP4 hold resolver and existing tracking item.
For example, from the owning Firstmate home:

```sh
FM_HOME="$PWD" bin/fm-pr-decide.sh \
  --pr https://github.com/example/FrogPile/pull/101 \
  --head aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
  --policy config/pr-merge-policy.json \
  --authority-command bin/project-merge-authority \
  --holds-command bin/project-merge-holds \
  --tracking backlog:ready-prs
```

The two adapter paths are owner-supplied executables implementing the command header's interface, rather than files installed by WP5.
They must read the current WP3 authority and WP4 hold owners; a constant grant or empty hold response cannot replace those integrations.
Until those integrations exist, the command refuses safely.
Worker candidates require their task ID so the existing task-specific hold and away-authority guards apply as well.
The WP4 resolver must include every hold applying to the PR, including holds filed against related tasks.

Every decision prints a JSON bundle for the caller to pass to WP1's outcome writer against the original queue row.
The bundle does not itself permit acknowledgement: only WP1 can bind sequence, row digest and actor ownership.
Forward `requires_owner` decisions through the existing captain-question workflow; do not bury them in an informational check message.
Preserve the bundle's sorted hold set when constructing structured wake facts.

A waiting gate can be reevaluated after checks, holds or parent state change.
An unconfirmed action with a single-use attempt receipt remains waiting until an operator reconciles the forge result.
A later confirmed merge repairs that same PR/head outcome without issuing another merge command.
An unreadable outcome or attempt receipt needs repair before retrying; removing it without proving whether the action happened would lose the duplicate-action protection.

This command adds no base freshness requirement and preserves the existing attended, away, task-hold and merge-authority guards.
Urgent work and staging promotions require owner review.
The tool refuses forks and unknown or ambiguous classification, and it never selects a method from notification wording.
Review-thread pagination is checked fully before action.
Like the existing forge guard, it binds the final forge request to the exact verified head.
Authority and hold adapters must supply their own owner-consistent reads; a remote hold, authority, review or base change after the final read remains a distributed race rather than a forge-atomic guarantee.

The portable behavior entry point is `bin/fm-test-run.sh tests/fm-pr-decide.test.sh`.
Its synthetic controls cover T5.1-T5.5 and shadow every forge operation, including the real merge guard's calls.
The `pr-decide` consumer of `bin/fm-stock-bash-compat.sh` checks the supported minimum Bash runtime.
