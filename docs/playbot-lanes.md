# Playbot lanes

## Channels

Playbot 0.157.0 exposes channels through its internal `conversations:*` IPC rather than a published external agent API.
`conversations:channels` lists every organization channel, including channels the local user has not joined, while `conversations:list` lists the user's conversations.
The verified live response contained 3 organization channels and 4 joined conversations before the throwaway probe.
Playbot channels are organization-wide and have no project id field, so Firstmate requires an exact Playbot project id and stores a private binding for each channel it creates.
The `list_channels` result states the organization scope and marks which channels are bound to the requested project.
Channel creation calls `conversations:create` with `name` and optional existing `agentIds`; the returned id must appear in a fresh `conversations:channels` read before Firstmate records the binding.
`list_channel_members` reads `conversations:participants`, whose live response has a `participants` array with `{ type, id, name }` entries; Playbot tags a person as `type: user`, and the probe channel initially contained its creator as one user.
It also lists candidate ids and names from the organization's 20 people and 1 hosted agent observed in the live roster, without exposing agent instructions.
`add_channel_member` uses `conversations:addMember` for a person and `conversations:joinAgent` for an existing agent, and confirms the exact participant on readback.
`read_channel` uses `conversations:read`, whose live response has `messages` and `hasMore`; each message has an id, sequence, sender, kind, text, optional parent message id, and files.
`read_channel_replies` uses `conversations:replies`, whose live response has `parent`, `replies`, `hasMore`, `direction`, and `followedThreads`.
Task cards appear as messages with `kind: task` when Playbot exposes them in channel history; this build has no channel-specific task-card list IPC.
`post_channel_message` uses `conversations:post` with text, optional HTTP links, structured participant mentions, a category, and an optional parent message id for a thread reply.
It rejects obvious secrets, keys, passwords, bearer tokens, and obfuscation maps before IPC.
A confirmed delivery means a fresh read found the exact message id; an unknown delivery must be inspected with `read_channel` or `read_channel_replies` before resending, using the same `clientMessageId` if a retry is needed.
`arm_channel_watch` installs a registered Firstmate watcher check at the current channel head and requires the exact owner-person id from `list_channel_members`.
When a Firstmate conversation agent is a channel participant, pass its id too and the poll reads structured `mentions` through `conversations:messages` to wake for posts addressed to either id.
Without a Firstmate agent participant, the poll watches every new channel post so an external Firstmate can still see requests that cannot carry a structured agent mention.
Both modes wake repeatedly until Firstmate calls `list_channel_watch`, reads each pending post or reply by id, and calls `ack_channel_watch` with the handled sequence.
The live raw message page has `messages`, `hasMore`, `changes`, `head`, and `followedThreads`; the poll passes `withChanges: true` to include replies and pages until it reaches `head`, because a live page returned `hasMore: false` while a later reply still had a higher sequence.
The watch keeps unacknowledged ids and their parent message ids in private state so replies remain findable.
The watcher check and its cursor live under the configured Firstmate home and use the existing `fm-check-register.sh` trust binding.

An external Claude Code firstmate cannot register itself as a Playbot conversation agent through this IPC: `conversations:addAgent` creates an agent hosted by a signed-in Playbot device, and `conversations:joinAgent` admits an existing hosted agent.
A dedicated Playbot agent could join a channel as `Firstmate`, receive mentions and task messages, and relay them to the external firstmate, but that relay and agent-authored reply path would need a separate bridge.
The current terminal MCP calls `conversations:post` through the renderer as the signed-in person, so channel members see the owner's account as the sender.
Playbot also lets a plugin panel post as the person, which has the same visible identity and does not give the external firstmate an agent identity.

Playbot lanes let a normal terminal or one Playbot chat control chats in Playbot projects without selecting those chats in the UI.
A Playbot-chat controller can register durable worker routes and receive background completion notifications.
A normal-terminal controller has no Playbot chat to wake, so `dispatch` arms that worker's firstmate watcher poll for it and it supervises through bounded status and conversation reads.
For a task-bound lane, dispatch prepares an ignored `.firstmate/<task-id>/` exchange inside the registered workspace before sending the task.
The lane writes status, handoffs, receipts, and captures there; the watcher poll collects them into the owning Firstmate home and runs supported helper requests on the lane's behalf.
The watcher also answers a pending helper request on every cycle rather than waiting for the slow check sweep, so a request is answered well inside the requester's wait while the watcher is live.
Firstmate sends instructions and test results through the lane's Playbot chat.
`bin/fm-lane-workspace-bridge.py` owns the exchange and request protocol.

`bin/fm-playbot-lanes.mjs` is the single owner of the tool schemas, private state format, install command, hook behavior, and exact failure rules.
Run its `doctor` command for bounded local diagnostics and its `install` command to register the server and hooks in Playbot's managed Codex home.
Run its `setup` command to ensure the complete integration is ready in one fail-closed operation.
A normal terminal can invoke any lane tool through `node --no-warnings bin/fm-playbot-lanes.mjs call <tool> '<arguments-json>'`; the command returns the same result object as the MCP `tools/call` path.
Passing `-` instead of inline JSON reads the arguments object from standard input.

## FrogPile CI and adopted pull requests

`bin/fm-playbot-ci-autofix.mjs` owns the poll, its private attempt ledger, failure classification, and the private watcher check installed by `arm`.
Run `FM_HOME=<firstmate-home> node --no-warnings bin/fm-playbot-ci-autofix.mjs arm` once from the deployed Firstmate code root to register the check.
Use `poll --dry-run` to inspect the current open FrogPile pull requests and Playbot workspace bindings without creating tasks or chats.
Each poll reports source and observed counts on standard error; watcher wakes appear on standard output.

The poll adopts open Playbot-bound FrogPile pull requests against `development` into Firstmate lane task records through the `adopt_pr` lane command.
Adoption requires the workspace's sole original non-ephemeral chat and preserves that chat id, its workspace, the canonical pull request URL, and the ET ticket id.
The normal PR poll then supports `fm-pr-check.sh`, `fm-pr-merge.sh`, and `fm-teardown.sh` for that task.
An ambiguous chat, mismatched workspace head, or incomplete adoption wakes Firstmate instead of choosing an identity.

The `launch_fix_checks` lane command invokes Playbot's own `git-actions:launch` IPC, which creates the same ephemeral Fix CI checks chat as the button.
Playbot's packaged action selects `gpt-6.2-sol` at medium reasoning, and the lane command verifies those persisted execution fields after launch.
Only an explicit test, documentation, or gameplay step failure is eligible; infrastructure or unknown steps wake Firstmate.
The ledger permits one attempt per failing head, blocks another while an ephemeral workspace chat is active, and stops after two failed rounds.
Checks queued for more than 30 minutes also wake Firstmate as infrastructure.
Fully green current-head checks and merge conflicts with `development` produce separate wakes; the poll never merges.

After Firstmate confirms a merge, call `post_merge_ticket` with the adopted task id, the merged pull request URL, and the recorded ET ticket id.
It verifies the merge through `gh-axi`, then sends one fixed instruction to the original Playbot chat to move its Rocketboard ticket to Done.
A durable reservation prevents a retry from sending that instruction twice after an uncertain delivery.

## Captain startup trigger

The exact captain phrase `Ahoy Playbot!` loads the internal `ahoy-playbot` skill and runs the `setup` command.
Setup checks readiness first and makes no changes when the integration is already healthy.
When readiness fails, it installs the MCP definition and hooks, asks the running Playbot process to reload its MCP servers, and checks again without restarting Playbot.
Playbot 0.145.0 serves its MCP server IPC as `mcpServers:list` and `mcpServers:reload`, while earlier builds served `codex:mcpServers:list` and `codex:mcpServers:reload`.
Setup tries the unprefixed channel first and falls back to the `codex:`-prefixed one only when Playbot rejects the first as an unregistered handler, which runs no Playbot code, so either build reloads without a restart.
The `doctor` command reports the channel family it reached as `mcpServerChannels`.
This initialization never creates, selects, messages, closes, or archives a chat, and it never starts an agent session.
It reports ready only when Playbot DevTools is reachable, exactly one owned PreToolUse hook and Stop hook are installed, and Playbot reports the enabled MCP with no error and the expected tool count.
The configured controller root is diagnostic identity for Playbot-chat callers and does not need to be open as a Playbot project for normal-terminal control.

