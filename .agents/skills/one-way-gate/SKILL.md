---
name: one-way-gate
description: >-
  Agent-only procedure for recording and using an exact, single-use product-owner go before a store upload, release promotion, public post, or deletion.
user-invocable: false
metadata:
  internal: true
---

# One-way gate

Load before requesting or recording a go for a store upload, release promotion, public post, or deletion.

The single executable owner is `bin/fm-one-way-gate.py`; its header and `--help` own the command interface and ledger format.
First show the product owner the action's actual values and what becomes permanent.
For a store upload, identify the app, track, version name, and build number before asking.
For a public post with an image, include the exact image digest with the destination and text.
Record a go only after the product owner's own words authorize those exact values, with the verbatim words and their source in the record.
A general request to build, an answer to a technical option, or a go for another value does not qualify.
One go covers one execution.
Two product-owner standing approvals have narrow scopes: a FrogPile staging build uploaded to the Google Play internal track, and a FrogPile Playbot workspace whose complete landing evidence proves it landed on development.
Record either with `record-standing`, quoting the owner's exact words and source; a standing use is audited for each action.
The standing Playbot scope never covers a force/discard retirement or any workspace whose immediate safety inspection is incomplete.
The standing Play scope never covers production, alpha, TestFlight, Firebase, or a source other than staging.
For a per-action go, if any concrete value is unknown, stop at the refusal and resolve it before asking.
The action tool consumes the go immediately before its irreversible call; do not create a replacement go after a failed attempt without checking whether the action happened.

FrogPile's `production.yml` and `godot.yml` allocate build identity after dispatch, so a Firstmate pre-command guard cannot attest the final store-upload values at that boundary.
Keep those dispatches refused until a project-side upload gate can verify the exact resolved identity at the upload step.
The current FrogPile workflow inventory has no dispatchable staging-to-Play-internal workflow; the standing dispatch scope applies only to a dedicated `staging-play-internal.yml` entrypoint when that project-side workflow exists.
