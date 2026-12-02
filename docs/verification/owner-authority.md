# Owner-authority verification

The executable contract is owned by [`fm-owner-authority.py`](../../bin/fm-owner-authority.py), and semantic recording and evidence policy by the internal [`owner-authority` skill](../../.agents/skills/owner-authority/SKILL.md).

Verification on 2026-12-02 used GNU Bash 5.3.15 and Python 3.15.0 on Linux.
The ordinary-message fixtures are invented; the queued-message fixture is a copy of one observed Claude transcript row with identifiers redacted and its prompt replaced by known test words.
The public-interface regression combines them into one saved transcript:

```sh
bin/fm-test-run.sh tests/fm-owner-authority.test.sh
```

The saved source's declared counts and the CLI's observed counts agree:

```text
source_rows=15 original_messages=11 records=11 original_sources=11 ended_exceptions=1
known_bad_rejections=37
```

The checks exercise separate fixing and merging actions, multiple people, partial overlap by branch and PR, out-of-order intake resolved by original message time, delayed applicability, a one-day deferral, a one-event waiver, and a scoped standing refinement.
Each of T3.1-T3.4 includes a rejected known-bad evidence or source claim.
Additional controls reject altered words, invented source times, record-id expansion, missing transcript references, summaries, worker output, unverified queued attachments, changed source bytes, incomplete queries, early event fulfillment, and ending a standing record through the exception endpoint.
The queued-message case records an exact multiline prompt from the redacted attachment row with nested human origin, `humanTurn=true`, and `commandMode=prompt`, then proves its timestamp and raw-row hash survive storage and validation.
Negative entrypoint cases reject nonhuman nested origins, absent, false, or nonboolean nested `humanTurn`, non-prompt command modes, the wrong attachment type, missing or nontext prompts, and forged top-level identity fields.
The optional `FM_OWNER_AUTHORITY_EVIDENCE_DIR` test setting retains the generated source, declared counts, store, and observed count receipt for independent inspection.

The startup integration executes the real authority writer and then the real session-start compaction entrypoint against that persisted store:

```sh
FM_SESSION_START_TEST_ONLY=owner-authority bash tests/fm-session-start.test.sh
FM_STOCK_BASH_BIN=/bin/bash bin/fm-stock-bash-compat.sh --consumer owner-authority
```

The local consumer emitted:

```text
stock Bash runtime: /bin/bash 5.3.15(1)-release
ok - owner authority re-reads original records on compaction and surfaces invalid evidence
::notice title=Stock Bash consumer passed::authority CLI through session-start compaction emitted 1 expected assertions
```

The same bounded consumer runs under Bash 3.2.57 in the hosted `Stock macOS Bash snapshot compatibility` CI job.
The local result above establishes the system-Bash path; a passing hosted result is required to establish stock Bash compatibility for a proposed head.

The common session-start composition is independent of the primary harness and runtime backend.
The existing session-start suite covers reemit behavior, startup mutation-sweep suppression, and supported native source routing; the new authority case verifies original words and transcript reference are emitted from disk and invalid provenance appears inside the digest.
The original-message intake accepts the explicit human-chat and verified queued-command JSONL shapes documented in the CLI header.
Other transcript shapes and unverified queued attachment copies cannot create authority; correction classification is not an original-message adapter.