## Identity and project routing

The MCP lists projects globally rather than inheriting Playbot's current-project filter.
Project ids and root paths are stable selectors.
A project name is accepted only when it identifies exactly one project, so two projects named `prototype-game` are never silently conflated.

The global PreToolUse hook records the Codex `session_id` immediately before a `playbot_lanes` tool call made by a Playbot chat.
The MCP maps that session id through Playbot's persisted `workspace_threads.session_id` field to identify that controller chat.
It never treats the visibly selected or most recently active chat as sufficient identity evidence.
If concurrent calls make the marker ambiguous, the tool refuses and asks for a retry instead of choosing a chat.
When no fresh Playbot marker exists, the caller is an external normal terminal and no Playbot project identity is required.
When a marker does exist, every cross-project MCP operation verifies that the Playbot chat belongs to the configured controller project, so worker chats cannot use the globally installed server as an unrestricted control plane.

A `thread` selector identifies one chat on its own, so the workspace it lives in is derived from the match rather than guessed.
Supplying `workspace` narrows the search and still fails closed when the chat is not in it, and omitting `workspace` searches the whole project's active workspaces.
An archived workspace is out of that default scope, exactly as it is out of an explicit `workspace` selector's, so its chats are neither addressable by default nor able to collide with an active chat's title.
An ambiguous exact title or duplicate id is reported rather than resolved, and the not-found message names the scope that was searched.

`list_threads` returns a `workspaces` array containing every active workspace in the requested project, including active workspaces with no chats.
Each workspace retains its `selected` field and owns its own `threads` array, so UI selection remains visible without narrowing fleet supervision.
The optional `workspace` selector deliberately narrows the result to one active workspace; omitting it remains the project-wide MCP call.
Archived workspaces are always excluded, while `includeArchived` controls archived chats inside the active workspaces that remain in scope.
Workspace and thread ordering is deterministic for identical persisted state.

## Chat-creation API detection

Playbot 0.94.0 folded chat and workspace creation into `threads:launch`, and 0.157.0 moved it to `threads:launchTask` with flat thread fields.
The server probes `threads:launch` and, when that handler is missing, `threads:launchTask` with an incomplete workspace payload that known schemas reject before creation.
Playbot 1.7.42 rejects an unscoped probe with `threads:launch names no computer.`, so the server repeats it with the app's local `computer: "this"` invocation selector and uses that selector for subsequent machine calls.
Two missing handlers select the pre-0.94 `threads:openThread` and `workspace:create` channels; an accepted probe or unknown validation schema refuses rather than guessing.
Every launch passes `activate: false`, so creation leaves UI selection and focus alone; Playbot generates the chat id and returns it with the workspace id.
The `doctor` command reports the detected API as `chatCreation`.

## Workspaces

Every workspace root's current `branch` is visible in `list_projects`, so a caller can see which branch each workspace is on before targeting it.

`create_workspace` creates a new workspace in one project using Playbot's project strategy so every project root gets a worktree.
`baseBranch` chooses the branch each worktree is taken from, `branch` names the new working branch, and `name` labels the workspace; Playbot generates a branch name and display name when they are omitted.
On 0.94.0 and newer, `create_workspace` launches one setup chat with the new workspace and immediately archives that chat; no agent session ever starts in it.
On 0.157.0, a project-bearing `new-chat` intent selects the base branch, then the created workspace is renamed to the requested branch and name before it is returned.
The tool waits for Playbot to persist the workspace, then returns the created workspace's id, name, and per-root paths and branches read back from the application state.
On 0.93.x, Playbot's own `workspace:create` handler marks the new workspace selected within its project, so creating one inside the project the captain is actively viewing changes which workspace that project shows; on 0.94.0 the non-activating launch leaves the selection untouched.

`create_chat` and `dispatch` accept an optional `newWorkspace` object with the same `name`, `baseBranch`, and `branch` fields.
When present, the workspace and chat are created together on 0.94.0 and newer, or sequentially through the legacy channels on 0.93.x.
`newWorkspace` is mutually exclusive with `workspace`, and `dispatch` additionally rejects combining it with `thread`, because a just-created workspace has no existing chats.
When `newWorkspace` is absent, existing workspace selection behavior is unchanged.

`create_workspace`, and `create_chat`'s own `newWorkspace` launch, each confirm every project root is covered exactly once before returning, the same incomplete-root-coverage shape `dispatch` already re-reads under Lane lifecycle below.
Incomplete coverage refuses by name, naming the created workspace and, when `create_chat` created one, the created chat, rather than returning a workspace that silently covers fewer project roots than it has.

### Worker model profiles

`create_chat` and `dispatch` accept optional `model` and `reasoningEffort` fields when they create a chat.
`model` must be an exact slug in `~/.playbot/harness/playbot-model-catalog.json` whose `visibility` is not `hide`, so a model Playbot's own picker never offers (such as `codex-auto-review`) is refused by name, and `reasoningEffort` must be one of that model's `supported_reasoning_levels`.
Selecting `reasoningEffort` requires `model`; selecting only `model` uses its catalog `default_reasoning_level`.
When both fields are omitted or sent as JSON `null`, the launch payload omits every model-profile field and preserves Playbot's default behavior; a `null` `reasoningEffort` beside a `model` uses that model's catalog default.

The selected model and effort are sent as identical planning and execution profiles with `modeProfilesLinked=true`.
Every chat view, including the thread returned from creation, carries `model` and `reasoningEffort` read from Playbot's persisted thread state rather than echoed from a request; they are `null` when Playbot's thread table has no profile columns or the chat has no persisted profile.
`dispatch` refuses profile fields when it resolves an existing chat because launch-time selection cannot safely mutate that chat.
When `create_chat` or `dispatch` creates a chat and the persisted `model` or `reasoningEffort` differs from the requested profile, the call refuses and names the created chat and workspace, the persisted values, and the requested values; `dispatch` refuses before sending, so no task reaches that chat and the caller can archive it or use the persisted profile deliberately with `send_message`.
The legacy `threads:openThread` creation path also refuses profile fields explicitly because its verified schema cannot honor them.
For an empty `create_chat`, the proof that a selected profile took effect is Playbot's own persisted `workspace_threads` execution fields, which the returned thread reports as `model` and `reasoningEffort`.
A harness session row is required only once an authorized first message has started that session, because Playbot creates the harness thread lazily.
A verification brief that forbids sending a task must therefore ask for those Playbot-side fields and never for a harness row, which an empty chat has not created yet.

### Workspace freshness

`get_workspace_freshness` requires an explicit active workspace selector by id, root path, or unique name plus an explicit `landingBranch`.
The landing branch is always explicit because a repository's default branch may not be where lane work lands.
Callers must pass the real landing target, such as `proto/godot/frog-pile`; the tool never substitutes `main`, a repository default, or the workspace's base branch.
When a branch's first path component is also a configured remote name, the short form is ambiguous and rejected; use `refs/remotes/<remote>/<branch>` to name the remote branch explicitly.
Each root reports `worktreePath`, the exact `head` commit and subject, the current remote-backed `landingBranchTip`, `relation`, `distanceKnown`, `commitsAhead`, `commitsBehind`, `current`, `headIsCleanFastForwardOfLandingTip`, and `unlandedCommits` with each commit's exact subject.
When `landingBranchTip.presentLocally` is true, `distanceKnown` is true, `relation` is `equal`, `ahead`, `behind`, or `diverged`, and the commit counts and unlanded commit records are exact.
When the remotely observed tip is not present locally, `landingBranchTip.presentLocally` and `distanceKnown` are false, `relation` is `behind-or-diverged`, both commit counts and `unlandedCommits` are null, and both current fields are false rather than guessed.
`current` and `headIsCleanFastForwardOfLandingTip` are true when the landing tip is an ancestor of the workspace head, including when the workspace has legitimate commits ahead.
They are false when the workspace is behind or diverged.
The aggregate workspace `current` is true only when every root is current.
Workspace root rows must cover every project root exactly once; missing, extra, or duplicate project-root IDs, paths that do not name an exact Git worktree, repositories whose common Git directory does not match the persisted project root, shallow or unreadable repositories, ambiguous remotes, missing landing branches, and inconsistent Git results are explicit errors rather than false or guessed readings.
Freshness reads the remote tip with bounded `git ls-remote` and performs zero writes to the workspace repository, including when that tip is absent locally.
Lazy object fetching is disabled on every freshness Git call, so a partial clone reports a missing landing tip as not present locally rather than downloading it on demand.
The remote bound defaults to 15 seconds and is overridable through `PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS`, a positive integer of milliseconds up to 300000; a malformed value is validated once and reported as an explicit configuration error rather than a landing-branch failure.

`get_thread_status` requires the same explicit `landingBranch` and returns this reading as `freshness` beside the persisted thread and lane state.
`list_parked_threads` accepts either an exact `project` with its required `landingBranch`, or global scope with both fields omitted.
Global scope accepts an optional `landingBranches` map from project id, root path, or unique name to that project's explicit landing branch.
These rules are stated in the tool's schema descriptions and enforced when the tool is called; the schema root is a plain object without combinators so every MCP client can load it.
It places `freshness` only on candidates whose owning project has an explicit target, and uncovered projects are returned without freshness rather than compared against another project's branch.
The parked-chat detection remains a persisted, non-resuming read, while freshness consults Git and current remote branch evidence.

### Workspace retirement

Registered clone paths are resolved by [`fm-project-mode.sh --path`](../bin/fm-project-mode.sh), whose header owns external-path and legacy registry syntax.

`list_retirable_workspaces` inspects active workspaces in one exact project against a required `landingBranch`, every active workspace by default or one exact workspace when an optional `workspace` selector narrows it.
It resolves that caller-named branch to current remote evidence rather than reading or guessing a repository default; a configured upstream can identify the remote but never replace the caller's branch name.
An optional `registryProject` names the project in the controller home's firstmate registry, resolved through `bin/fm-project-mode.sh`; only a registered `local-only` posture whose main clone is itself a Git worktree top level that some selected Playbot root resolves to, including a root in a subdirectory of that clone, makes that clone's local `refs/heads/<landingBranch>` the landing evidence instead, because such a project lands without pushing and its remote branch lags.
The result's `landingEvidence` and each root's `landing.evidence` say which evidence was used, and an explicit `refs/remotes/<remote>/<branch>` name always selects remote evidence.
Commits ahead of that evidence still count as landed when the project lands through squash-merged pull requests: GitHub's list of pull requests containing the root's head must include one merged into `<landingBranch>` of the remote's own repository whose final head is that head, or a commit present locally that contains it, so no local commit follows what merged.
Under the `local-only` posture, origin's `<landingBranch>` read through `ls-remote` also counts when it is present locally and contains the head, because a project that lands through pull requests leaves the local branch stale.
The root's `pullRequestLanding` records that evidence or the reason it was not found, the retirement audit carries it as `landedThrough`, and `commitsAhead` stays the literal ancestry reading; a non-GitHub remote, a lookup failure, an unmerged pull request, another base or repository, or a later local commit keeps the ahead commits blocking.
It reports the shared `freshness` reading, the verified landing commit when locally readable, each workspace root's exact head, every known ahead commit and subject including an empty or non-UTF-8-encoded subject, every unarchived thread state, and all tracked, untracked, and ignored paths.
Every readable row uses the full workspace-level freshness shape with `workspace`, `landingBranch`, `current`, and `roots`, including rows whose retirement inspection found a blocker.
A row whose freshness could not be read for every root reports `freshness` as `null` beside the blocker recording the cause, never a partial reading with null root entries: `landing-branch-unresolvable` names a remote landing-branch resolution failure, while `freshness-unreadable` names a local repository failure such as a shallow repository, graft or replacement-ref ancestry overrides, an unreadable Git object, or unreadable ahead/behind counts.
Local workspaces receive the shared zero-write freshness reading but skip root retirement inspection, Git status, and submodule publication checks because they are never retirable.
Local workspaces, a workspace with no persisted roots, unreadable Git state, an unresolvable landing branch, a `working` or `pending_input` chat, any missing or unrecognized unarchived chat state, a live firstmate task record naming the workspace, an ahead commit without merged pull request evidence, a tracked modification outside Playbot's tracked churn allowlist, a POSIX executable-mode change hidden by `core.fileMode=false`, assume-unchanged or skip-worktree index flags, replacement refs, and an in-progress merge, rebase, cherry-pick, revert, or sequencer are blocking evidence rather than a bare false verdict.
Tracked-content inspection compares each index object with the actual regular file, symlink target, or populated submodule head using Git's clean filters, so stat-cache shortcuts cannot produce a clean verdict.
Git evidence clears inherited repository, worktree, index, object-store, namespace, shallow-file, replacement-base, and command-line configuration overrides before inspecting the caller-selected root.
Initialized submodules receive the same recursive tracked, untracked, ignored, index-flag, and operation-state inspection, and persisted per-worktree submodule Git directories are inspected even after the submodule is deinitialized or removed from the index.
A populated submodule that cannot be inspected blocks retirement, as does a persisted submodule stash, staged index change, index flag, in-progress Git operation, or ref-, reflog-, or repository-pseudoref-reachable object not proven reachable from a stable fresh snapshot of the configured remotes.
Repository pseudoref discovery enumerates every top-level hash-only object record plus every structured `FETCH_HEAD` row, so irregular commit and tree state such as `MERGE_AUTOSTASH` and `AUTO_MERGE` cannot disappear behind a fixed name list.
Recognized head, autostash, and automatic-merge pseudorefs must parse completely; malformed mixed evidence makes the persisted repository unreadable and blocks retirement.
Every ordinary local submodule ref outside the reconstructible `refs/remotes/` cache must also match the same ref name and object identity in at least one fresh remote snapshot, while every local symbolic ref blocks because a matching resolved object cannot prove its target metadata was published.
Revision evidence disables replacement objects, and any `refs/replace/*` or repository graft metadata blocks inspection instead of being allowed to rewrite the ancestry used for a deletion verdict.
A live firstmate task record is a controller-home `state/<task>.meta`, `.lane-poll`, or `.check.sh` keyed on the workspace id, a metadata value equal to the workspace id or a path at or inside one of its roots, or an armed lane poll naming one of its chats; an unreadable record also blocks, while a controller root with no `state/` directory holds none.
Non-ignored untracked files block retirement and are returned in `blockingUntrackedPaths`, except Playbot's injected addon files under `prototype-game/addons/playbot/`: a file there is returned in `discardableUntrackedPaths` only at an exact known injected path (`plugin.cfg`, `plugin.gd`, and the `playbot_*.gd` scripts with their `.uid` and `.source` companions) or when it is byte-identical to the main clone's copy; the combined category is sampled in `untrackedPaths`.
Every Git-ignored path, including every file beneath an explicitly ignored directory, is counted in `ignoredPathCount`; ignored build output beneath a `.godot`, `.import`, `__pycache__`, `.task_tmp`, or `Builds` directory, everything under `prototype-game/addons/playbot/native/`, and exact or byte-identified injected addon files are discardable, and every other ignored path blocks with `ignored-files` unless an explicit discard authorization covers it.
Path arrays in retirement responses contain at most 50 entries; each root's `pathEvidence` supplies counts by class, a bounded sample, and the SHA-256 of its complete sorted JSONL path inventory in a private lane-state evidence file.
The destructive call re-derives the complete inventory and checks its saved digest and file integrity before invoking Playbot; changed or unavailable evidence requires a fresh list inspection.
A listing reuses an existing inventory file only after rehashing it, rewrites it otherwise, and removes superseded inventory files that neither a root's latest receipt nor any retirement audit record references.
Each injected addon entry carries an `identity` saying whether it is byte-identical to the same path in the main clone, which Playbot injects the same way.
A root whose Git metadata is gone is an orphan rather than unreadable Git: its directory is missing, or its `.git` is absent or a gitdir file naming a directory that no longer exists and Git finds no repository there.
A missing orphan directory does not block, because deleting the workspace only removes Playbot's rows and a stale Git registration, unless Git still registers it: that registration's recorded HEAD is compared against the landing tip and blocks as `unlanded-commits` naming every ahead commit, or blocks outright when it cannot be proven landed.
Because Playbot prunes every stale registration when it cannot find an orphan through Git, any orphan also blocks as `prune-would-drop-unlanded-head` while another missing detached worktree's recorded HEAD is not proven landed; the blocker lists every commit that prune would drop, and it is discardable only when every such registration's ahead commits are known.
An orphan directory has no Git ignore evidence left, so apparent build caches cannot establish that its remaining files are disposable.
A present orphan directory containing files, beyond its dangling `.git` file, gets the distinct `orphaned` verdict and returns a bounded entry and file sample with a fingerprint and the complete private path evidence, blocking as `orphaned-files` until explicitly authorized for discard, including when all remaining files resemble caches.
It blocks outright when it lies outside Playbot's `worktrees/` storage.
Because Playbot's own deletion finds a root's worktree by branch, an orphan whose branch is checked out in any other worktree always blocks.
Every row carries `discard`, naming which of its blockers an explicit authorization could clear and every unlanded commit id.
`bin/fm-playbot-lanes.mjs tracked-churn-allowlist` owns the tracked churn entries, also returned as `trackedChurnAllowlist`, and their matching rules.
Playbot's injected `prototype-game/addons/playbot/` tree, including tracked modifications and deletions, and `prototype-game/project.godot` qualify; untracked files, neighbouring directory names, extensions, and basenames do not.
Path matching preserves Git pathname identity, so a literal backslash in a POSIX filename cannot alias a slash in an allowlisted path.

`retire_workspace` accepts only one exact active workspace id returned by inspection, the same explicit `landingBranch` and `registryProject`, and `confirm: true`.
`list_retirable_workspaces` accepts an optional exact `workspace` selector to keep a one-workspace safety inspection bounded in projects with many active workspaces.
There is no bulk destructive form.
An optional `discardLocalChanges` object records a captain's explicit authorization for that one workspace: `authorization` holds the captain's words, `allow` names the discardable blocker codes `tracked-modifications`, `untracked-files`, `ignored-files`, `orphaned-files`, `unlanded-commits`, or `prune-would-drop-unlanded-head`, and `commits` must list every exact commit id those blockers would drop, including other registrations' commits a prune would drop, exactly when either code is allowed.
Any blocker it does not name, an unlanded commit it does not name, or a named commit that is not currently unlanded refuses with the uncovered blockers, and active or uncertain chats, the Local workspace, live task records, and unreadable evidence are never discardable.
For an existing lane task whose workspace is being discarded, `fm-teardown.sh <id> --force --discard-authorization '<captain words>'` is the guarded owner of both operations.
It requires the captain's verbatim words, refuses a working or parked turn, records the workspace branch heads and exact unlanded commits under `data/<id>/discard-retirement.json`, and retires the Playbot workspace before removing the task record.
The lane's own locked task record is exempted during that one guarded delete; other live task records still block.
It repeats the complete inspection immediately before action and calls Playbot's own `workspace:delete` IPC with `preserveWorktrees: false`; Playbot removes registered worktrees, while the tool never changes Playbot's database itself.
A failed immediate recheck returns that complete structured inspection, including the blocking chat states and tracked, untracked, and ignored paths, without calling the destructive IPC.
After Playbot reports success and its workspace rows are gone, the tool itself removes each present orphan directory, only while it is still an orphan inside Playbot's storage, not a symlink or registered worktree, and matches the inspected inventory fingerprint, because Playbot finds worktrees through Git and cannot remove it.
It then verifies that the `workspaces` row, every `workspace_roots` row, worktree directory, and Git worktree registration are gone, then deactivates every durable lane route naming the workspace and serializes a complete mode-0600 private audit record under the lane state directory.
The audit append rolls back an incomplete trailing record, rejects an unreadable completed record, syncs the file, and syncs its directory entry on first creation before reporting success.
Each root resolves remote evidence independently so worktree-specific Git configuration cannot borrow another root's remote or commit.
The immediate inspection captures whether each Git worktree registration existed, and post-action reconciliation reports a registration as removed only when that captured registration changed from present to absent.
Retirement enumerates every route file strictly and validates its version, filename-bound id, active flag, endpoint identities, workspace identities, and timestamps, so malformed or unreadable route state makes post-action cleanup incomplete instead of disappearing from the result and audit.
Durable route mutations share one cross-process lock whose complete owner record is atomically published with acquisition and includes a timezone- and locale-independent process start identity.
Its acquisition, dead-owner recovery, and ownership-checked release run through a transactional shared gate, so concurrent reapers cannot unlink a replacement generation, release cannot race a contender's observation, and short owner-record writes cannot publish an unreadable lock.
The serialized mutation preserves a concurrent retirement deactivation and re-reads every matching route as inactive before post-action cleanup can be complete.
That record names the time, project, workspace, workspace paths, exact root heads, explicit landing branch and verified landing commits with their remote or local evidence, the discard authorization verbatim with every discarded tracked, untracked, and ignored path and unlanded commit, every removed orphan file, affected lane routes, IPC outcome, and removal verification.
If the IPC succeeds but database, directory, or Git-registration verification is incomplete, the tool returns `deleted: false`, `partialAction: true`, `postActionComplete: false`, the full reconciliation, and a warning against blind retry.
That incomplete outcome preserves matching active routes because the workspace still exists or its removal is uncertain.
If removal verification is complete but route cleanup or audit append fails, the tool returns `deleted: true` with `postActionComplete: false` and exact problems because the workspace deletion is verified even though post-action work remains incomplete.
If Playbot rejects the deletion after removing anything, the tool compares every exact database root row with its pre-action baseline, reconciles every directory and NUL-parsed Git worktree registration, appends a partial-action audit, returns the exact removed, added, remaining, and uncertain evidence with the error, and warns against a blind retry.

## Lane lifecycle

`dispatch` resolves an existing worker chat or creates an empty one and sends the task through `threads:send` on older Playbots or `threads:sendMessage` on 0.157.0.
The newer send returns thread ids rather than a delivery snapshot, so the server reads `threads:getSnapshot` after acceptance before reporting whether Playbot sent or held the task.
Dispatch returns `workspace.roots` from fresh Playbot registration, including the branch names Playbot actually created; use those names to regenerate a named brief when Playbot ignores the requested branch, or omit `--lane-branch` to keep the workspace's own branch.
If that read-back fails after dispatch created a chat, it stops before sending and names the created workspace and chat, which stay in place for a deliberate `send_message` once the workspace reads back; into an existing thread it still sends, returning `workspace: null` with a warning that no branch was observed.
Generated ship briefs carry an execution marker checked by ordinary spawn and by Playbot dispatch for inline briefs; unmarked legacy or custom messages remain supported.
A lane's instructions are generated by `bin/fm-brief.sh --lane`, whose `--help` owns that scaffold's syntax and what lane mode changes; a lane brief is written to need no dispatch-time override, so the dispatched task should point at the brief and describe the work rather than restate its branch, base, or delivery rules.
With `newWorkspace`, it requires an explicit `landingBranch`, creates the isolated workspace and worker chat, reads the workspace's `freshness`, and returns that evidence with the dispatch result.
`landingBranch` is valid only together with `newWorkspace`; passing it when dispatching into an existing workspace or thread is rejected before any chat is created or message sent, because freshness for an existing workspace is read with `get_workspace_freshness` or `get_thread_status`.
The landing branch and the root-settle budget are both validated before any workspace is created, and an unreadable post-creation workspace stops dispatch before the task is sent with an error naming the workspace and chat that were already created.
Playbot can make that new workspace's row readable before it commits the workspace's root rows, so exactly one shape is re-read on a bounded schedule: incomplete root coverage of the workspace this call just created, meaning rows that have not arrived yet.
Each attempt is a real read of current Playbot state, and the verdict is always that read's, never an assumption that enough time passed.
The budget defaults to 30 seconds, is overridable through `PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS` as a positive integer of milliseconds up to 300000, and a malformed value is an explicit configuration error before anything is created rather than a refusal that already left a workspace behind.
When a re-read happened, the result carries `workspaceSettle` with the milliseconds waited, the number of reads, and the budget, so the race is visible rather than inferred from silence.
Nothing else is ever waited on: registered roots that are extra or duplicated, an unreadable root, an unresolvable landing branch, and every other blocker refuse on the first read exactly as they always have, and a caller-supplied existing workspace is never re-read because its state is not this call's to wait on.
Once a re-read has happened, any refusal that follows it - the budget spent with the rows still missing, or a later read that could not be resolved at all - names both created ids, says how long it waited, and states the recovery: the workspace and chat both still exist, so once that workspace reads fresh the task is delivered with `send_message` against that chat rather than by dispatching again.
Dispatch never deletes either one; workspace deletion is destructive and belongs only to the guarded retirement path above.
The message can enter a non-selected project and does not require changing UI focus.
For a Playbot-chat caller, `dispatch` also records a durable worker-to-controller route.

A normal-terminal caller has no chat to wake, so polling is the only supervision available to it, and `dispatch` arms that poll itself rather than naming tools and leaving the caller to remember.
It writes `state/<taskId>.check.sh` under the configured controller root, binds it through `bin/fm-check-register.sh`, and reports the outcome in the result's `supervision` block: `mode`, the `taskId` and whether it came from the argument or the workspace, the `check` path, and `armed`.
The armed poll reads persisted Playbot state only, so it contacts Playbot not at all and resumes nothing.
It stays silent while the worker is `working` and prints one line when the worker parks on a card, stops without one, becomes unreadable, or cannot be read at all, which is why a poll that failed reports the failure instead of passing as silence.
A persisted `pending_input` is a candidate on exactly the terms `list_parked_threads` describes, so the wake line says so and names `get_thread_card` as the confirming read.
Every branch that can print fires on a difference from the last observation and never on a condition merely still being true, with one deliberate exception: a parked worker keeps firing each check interval, because answering the card is what resolves it and a worker that is still parked still needs its supervisor.
A delivered worker that stopped or became unreadable is news exactly once, so that is reported on the change into it and the poll then retires itself, removing the check, its trust binding, and its private `state/<taskId>.lane-poll` record of what it last saw.
If executable-check removal succeeds but trust or sidecar cleanup fails, the wake reports those files as orphaned artifacts instead of claiming the removed check remains armed.
An idle worker whose dispatched task Playbot is still holding has not stopped, it has not started, so it is reported as that once and the poll stays armed and then quiet until the persisted observation changes.
A queue that cannot be read counts the same way, because unreadable is not proof of delivery, and retirement is irreversible while an extra wake is not.
That record holds the observed status and `updated_at`, Playbot's task-specific delivery verdict, worker and message identities, and a task acceptance boundary initialized from a fresh post-send `last_user_activity_at` and advanced by exact-message acceptance evidence.
If that post-send refresh is unreadable, no earlier timestamp is trusted as the new task's boundary, so delivery remains unconfirmed and the poll stays armed.
A terminal observation must fall after that acceptance boundary, so an earlier turn reaching `ready` cannot retire the new task while a fast accepted turn that finishes before the first poll remains visible.
A queued, sending, or recall-pending verdict advances only when that worker session's persisted rollout records the exact client message id after the task acceptance boundary.
A ledger turn binding, same-worker `not-recallable` outcome, or failed recall without that exact timestamp leaves supervision armed and promotable by a later poll, while bare queue disappearance remains armed because Playbot's UI may have recalled the message.
A worker that genuinely never began leaves its row untouched, so the pair holds the poll silent and armed for it while still reporting the one that finished.
If that record is missing the poll reports the observation state as unreadable and remains armed, because it cannot prove that the executing snapshot still owns the live check generation or that the task was delivered.
Firstmate's task teardown removes the poll artifacts with the matching task identity.

A lane has no shell endpoint or steering inbox, so a test-service completion for a `kind=lane` task is delivered into the lane's own chat instead.
The test service's completion hook calls `bin/fm-send.sh` as a durable producer, and fm-send hands that notice to `bin/fm-lane-send.sh`, which sends it through `send_message` addressed only by the lane's recorded `playbot_project`, `playbot_workspace`, and `playbot_thread`, so the worker resumes without firstmate relaying the result.
A `queued` or `unknown` verdict is never resent, on the rules below, and an `unknown` one also queues a firstmate check wake to confirm the chat by hand.
A `failed` verdict, a lane-tool error, or a record missing its project or thread reports the delivery as failed, so the test service retries and then raises its usual undelivered-completion check wake.
`bin/fm-lane-send.sh`'s header owns that exit contract, and an ordinary steer to a lane is still refused.

For a terminal dispatch with an explicit `taskId`, an existing dispatchable backlog item and durable brief can supply a task that has not been spawned through a shell harness.
When its metadata is absent, dispatch creates a private `kind=lane` identity before sending, retaining the selected workspace, thread, landing branch, spawn incarnation, and the caller's explicit `mode` under the task locks.
Dispatch requires that explicit `mode` (`no-mistakes`, `direct-PR`, or `local-only`) whenever `taskId` arms a new lane identity and refuses instead of defaulting one, because `bin/fm-merge-local.sh` only ever lands a recorded `mode=local-only` lane; `no-mistakes` and `direct-PR` lanes ship through their own existing pipelines.
An existing task record is preserved, and a retired, held, blocked, or otherwise unavailable work item cannot mint a replacement identity.
Appended bookkeeping fields retain their last value, while duplicate identity fields are refused.
Eligibility is checked before any workspace or chat is created, and the refusal names its cause (missing brief, missing backlog item, held/blocked/closed row, lock timeout, or unreadable record) without sending.
If recording the identity fails after a worker was created, the error names that workspace and chat so the task is dispatched to them again instead of to a new pair.
When a `taskId` has a durable brief, dispatch applies the same open-question dependency gate as `bin/fm-spawn.sh`, through `fm_oq_dispatch_check` in `bin/fm-open-questions-lib.sh`, which owns the line forms and refusal wording: a project whose registry entry declares a register needs the brief's `# Open-question dependencies` section (which `bin/fm-brief.sh --lane` scaffolds), and a missing section, an unfilled or malformed one, or a question still open without a dated scoped provisional default refuses before any workspace or chat is created.
After the dispatch workspace reads back it also checks the named questions against the register on that workspace's base, and a refusal there after creating a worker names the workspace and chat to dispatch to again.
`bin/fm-crew-state.sh` reads that lane's persisted Playbot state; an idle chat alone does not imply that its task is complete.
While a poll is armed, its task delivery and post-acceptance completion evidence also constrain state reads and teardown, so an earlier `done` declaration cannot retire a newly dispatched task.
`bin/fm-teardown.sh` retires its local identity and poll only after a completed declaration and a landed workspace, while preserving the Playbot workspace, chat, and durable brief.
For work finished through other commits, the operator may use the script's lane-only `--landed-via` path after confirming the named commits represent the lane's work; teardown verifies each commit against the recorded project's local landing branch and records the resolved hashes in the task's durable `data/<id>/retirement.md` record.
A worker chat that was archived or deleted in Playbot no longer blocks that retirement provided its queue still reads empty, and an active chat still has to be idle with an empty queue; `--force` skips only the declaration check, never the landed-workspace check.
Once Playbot has archived the workspace itself, the delivery sidecar cannot confirm completion, or a root's local worktree is gone, landed-ness can no longer be read from the local workspace, so teardown instead proves it against the project's own registered clone and the task's recorded landing branch, and refuses rather than guess when that proof is unavailable.
Dispatch and teardown follow the controller's backlog policy; manual mode leaves backlog transitions to the operator.
A failed backlog start removes the provisional identity so retry must complete the transition before sending.
Lane teardown delivers any parent-channel outcome before removing records and clears task runtime files through the shared teardown cleanup.
The lane metadata and read mechanics are owned by [bin/fm-playbot-lanes.mjs](../bin/fm-playbot-lanes.mjs).
For a named lane, `dispatch` accepts `routingRule` and `routingReason` from the resolved intake and records the model, effort, and start time read back from Playbot's persisted chat row.
The routing ledger prices the lane's bound harness session at teardown and `summary --include-playbot --state <state-dir>` includes chats outside lane identities through read-only Playbot stores.

`taskId` is optional and the workspace id is used when it is absent, so `dispatch` still attempts to arm the poll; a workspace-keyed poll is not retired by firstmate's task teardown and the result says so.
A `taskId` that is not a string is treated as absent and takes that same fallback, because coercing one would key the poll on a name no teardown matches.
`state/<taskId>.check.sh` is a name firstmate's merged-PR poll owns too, so neither owner may overwrite the other and both refuse by name instead.
Arming only ever replaces a check this server generated, so a merged-PR poll or any other check already armed for that task id is left untouched and the arming is refused instead.
In the other direction `bin/fm-pr-check.sh` refuses to arm over a lane supervision poll, naming both owners and the task id and exiting with the status it reserves for that one refusal, rather than silently destroying the only supervision a dispatched worker has.
That collision remains until proven delivery lets the lane poll retire on a terminal state or a matching task teardown removes it; failed, recalled, or unconfirmed delivery deliberately remains armed.
That refusal costs merge detection and nothing else, because `bin/fm-pr-merge.sh` continues past that reserved status alone and every other `bin/fm-pr-check.sh` failure still aborts the merge exactly as before.
Keying on the status rather than on the recorded `pr=` is what keeps that true on a re-run, where an earlier successful run has already left `pr=` in the task metadata and it proves nothing about this one.
A supervision poll never blocks a merge, because losing detection is a degradation firstmate recovers from by hand while a blocked merge stops real work.
A failed arming never turns a delivered task into an error: the result carries the delivery verdict beside `armed: false`, the reason, and a warning that nothing is polling the worker.
A Playbot-chat caller is reported as `mode: "routed-wake"` and arms nothing, because its lane already delivers.
`create_chat` arms nothing either: it starts no agent turn, so there is no worker to supervise until a `dispatch` sends one a task.

Playbot accepts a message it cannot deliver yet and holds it in a queue the sender is never told about, so `send_message` and `dispatch` report a `delivery` verdict taken from the thread snapshot Playbot returns.
`delivered` means the agent's turn accepted the message, `sending` means it is in flight, `queued` means Playbot is holding it and the worker has not seen it, `steering` means Playbot marked that exact message for the active turn, `failed` carries Playbot's own reason, and `unknown` means Playbot returned no usable confirmation.
For the initial send verdict, `unknown` covers only a Playbot that returns no snapshot at all; an initial snapshot returned without the queued or outbound projection is refused by name, like every other changed shape, rather than passing as an old Playbot.
Only `delivered`, `sending`, and `steering` mean the message is on its way.
A `queued` verdict is cured by answering the chat's card, dropping the held message, or deliberately promoting that exact message with `force=true`, never by an ordinary resend, because a resend adds to the pile and a later drain replays superseded instructions in order.
Every chat view also carries `queuedCount` from the persisted queue, so a pile is visible without asking for it.
`queuedCount` is `null`, never `0`, when that persisted ledger is present but not in a shape these tools can read, so an unreadable queue can never be mistaken for an empty one.

`send_message` accepts `force=true` as an explicit opt-in for a message that Playbot's post-send snapshot reports as queued.
The MCP then addresses that exact thread and message id through `threads:steerMessage`, which calls Codex `turn/steer` for the current turn rather than stopping it.
The active turn continues, and the result reports `delivery.state: steering` plus `force.state: applied` only when Playbot's response snapshot, or a follow-up snapshot on 0.157.0, marks that exact message `steering: true`.
If the post-steer snapshot retains that exact message id without marking it as steering, the MCP reports the message as queued, sending, or failed from Playbot's evidence without claiming force was applied.
If a readable post-steer snapshot omits that exact message id or substitutes a different id, the MCP reports `delivery.state: unknown` and `force.state: not-applied` rather than treating absence as delivery evidence.
If the steering response is missing or unreadable, both immediate steering and delivery remain `unknown`, because the original send already reached Playbot but its post-action state cannot be proved safely.
`dispatch` exposes the same flag because its existing-thread path is the same steering surface; a newly created or idle chat normally reports force as not needed.
Force never selects or focuses a chat or workspace, never calls `threads:stop`, and never creates or archives anything beyond the normal `dispatch` request itself.

The global Stop hook is inert for every chat that has no active route.
For a routed worker, it reads the completed Codex turn id and final message from the persisted rollout, ignores an already delivered turn, and sends one marked follow-up to the controller chat.
Playbot queues that follow-up when the controller is busy, so the controller receives another turn without a fixed polling interval.
The wake reads the same delivery verdict as every other send, and a `failed` verdict does not record the turn as notified, so a wake Playbot rejected stays eligible for the next hook run and is written to `last-hook-error.json` instead of disappearing silently.
A `queued` verdict is recorded as notified, because Playbot does deliver it once the controller's turn frees up.
A send Playbot accepted whose verdict could not be read is recorded as notified on that same rule - Playbot has the message - with the unreadable verdict kept on the route and in `last-hook-error.json`.
Only a send that never reached Playbot stays eligible for retry, because resending a wake Playbot already holds would grow the very queue this surface exists to expose.
An `unknown` verdict is classified by the chat-creation API this Playbot exposes: a pre-0.94 Playbot returns nothing from `threads:send`, so `unknown` carries no information there and the wake is recorded, while a Playbot whose send path can report a verdict returning no snapshot is a real anomaly, so that wake is recorded in `last-hook-error.json` and stays eligible for retry rather than being lost silently.

`close_lane` disables notification without archiving either chat.
`archive_chat` is a separate explicit action and requires `confirm=true`.

### Engine readiness

Before engine-dependent dispatch, `get_engine_readiness` reads one exact project's workspace without activating a project, resuming a chat, or starting an engine session.
It reports app and bundled addon versions, Playbot's detected Godot projects, workspace addon versions and every required file's byte identity against that bundle (including native files), stored and canonical project paths, and the executable selected by an existing headless session.
On Linux, a connected headless session can confirm its selected native binary from Playbot's reported PID when the bounded launch log has expired; the live process must be named Godot, have `--headless`, and have a `--path` resolving to that exact project.
`PLAYBOT_LANES_APP_RESOURCES` can identify the packaged app's resources directory when running-process discovery is unavailable; the script header owns its discovery and version-binding mechanics.
An editor preference or PATH candidate is insufficient selection evidence because Playbot checks executable compatibility before choosing it.
Unreadable evidence remains `unconfirmed`; the tool never runs the candidate executable to fill that gap.
The engine snapshot IPC contract is classified by capability, never by an app-version allowlist: the tool calls `engine:listWorkspaceProjects` and validates the shape it returns, so a Playbot version it has never seen is admitted when the contract that version actually exposes matches.
An allowlist is what this replaces, because it strands every engine-dependent lane on the next Playbot upgrade until someone extends the list.
The report's `ipc.contract` carries the classification, the observed app version, the versions already verified end to end, and a detail line.
`version-verified` means the app version is on the verified list and the channel returned the expected contract; `capability-verified` means the version is not on that list and the channel nevertheless returned the expected contract, so the read proceeds on probe evidence alone and the detail names the currently verified versions, then says to re-verify the observed version and add it to that list once a focused read confirms the whole engine surface.
`channel-missing`, `shape-changed`, `call-failed`, and `unprobed` are the failing classifications, and each of them refuses engine-dependent dispatch as `unconfirmed`.
A version on the verified list whose channel shape changed still refuses, because the returned shape is what is trusted rather than the version string.
Readiness reports the live Playbot bridge separately from the engine handshake, because reading persisted project and workspace state proves only that Playbot's own database parsed.
The report's `ipc.bridge` is `reachable` only when Playbot answered `app:metadata` over its own DevTools bridge; an unreachable bridge leaves the engine contract `unprobed` with no engine read attempted, rather than reporting a channel fault that was never called.
Each project report carries `bridge` for the engine's own handshake against that exact project path, with `connected`, `not-connected`, or `no-session` plus the observed lifecycle status and startup activity.
A routed session whose handshake has not completed raises its own `bridge-not-connected` reason naming that exact path, so a stalled connection never reads the same as a session that was never there.
Each project report also carries `graphicalCapture`, which is `unavailable` with reason `headless-display-driver` when the routed session is a headless engine, because that display driver cannot supply rendered editor screenshots.
This diagnostic attempts no capture, so any other session is `unproven` rather than `available`.
A brief whose completion needs rendered editor evidence declares `requiresGraphicalCapture: true` on `dispatch`, which then refuses before creating a chat when any detected project reports `unavailable`, applies the same check to the re-read before sending and names the created chat and workspace if that later read refuses, and refuses that field outright beside `engineDependent: false`.
Omitting it declares that the task's completion needs no rendered editor evidence.
Playbot's bundled resolver reads the engine executable override from `PLAYBOT_DATA_DIR/godot-editor.json`, which resolves to `~/.playbot/godot-editor.json` on a default install, and not from `~/.config/@playbot/desktop/godot-editor.json`; editing the desktop config therefore changes nothing about engine selection.
A selection change is proven only by the launched process, such as the `selectedExecutable` this tool reads from a live headless process or an existing launch log, never inferred from a settings file having been written.
For Playbot 0.124.0 on a symlinked home, use `get_worktree_root` to inspect the effective storage path and `canonicalize_worktree_root` to select its canonical spelling through Playbot's own settings IPC before creating a workspace.
That setting changes the path Playbot records for future workspaces, while existing workspaces retain their recorded paths.
After creating a Godot workspace, `prepare_engine_workspace` uses Playbot's engine IPC to install missing bundled native addon files in that exact idle workspace and verifies complete byte identity before engine validation.
The tool refuses a stored project path alias and addon drift beyond missing native files.
When landing speculation is off, keep the front car's rebased branch in its registered Playbot workspace; Playbot's engine session is tied to that workspace's project path, so a separate Git worktree does not move the session with the branch.
Before a front rebase, `bin/fm-playbot-uid-collisions.py check <target-sha>` compares real untracked paths with the target tree and reports both source counts and every collision.
Its `preserve <target-sha>` action moves only valid colliding `.gd.uid` sidecars into an ignored, byte-verified manifest in the same workspace and refuses other collisions; retain that backup until every preserved UID is accounted for, and never overwrite a UID that the new head tracks.
After a rebase removes or renames a script, `reset_engine_workspace_cache` uses Playbot's `engine:controlInstance` `reset` action for the exact registered headless project path, then returns a new readiness report.
It requires a full expected Git head, the registered branch, a clean tracked tree, one canonical project path, and the complete bundled addon; if readiness remains pending, re-read it before running tests.
The action is the same headless clear-cache control exposed in Playbot's engine UI; it can replace a stale removed-script cache without restarting Playbot.
Before farm certification, run the affected tests locally on the exact committed head through this session; if it remains unavailable, submit those tests in a focused farm request first, state the engine blocker and test selection, and require that request to pass on the same head.
Playbot 0.124.0's system instruction prohibits an agent from running Godot through its shell even in a `full-access` chat; a direct `!` shell command sent by the user/controller runs through Playbot's `thread/shellCommand` route and can run the project's native automation.
The agent can use `execute_engine_code` for engine state; a GDScript runner must return its result because `print()` alone leaves the tool's returned text empty.
The diagnostic distinguishes `addon-drift`, `missing-addon-files`, `startup-pending`, `bridge-not-connected`, `identity-admission-risk`, an observed `identity-admission-rejected`, generic `engine-failure`, and `unconfirmed`, retaining all reasons when several apply.
A Flatpak or other observed namespace launcher and differing stored/canonical paths are admission risks, while `connectionBlocked` alone does not prove a PID rejection.
Readiness requires an existing routed connected session reporting the current loaded addon, complete matching disk bytes, and a readable native launch executable with no reported failure or identity risk.

`dispatch` requires confirmed readiness by default and re-reads the destination immediately before sending.
Set `engineDependent: false` only for work whose completion needs no engine execution, capture, or validation; omission and `true` both enforce the guard, and non-booleans are rejected.
Existing workspaces are checked before chat creation and re-read before sending.
Engine-dependent `newWorkspace` dispatch is refused before anything is created, because a freshly created workspace has no connected engine session; file-only `newWorkspace` dispatch retains the root-settle/freshness guard.
Do not bypass a readiness refusal through `send_message`; use that tool for engine work only after a fresh readiness verdict is confirmed.
Choose `newWorkspace` for isolation, and verify capability separately: it provides no shell-permission or engine-policy workaround.
When readiness fails or remains unconfirmed, dispatch engine-dependent validation to an ordinary worker whose instructions permit the project's pinned native validation route, recording the exact commit and workspace validated and the engine assertions still unverified.
File-only work can proceed under its explicit declaration.
This diagnostic does not authorize changing Playbot settings, executable selection, or PID records.

When an engine call yields `Script running`, poll that existing call within the chosen execution budget and preserve its final underlying result.
The yield means the call is pending; it is not an engine error or proof of an engine timeout.
If the budget ends and the call is terminated, report cancellation and the elapsed budget, preserving any observed diagnostic without inventing a final failure.
Avoid repeated engine calls while readiness is already known to fail, and keep bridge repair and capture-pipeline repair in separate work records.

A confirmed readiness verdict certifies engine execution, not a full-suite verdict.
A project's full suite is a shell-launched runner that reports its own result, so the suite is certified by a shell-capable worker running that project's pinned suite runner and recording the exact commit with the runner's own verdict.
The engine bridge is not a full-suite entry point: an expected negative-path `push_error` diagnostic a test deliberately triggers can pause a bridge-driven run, and that pause is the bridge stopping at a diagnostic rather than the runner reporting a failure, so a bridge-driven run must never be reported as the suite's verdict.
An engine run still supplies engine-state and authoring evidence on the separate terms above, so keep the two apart instead of asking one to certify the other.
When a lane's validation is defined by its suite runner's verdict, route that suite to the shell-capable worker that can run it and record the engine assertions left unverified, exactly as an unconfirmed readiness verdict is routed; the routing reason names the suite runner, not a readiness failure.

### Owned companion import

An operator can generate lane `.gd.uid`, `.gdshader.uid`, `.gdshaderinc.uid`, and asset `.import` companions with `node --no-warnings <Firstmate-code-root>/bin/fm-playbot-lanes.mjs lane-import - < <operator-request.json>` from the exact registered lane Git root.
This is the supported option B when a lane has no usable engine bridge; LLM implementation workers must never invoke it with real Godot.
An optional `importTimeoutSeconds` (default 900, maximum 3600) bounds each import run so a cold full-project import can finish.
The JSON contract and execution/recovery mechanics belong to [`fm-playbot-lane-import.mjs`](../bin/fm-playbot-lane-import.mjs).
The command runs locally on Linux workstation and server hosts, reads existing Playbot registration without IPC, resolves stored path aliases to one exact physical checkout, and requires the current Git branch and full head to match the operator request.
An in-place branch rename may leave Playbot's stored branch name stale; the result reports that name as `registeredBranch` while `branch` reports the verified Git branch.
It changes no Playbot session or engine setting and establishes no engine-readiness or suite verdict.

The operator supplies an exact companion inventory for the task; an entire landing-base diff is insufficient task ownership because it can include other lanes' work.
The command checks each authorized companion against a committed changed script, shader, or asset and requires the explicit landing branch's actual merge base to match the full `Guide-check-base` trailer.
Uncommitted project inputs, ambiguous ownership, hidden index flags, Git operations, version drift, and unexpected output refuse rather than broaden that inventory.
Unrelated staging and work outside the Godot project survive, injected addon bytes are backed up and preserved even when drifted, and generated commits contain only authorized companions.
If the import itself rewrites, adds, or removes a file under an injected `addons/playbot` tree (such as a `.gd.uid` or `.gdextension.uid` sidecar), the command restores the pre-import bytes from that backup, lists the paths in `restoredAddonChurn`, and never commits them.
An import that changes source, addon, or unrelated files leaves those mutations and the private evidence intact for inspection.
A failed committed-head import-clean check retains and reports the generated head as well; it never rolls back prior work.

For FrogPile, set `importCleanGuard` to `scripts/check_import_clean.py` so the existing native gate runs the pinned import on the resulting committed head and creates its own receipt.
A later check uses the same request with `mode` set to `check` and `expectedHead` updated to the generated head.
The import uses recovery mode plus fresh private XDG settings and an empty SDK, so plugins do not load and the normal Android exporter cannot discover the host ADB binary.
Self-contained Godot installs are refused because they bypass XDG isolation.
Godot documents the import and recovery flags in its [4.7 command-line reference](https://docs.godotengine.org/en/4.7/tutorials/editor/command_line_tutorial.html); its [Android exporter](https://github.com/godotengine/godot/blob/4.7-stable/platform/android/export/export_plugin.cpp) explains why recovery mode alone does not isolate ADB.
The behavioral regression is [`fm-playbot-engine-readiness.test.sh`](../tests/fm-playbot-engine-readiness.test.sh), which exercises the operator CLI with temporary Git worktrees and a fake engine only.

### Addon preservation

Lane workers run `node --no-warnings <Firstmate-code-root>/bin/fm-playbot-lanes.mjs addon-guard reset <ref>` for a base-check-authorized reset and `addon-guard stash` for stashing, rather than raw Git reset/stash commands.
`fm-remote-landing.sh` uses the same guard's `remote-checkout` and `remote-rebase` operations when importing or rebasing a `kind=lane` workstation task, after resolving its branch from Playbot's recorded workspace identity.
The command binds the current Git worktree to one registered Playbot workspace, discovers every Git-visible Godot project with an `addons/playbot` tree, and requires each such addon to be complete and match the observed app bundle before mutation.
It reads only `app:metadata` and the packaged bundle, so it does not depend on the version-pinned engine snapshot IPC; a worktree with no addon tree preserves nothing and still applies every other check.
Reset preserves every tracked, untracked, and ignored addon file, including native files, restores their exact bytes and modes after Git, and verifies them against a fresh app-bundle read.
`lane-rebase <target>` is the supported way for a lane worker to rebase onto a new tip.
It snapshots the addon trees with modes, resets only the tracked addon paths to `HEAD` and removes only the untracked and ignored addon files, runs `git rebase <target>`, then restores the snapshot bytes and modes and verifies them against the app bundle.
Untracked addon copies byte-identical to files the target newly tracks, and Playbot-rewritten or deleted tracked addon files such as `.gd.uid`, therefore never block it.
Untracked paths outside the addon trees, such as the duplicate root project or task notes, are left untouched and are not a reason to refuse unless the target would write over one.
It refuses before Git runs on tracked product changes outside the addon trees, and on a real conflict it aborts the rebase, restores every addon file, and names the conflicted paths.
Stash excludes the exact addon trees from its pathspec and verifies their bytes afterward; it does not stash the injected helpers.
The reset guard additionally refuses backward/divergent history, hidden index flags, untracked product files, and tracked product changes outside the addon trees.
The only tracked changes it reverts outside those trees are paths on the tracked-churn allowlist (such as `prototype-game/project.godot`), whose diff it prints before resetting; the lane brief requires disclosing that diff first.
An incomplete or stale addon requires a supported Playbot update before either operation; the guard does not silently install files from a different app version.
Its header and CLI help own supported flags and backup mechanics; any failed operation names the retained complete backup for recovery.
This preservation is independent of the retirement churn allowlist and grants no permission to discard addon or product edits.
Before engine validation, run `addon-guard verify` and obtain a fresh confirmed engine-readiness verdict.
Before every product commit, run `addon-guard check-index`, which refuses staged addon changes; stage product paths explicitly so injected files stay out of the commit.
Keep failed guards and engine validation still needed in the work record.

## Question cards and held messages

A Playbot worker that asks a question parks until someone chooses an option, and an ordinary text send does not reach it while it waits.
Forced steering can attach an instruction to that active turn, but it does not answer or dismiss the card, so the worker remains parked until the card is resolved through the dedicated answer surface.
`list_parked_threads` is the optionally project-scoped detector: it reads persisted status, resumes nothing, and contacts Playbot not at all, while explicit project targets can add workspace freshness from Git.
Its results are candidates rather than findings, because Playbot reports a merely rehydrated chat as `pending_input` whether or not it is actually parked.
It shares one scope with the thread resolution described above and takes no parameter that widens it, because the confirming read has none to match, so every candidate it offers is resolvable by the `get_thread_card` pointer it hands back; an archived chat, and any chat in an archived workspace, is offered by neither.

`get_thread_card` is the confirming live read for one named chat, returning each pending question's exact text and option labels alongside the chat's held messages.
Reading a live snapshot resumes a chat that has not been resumed since Playbot started, exactly as opening that chat in the Playbot window does, and starts no agent turn.
Keeping the detector persisted and the confirmation live is what keeps that resume off a fleet-wide poll.

`answer_thread_card` answers one question card, which is the same call Playbot makes when a human clicks an option.
Playbot resolves a request id against a single process-wide registry, so a valid id paired with the wrong chat would answer a different worker's card; the tool therefore re-reads the named chat's live cards and sends only an id that read found on that chat.
An answer is the option label passed through byte for byte as it was read, untrimmed and unrewritten, because Playbot's own renderer uses each option's label as its answer value and an altered label no longer matches the option.
Skipping a card is an explicit `skip` rather than an empty answer set, so an empty object cannot skip by accident.
Answering only some questions on a multi-question card is allowed, because Playbot's own renderer allows it, and the result reports `partial` with the question ids that received no answer so a partial response can never read as a complete one.
A response Playbot already had in flight for that request is reported rather than refused: the underlying call refuses a second response to an already-resolved request on its own, and refusing here would also block a legitimate retry after a response that stalled.
Approval and MCP cards are reported for context but are not answerable through this tool.

`list_queued_messages` and `drop_queued_message` make the held queue visible and withdraw a superseded instruction instead of resending it.
A message that has already been delivered reports `not-recallable`, which is an outcome rather than an error.

## State and compatibility

Private route and hook state defaults to `~/.playbot/mcp/project-chat`.
The integration reads Playbot's application and Codex SQLite databases but never writes them directly.
Chat creation, message delivery, archive, and guarded workspace retirement operations go through Playbot's Electron IPC handlers over the local DevTools socket.

The current adapter targets Playbot 0.94.0 and newer and Node.js 22.5 or newer, with a detected fallback to the pre-0.94 channels that were verified against Playbot 0.93.1 on Linux.
Linked planning and execution model selection is verified against Playbot 0.107.0 on Linux.
The card, snapshot, queue, and forced-steering channels were verified against Playbot 0.95.x; the thread snapshot envelope was re-verified against Playbot 0.117.0, and every version-sensitive result names the verified versions or the exact internal mechanism so a mismatch is visible rather than inferred.
Playbot 0.117.0 wraps the thread state under `state` in a stream envelope; the adapter reads either that observed envelope or the earlier flat snapshot and still refuses missing projections.
A channel Playbot no longer registers, or a snapshot missing a field these tools read, is refused with the missing channel or field and the observed version named; nothing falls back to driving the visible window.
`doctor` reports the same observed version as `playbotApp`, with `verifiedVersions` naming the 0.95.x channel verification and `snapshotVerifiedVersions` naming the separately verified `threads:getSnapshot` read.
Playbot's private IPC is not a published compatibility surface, so a Playbot update requires rerunning `doctor` and the focused test before relying on cross-project delivery.
Current empirical evidence is recorded in [verification/supervision.md](verification/supervision.md#playbot-lanes).
