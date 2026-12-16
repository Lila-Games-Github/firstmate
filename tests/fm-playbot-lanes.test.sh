#!/usr/bin/env bash
# Hermetic behavior tests for bin/fm-playbot-lanes.mjs.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-outcome-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-outcome-helpers.sh"

# This suite is entirely Node-driven, so a missing runtime used to make it
# print one ok line and exit 0 - a green run that proved nothing. Resolve a real
# runtime even when PATH lacks it, and fail loudly when there genuinely is none.
fm_test_require_node "fm-playbot-lanes"
pass "fm-playbot-lanes: node $("$FM_TEST_NODE_BIN" -p 'process.versions.node') resolved at $FM_TEST_NODE_BIN"

TMP_ROOT=$(fm_test_tmproot fm-playbot-lanes)
export FIXTURE_ROOT="$TMP_ROOT/fixture"
export PLAYBOT_DESKTOP_DIR="$FIXTURE_ROOT/desktop"
export PLAYBOT_HARNESS_HOME="$FIXTURE_ROOT/harness"
export PLAYBOT_LANES_STATE_DIR="$FIXTURE_ROOT/lanes"
export PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/controller"
SCRIPT="${FM_TEST_PLAYBOT_SCRIPT:-$ROOT/bin/fm-playbot-lanes.mjs}"
export PLAYBOT_0117_SNAPSHOT_FIXTURE="$ROOT/tests/fixtures/playbot-0.117.0-thread-snapshot.json"

mkdir -p "$PLAYBOT_DESKTOP_DIR" "$PLAYBOT_HARNESS_HOME" "$PLAYBOT_LANES_CONTROLLER_ROOT" "$FIXTURE_ROOT/worker" "$FIXTURE_ROOT/worker-two"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');

const root = process.env.FIXTURE_ROOT;
const desktop = path.join(root, 'desktop');
const harness = path.join(root, 'harness');
const app = new DatabaseSync(path.join(desktop, 'playbot.db'));
app.exec(`
  CREATE TABLE projects (id TEXT PRIMARY KEY, name TEXT, default_working_root_id TEXT, deletion_state TEXT, created_at TEXT, updated_at TEXT);
  CREATE TABLE repositories (id TEXT PRIMARY KEY, name TEXT, path TEXT, default_branch TEXT);
  CREATE TABLE project_roots (id TEXT PRIMARY KEY, project_id TEXT, repository_id TEXT, position INTEGER);
  CREATE TABLE workspaces (id TEXT PRIMARY KEY, project_id TEXT, name TEXT, kind TEXT, is_selected INTEGER, archive_state TEXT, created_at TEXT, updated_at TEXT);
  CREATE TABLE workspace_roots (workspace_id TEXT, project_root_id TEXT, path TEXT, branch TEXT);
  CREATE TABLE workspace_threads (
    id TEXT PRIMARY KEY, workspace_id TEXT, title TEXT, position INTEGER, is_active INTEGER,
    session_id TEXT, approval_mode TEXT, plan_mode INTEGER, ephemeral INTEGER,
    draft_input TEXT, pending_queue_json TEXT, agent_status TEXT, has_unread INTEGER,
    last_user_activity_at TEXT, created_at TEXT, updated_at TEXT, archived INTEGER,
    planning_model TEXT, planning_reasoning_level TEXT,
    execution_model TEXT, execution_reasoning_level TEXT, mode_profiles_linked INTEGER
  );
`);
const threadInsert = `INSERT INTO workspace_threads (
  id, workspace_id, title, position, is_active, session_id, approval_mode,
  plan_mode, ephemeral, draft_input, pending_queue_json, agent_status,
  has_unread, last_user_activity_at, created_at, updated_at, archived
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`;
const now = '2026-07-29T12:00:00.000Z';
const projects = [
  ['project-controller', 'firstmate', 'root-controller', path.join(root, 'controller'), 'ws-controller'],
  ['project-worker', 'prototype-game', 'root-worker', path.join(root, 'worker'), 'ws-worker'],
  ['project-worker-two', 'prototype-game', 'root-worker-two', path.join(root, 'worker-two'), 'ws-worker-two'],
];
for (const [projectId, name, rootId, repoPath, workspaceId] of projects) {
  const repoId = `repo-${projectId}`;
  app.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run(projectId, name, rootId, 'active', now, now);
  app.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)').run(repoId, name, repoPath, 'main');
  app.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run(rootId, projectId, repoId, 0);
  app.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)').run(workspaceId, projectId, null, 'local', 1, 'active', now, now);
  app.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)').run(workspaceId, rootId, repoPath, 'main');
}
// A second ACTIVE but NOT selected workspace in the worker project, holding the
// only chat that is parked on a question card. Thread resolution and parked
// detection both have to reach it without an explicit workspace selector.
app.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-worker-alt', 'project-worker', 'alt', 'worktree', 0, 'active', now, now);
app.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-worker-alt', 'root-worker', path.join(root, 'worker', '.worktrees', 'alt'), 'alt');

// An active workspace with no chats must still be visible to fleet supervision;
// otherwise an empty workspace and an omitted workspace are indistinguishable.
app.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-worker-empty', 'project-worker', 'empty', 'worktree', 0, 'active', now, now);
app.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-worker-empty', 'root-worker', path.join(root, 'worker', '.worktrees', 'empty'), 'empty');

// An ARCHIVED workspace in the same project holding a chat whose title is
// identical to an active one. Nothing may resolve to it without an explicit
// workspace, and it must not make the active chat's title ambiguous.
const older = '2026-07-28T12:00:00.000Z';
app.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-worker-archived', 'project-worker', 'retired', 'worktree', 0, 'archived', older, older);
app.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-worker-archived', 'root-worker', path.join(root, 'worker', '.worktrees', 'retired'), 'retired');

const insertThread = app.prepare(threadInsert);
insertThread.run('chat-controller', 'ws-controller', 'Firstmate', 0, 1, 'controller-session', 'full-access', 0, 0, '', null, 'working', 0, now, now, now, 0);
insertThread.run('chat-worker', 'ws-worker', 'Greeting', 0, 1, 'worker-session', 'full-access', 0, 0, '', null, 'ready', 0, now, now, now, 0);
insertThread.run('chat-worker-alt', 'ws-worker-alt', 'Alt greeting', 0, 1, 'worker-alt-session', 'full-access', 0, 0, '', null, 'pending_input', 0, now, now, now, 0);
insertThread.run('chat-worker-archived', 'ws-worker-archived', 'Greeting', 0, 0, 'worker-archived-session', 'full-access', 0, 0, '', null, 'ready', 0, older, older, older, 0);
// A chat in that same ARCHIVED workspace which persisted state still calls
// pending_input. The parked detector must not offer it, because the confirming
// read it hands back cannot resolve a chat outside the default thread scope.
insertThread.run('chat-worker-retired-parked', 'ws-worker-archived', 'Retired parked', 1, 0, 'worker-retired-session', 'full-access', 0, 0, '', null, 'pending_input', 0, older, older, older, 0);
// A chat in an ACTIVE workspace which persisted state still calls
// pending_input, archived at the THREAD level. The detector must not offer it
// either, for the same reason: get_thread_card cannot resolve an archived chat
// and exposes no parameter that would widen its read to match.
insertThread.run('chat-worker-archived-parked', 'ws-worker', 'Archived parked', 2, 0, 'worker-archived-parked-session', 'full-access', 0, 0, '', null, 'pending_input', 0, older, older, older, 1);
app.close();

const rollout = path.join(harness, 'worker-rollout.jsonl');
fs.writeFileSync(rollout, [
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'user_message', message: 'Ping' } }),
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'agent_message', message: 'ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-1', last_agent_message: 'ACK', completed_at: 1785326400, duration_ms: 100 } }),
].join('\n') + '\n');
const codex = new DatabaseSync(path.join(harness, 'state_5.sqlite'));
codex.exec('CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, cwd TEXT, title TEXT, updated_at_ms INTEGER, archived INTEGER)');
codex.prepare('INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)').run('worker-session', rollout, path.join(root, 'worker'), 'Greeting', 1785326400000, 0);
codex.prepare('INSERT INTO threads VALUES (?, ?, ?, ?, ?, ?)').run('controller-session', path.join(harness, 'controller-rollout.jsonl'), path.join(root, 'controller'), 'Firstmate', 1785326400000, 0);
codex.close();

fs.writeFileSync(path.join(harness, 'playbot-model-catalog.json'), `${JSON.stringify({
  models: [
    {
      slug: 'gpt-6-astra',
      default_reasoning_level: 'medium',
      supported_reasoning_levels: [{ effort: 'low' }, { effort: 'medium' }, { effort: 'xhigh' }],
    },
    {
      slug: 'gpt-5.6-sol',
      default_reasoning_level: 'low',
      supported_reasoning_levels: [{ effort: 'low' }, { effort: 'high' }],
    },
    {
      slug: 'codex-auto-review',
      visibility: 'hide',
      default_reasoning_level: 'medium',
      supported_reasoning_levels: [{ effort: 'low' }, { effort: 'medium' }],
    },
  ],
}, null, 2)}\n`);
NODE

# Workspace-retirement evidence is Git behavior, so the fixture uses a real
# repository, current local bare remote, and registered worktree rather than a
# source-level mock of Git output.
git -C "$FIXTURE_ROOT/worker" init --initial-branch=main >/dev/null \
  || fail "could not initialize the retirement fixture repository"
git -C "$FIXTURE_ROOT/worker" config user.name "Firstmate tests"
git -C "$FIXTURE_ROOT/worker" config user.email "firstmate-tests@example.invalid"
git -C "$FIXTURE_ROOT/worker" config filter.retirement-test.clean "sed 's/^worktree:/index:/'"
git -C "$FIXTURE_ROOT/worker" config filter.retirement-test.smudge "sed 's/^index:/worktree:/'"
git -C "$FIXTURE_ROOT/worker" config filter.retirement-test.required true
mkdir -p "$FIXTURE_ROOT/worker/prototype-game/addons/playbot"
for churn_path in \
  playbot_common.gd.uid \
  playbot_export_plugin.gd \
  playbot_export_plugin.gd.uid \
  playbot_log_capture.gd.source \
  playbot_runtime_bridge.gd.uid \
  playbot_runtime_debugger.gd.uid \
  plugin.gd.uid \
  plugin.gd \
  playbot_embedded_size_scope.gd
do
  printf 'baseline %s\n' "$churn_path" > "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/$churn_path"
done
printf 'baseline project\n' > "$FIXTURE_ROOT/worker/prototype-game/project.godot"
printf 'tracked work\n' > "$FIXTURE_ROOT/worker/prototype-game/real-work.txt"
printf 'worktree: filtered work\n' > "$FIXTURE_ROOT/worker/prototype-game/filtered-work.txt"
printf 'prototype-game/filtered-work.txt filter=retirement-test\n' > "$FIXTURE_ROOT/worker/.gitattributes"
ln -s real-work.txt "$FIXTURE_ROOT/worker/prototype-game/real-link"
printf 'tracked backslash work\n' > "$FIXTURE_ROOT/worker/prototype-game/addons/playbot\\plugin.gd.uid"
mkdir -p "$FIXTURE_ROOT/worker/prototype-game/addons/playbot_extra" "$FIXTURE_ROOT/worker/prototype-game/addons/playbotx"
printf 'neighbour work\n' > "$FIXTURE_ROOT/worker/prototype-game/addons/playbot_extra/x.gd"
printf 'neighbour work\n' > "$FIXTURE_ROOT/worker/prototype-game/addons/playbotx/y.gd"
printf 'prototype-game/ignored-retirement.txt\nprototype-game/ignored-retirement-dir/\n' > "$FIXTURE_ROOT/worker/.gitignore"
git -C "$FIXTURE_ROOT/worker" add .
git -C "$FIXTURE_ROOT/worker" commit -m "fixture baseline" >/dev/null \
  || fail "could not commit the retirement fixture baseline"
git init --bare --initial-branch=main "$FIXTURE_ROOT/worker-remote.git" >/dev/null \
  || fail "could not initialize the retirement fixture remote"
git -C "$FIXTURE_ROOT/worker" remote add origin "$FIXTURE_ROOT/worker-remote.git"
git -C "$FIXTURE_ROOT/worker" push -u origin main >/dev/null \
  || fail "could not publish the retirement fixture landing branch"
git -C "$FIXTURE_ROOT/worker" worktree add -b alt "$FIXTURE_ROOT/worker/.worktrees/alt" main >/dev/null \
  || fail "could not create the retirement fixture worktree"

git -C "$FIXTURE_ROOT/controller" init --initial-branch=main >/dev/null \
  || fail "could not initialize the controller freshness fixture"
git -C "$FIXTURE_ROOT/controller" config user.name "Firstmate tests"
git -C "$FIXTURE_ROOT/controller" config user.email "firstmate-tests@example.invalid"
printf 'controller\n' > "$FIXTURE_ROOT/controller/controller.txt"
git -C "$FIXTURE_ROOT/controller" add controller.txt
git -C "$FIXTURE_ROOT/controller" commit -m "controller baseline" >/dev/null
git init --bare --initial-branch=main "$FIXTURE_ROOT/controller-remote.git" >/dev/null
git -C "$FIXTURE_ROOT/controller" remote add origin "$FIXTURE_ROOT/controller-remote.git"
git -C "$FIXTURE_ROOT/controller" push -u origin main >/dev/null

freshness_repo="$FIXTURE_ROOT/freshness"
freshness_remote="$FIXTURE_ROOT/user:freshness-secret-token@freshness-remote.git"
mkdir -p "$freshness_repo"
git -C "$freshness_repo" init --initial-branch=main >/dev/null
git -C "$freshness_repo" config user.name "Firstmate tests"
git -C "$freshness_repo" config user.email "firstmate-tests@example.invalid"
printf 'baseline\n' > "$freshness_repo/freshness.txt"
git -C "$freshness_repo" add freshness.txt
git -C "$freshness_repo" commit -m "freshness baseline" >/dev/null
git init --bare --initial-branch=main "$freshness_remote" >/dev/null
git -C "$freshness_repo" remote add origin "$freshness_remote"
git -C "$freshness_repo" push -u origin main >/dev/null
freshness_behind="$freshness_repo/.worktrees/behind"
freshness_diverged="$freshness_repo/.worktrees/diverged"
freshness_clean="$freshness_repo/.worktrees/clean"
freshness_ahead="$freshness_repo/.worktrees/ahead"
freshness_race="$freshness_repo/.worktrees/race"
freshness_identity="$freshness_repo/.worktrees/identity"
freshness_shallow="$FIXTURE_ROOT/freshness-shallow"
freshness_partial_source="$FIXTURE_ROOT/freshness-partial-source"
freshness_partial_remote="$FIXTURE_ROOT/freshness-partial-remote.git"
freshness_partial="$FIXTURE_ROOT/freshness-partial"
git -C "$freshness_repo" worktree add -b freshness-behind "$freshness_behind" main >/dev/null
git -C "$freshness_repo" worktree add -b freshness-diverged "$freshness_diverged" main >/dev/null
printf 'diverged\n' >> "$freshness_diverged/freshness.txt"
git -C "$freshness_diverged" commit -am "diverged lane work" >/dev/null
printf 'landing advance\n' >> "$freshness_repo/freshness.txt"
git -C "$freshness_repo" commit -am "landing advance" >/dev/null
git -C "$freshness_repo" push origin main >/dev/null
git -C "$freshness_repo" worktree add -b freshness-clean "$freshness_clean" main >/dev/null
git -C "$freshness_repo" worktree add -b freshness-ahead "$freshness_ahead" main >/dev/null
printf 'ahead\n' >> "$freshness_ahead/freshness.txt"
git -C "$freshness_ahead" commit -am "ahead lane work" >/dev/null
git -C "$freshness_repo" worktree add -b freshness-race "$freshness_race" main >/dev/null
git -C "$freshness_repo" worktree add -b freshness-identity "$freshness_identity" main >/dev/null
printf 'original\n' > "$freshness_race/race.txt"
git -C "$freshness_race" add race.txt
git -C "$freshness_race" commit -m "race original head" >/dev/null
freshness_race_head=$(git -C "$freshness_race" rev-parse HEAD)
git -C "$freshness_race" switch --detach main >/dev/null
printf 'moved\n' > "$freshness_race/race.txt"
git -C "$freshness_race" add race.txt
git -C "$freshness_race" commit -m "race moved head" >/dev/null
freshness_race_next=$(git -C "$freshness_race" rev-parse HEAD)
git -C "$freshness_race" switch freshness-race >/dev/null
git clone --depth=1 --branch main "file://$freshness_remote" "$freshness_shallow" >/dev/null
mkdir -p "$freshness_partial_source"
git -C "$freshness_partial_source" init --initial-branch=main >/dev/null
git -C "$freshness_partial_source" config user.name "Firstmate tests"
git -C "$freshness_partial_source" config user.email "firstmate-tests@example.invalid"
printf 'partial baseline\n' > "$freshness_partial_source/partial.txt"
git -C "$freshness_partial_source" add partial.txt
git -C "$freshness_partial_source" commit -m "partial baseline" >/dev/null
git init --bare --initial-branch=main "$freshness_partial_remote" >/dev/null
git -C "$freshness_partial_remote" config uploadpack.allowFilter true
git -C "$freshness_partial_source" remote add origin "$freshness_partial_remote"
git -C "$freshness_partial_source" push -u origin main >/dev/null
git clone --filter=blob:none "file://$freshness_partial_remote" "$freshness_partial" >/dev/null
printf 'partial remote advance\n' >> "$freshness_partial_source/partial.txt"
git -C "$freshness_partial_source" commit -am "partial remote advance" >/dev/null
git -C "$freshness_partial_source" push origin main >/dev/null
freshness_partial_tip=$(git -C "$freshness_partial_source" rev-parse HEAD)

FIXTURE_ROOT="$FIXTURE_ROOT" FRESHNESS_REPO="$freshness_repo" FRESHNESS_CLEAN="$freshness_clean" FRESHNESS_AHEAD="$freshness_ahead" FRESHNESS_BEHIND="$freshness_behind" FRESHNESS_DIVERGED="$freshness_diverged" FRESHNESS_RACE="$freshness_race" FRESHNESS_IDENTITY="$freshness_identity" FRESHNESS_SHALLOW="$freshness_shallow" FRESHNESS_PARTIAL="$freshness_partial" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run('project-freshness', 'freshness-fixture', 'root-freshness', 'active', now, now);
db.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run('project-freshness-shallow', 'freshness-shallow', 'root-freshness-shallow', 'active', now, now);
db.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run('project-freshness-partial', 'freshness-partial', 'root-freshness-partial', 'active', now, now);
db.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run('project-freshness-incomplete', 'freshness-incomplete', 'root-freshness-incomplete-one', 'active', now, now);
db.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)').run('repo-freshness', 'freshness-fixture', process.env.FRESHNESS_REPO, 'main');
db.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)').run('repo-freshness-shallow', 'freshness-shallow', process.env.FRESHNESS_SHALLOW, 'main');
db.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)').run('repo-freshness-partial', 'freshness-partial', process.env.FRESHNESS_PARTIAL, 'main');
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-freshness', 'project-freshness', 'repo-freshness', 0);
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-freshness-shallow', 'project-freshness-shallow', 'repo-freshness-shallow', 0);
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-freshness-partial', 'project-freshness-partial', 'repo-freshness-partial', 0);
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-freshness-incomplete-one', 'project-freshness-incomplete', 'repo-freshness', 0);
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-freshness-incomplete-two', 'project-freshness-incomplete', 'repo-project-controller', 1);
const workspace = db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)');
const root = db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)');
for (const [id, name, rootPath, branch] of [
  ['ws-fresh-clean', 'fresh-clean', process.env.FRESHNESS_CLEAN, 'freshness-clean'],
  ['ws-fresh-ahead', 'fresh-ahead', process.env.FRESHNESS_AHEAD, 'freshness-ahead'],
  ['ws-fresh-behind', 'fresh-behind', process.env.FRESHNESS_BEHIND, 'freshness-behind'],
  ['ws-fresh-diverged', 'fresh-diverged', process.env.FRESHNESS_DIVERGED, 'freshness-diverged'],
  ['ws-fresh-race', 'fresh-race', process.env.FRESHNESS_RACE, 'freshness-race'],
  ['ws-fresh-identity', 'fresh-identity', process.env.FRESHNESS_IDENTITY, 'freshness-identity'],
  ['ws-fresh-unreadable', 'fresh-unreadable', path.join(process.env.FRESHNESS_REPO, '.worktrees', 'missing'), 'freshness-missing'],
]) {
  workspace.run(id, 'project-freshness', name, 'worktree', 0, 'active', now, now);
  root.run(id, 'root-freshness', rootPath, branch);
}
workspace.run('ws-fresh-shallow', 'project-freshness-shallow', 'fresh-shallow', 'worktree', 0, 'active', now, now);
root.run('ws-fresh-shallow', 'root-freshness-shallow', process.env.FRESHNESS_SHALLOW, 'main');
workspace.run('ws-fresh-partial', 'project-freshness-partial', 'fresh-partial', 'worktree', 0, 'active', now, now);
root.run('ws-fresh-partial', 'root-freshness-partial', process.env.FRESHNESS_PARTIAL, 'main');
workspace.run('ws-fresh-incomplete', 'project-freshness-incomplete', 'fresh-incomplete', 'worktree', 0, 'active', now, now);
root.run('ws-fresh-incomplete', 'root-freshness-incomplete-one', process.env.FRESHNESS_CLEAN, 'freshness-clean');
db.close();
NODE

node --check "$SCRIPT" || fail "fm-playbot-lanes script failed node syntax validation"
pass "fm-playbot-lanes: node syntax is valid"

rpc() {
  printf '%s\n' "$1" | node --no-warnings "$SCRIPT" serve
}

# A small public-interface regression runs before the broader integration
# cases, allowing the same fixture to compare an older executable explicitly.
quick_ws="$FIXTURE_ROOT/worker/.worktrees/retirement-output-regression"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-output-regression "$quick_ws" origin/main >/dev/null \
  || fail "could not create the output retirement regression worktree"
printf '.build-output/\n.import/\nBuilds/\n.imported/\nBuilds-source/\n/tools/.import\n/tools/Builds\n' >> "$(git -C "$FIXTURE_ROOT/worker" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
mkdir -p "$quick_ws/.build-output" "$quick_ws/prototype-game/addons/playbot" \
  "$quick_ws/prototype-game/.import" "$quick_ws/prototype-game/Builds" \
  "$quick_ws/prototype-game/.imported" "$quick_ws/prototype-game/Builds-source" "$quick_ws/tools"
printf 'cache\n' > "$quick_ws/.build-output/cache.bin"
printf 'import cache\n' > "$quick_ws/prototype-game/.import/icon.stex"
printf 'export output\n' > "$quick_ws/prototype-game/Builds/game.pck"
printf 'user source\n' > "$quick_ws/prototype-game/.imported/user.gd"
printf 'user source\n' > "$quick_ws/prototype-game/Builds-source/user.gd"
printf 'user work\n' > "$quick_ws/tools/.import"
printf 'user work\n' > "$quick_ws/tools/Builds"
printf 'injected plugin\n' > "$quick_ws/prototype-game/addons/playbot/plugin.cfg"
printf 'user tool\n' > "$quick_ws/prototype-game/addons/playbot/my_tool.gd"
FIXTURE_ROOT="$FIXTURE_ROOT" QUICK_WS="$quick_ws" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)').run('ws-output-regression', 'project-worker', 'Output regression', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)').run('ws-output-regression', 'root-worker', process.env.QUICK_WS, 'retirement-output-regression');
db.close();
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-worker","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "import/export output was blocked or unrelated ignored/addon files were discardable"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(workspace => workspace.workspace.id === 'ws-output-regression');
const root = workspace.roots[0];
if (workspace.retirable || root.ignoredPathCount !== 7) process.exit(1);
if (workspace.blockers.find(blocker => blocker.code === 'ignored-files')?.paths.join(',') !== '.build-output/cache.bin,prototype-game/.imported/user.gd,prototype-game/Builds-source/user.gd,tools/.import,tools/Builds') process.exit(1);
const output = Object.fromEntries(root.discardableIgnoredPaths.map(entry => [entry.path, entry.kind]));
if (Object.keys(output).length !== 2 || output['prototype-game/.import/icon.stex'] !== 'build-cache' || output['prototype-game/Builds/game.pck'] !== 'build-cache') process.exit(1);
if (workspace.blockers.find(blocker => blocker.code === 'untracked-files')?.paths.join(',') !== 'prototype-game/addons/playbot/my_tool.gd') process.exit(1);
if (root.discardableUntrackedPaths.map(entry => entry.path).join(',') !== 'prototype-game/addons/playbot/plugin.cfg') process.exit(1);
NODE
rm -rf "$quick_ws/.build-output" "$quick_ws/prototype-game/addons/playbot/my_tool.gd" \
  "$quick_ws/prototype-game/.imported" "$quick_ws/prototype-game/Builds-source" "$quick_ws/tools"
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-worker","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "import/export output or an exact injected plugin file still blocks a landed clean workspace"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(workspace => workspace.workspace.id === 'ws-output-regression');
if (!workspace.retirable || workspace.roots[0].discardableUntrackedPaths[0]?.path !== 'prototype-game/addons/playbot/plugin.cfg') process.exit(1);
if (workspace.roots[0].ignoredPathCount !== 2 || workspace.roots[0].discardableIgnoredPaths.length !== 2) process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker" worktree remove --force "$quick_ws" >/dev/null \
  || fail "could not remove the isolated regression fixture"
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('DELETE FROM workspace_roots WHERE workspace_id = ?').run('ws-output-regression');
db.prepare('DELETE FROM workspaces WHERE id = ?').run('ws-output-regression');
db.close();
NODE
pass "fm-playbot-lanes: public retirement discards import/export output and exact injected files while unrelated ignored/addon files block"

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_projects","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "list_projects did not return all fixture projects"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.projects.length !== 7) process.exit(1);
NODE
pass "fm-playbot-lanes: global project discovery is project-id and path aware"

freshness_call() {
  node --no-warnings "$SCRIPT" call get_workspace_freshness "{\"project\":\"project-freshness\",\"workspace\":\"$1\",\"landingBranch\":\"main\"}"
}

clean_freshness=$(freshness_call ws-fresh-clean)
ahead_freshness=$(freshness_call ws-fresh-ahead)
behind_freshness=$(freshness_call ws-fresh-behind)
diverged_freshness=$(freshness_call ws-fresh-diverged)
CLEAN="$clean_freshness" AHEAD="$ahead_freshness" BEHIND="$behind_freshness" DIVERGED="$diverged_freshness" node --no-warnings <<'NODE' \
  || fail "get_workspace_freshness did not distinguish clean, ahead, behind, and diverged worktrees"
const value = (name) => JSON.parse(process.env[name]).structuredContent.freshness;
const root = (name) => value(name).roots[0];
if (!value('CLEAN').current || root('CLEAN').commitsAhead !== 0 || root('CLEAN').commitsBehind !== 0) process.exit(1);
if (!root('CLEAN').headIsCleanFastForwardOfLandingTip) process.exit(1);
if (!value('AHEAD').current || root('AHEAD').commitsAhead !== 1 || root('AHEAD').commitsBehind !== 0) process.exit(1);
if (!root('AHEAD').headIsCleanFastForwardOfLandingTip || root('AHEAD').unlandedCommits[0]?.subject !== 'ahead lane work') process.exit(1);
if (value('BEHIND').current || root('BEHIND').commitsAhead !== 0 || root('BEHIND').commitsBehind !== 1) process.exit(1);
if (root('BEHIND').headIsCleanFastForwardOfLandingTip || root('BEHIND').unlandedCommits.length !== 0) process.exit(1);
if (value('DIVERGED').current || root('DIVERGED').commitsAhead !== 1 || root('DIVERGED').commitsBehind !== 1) process.exit(1);
if (root('DIVERGED').headIsCleanFastForwardOfLandingTip || root('DIVERGED').unlandedCommits[0]?.subject !== 'diverged lane work') process.exit(1);
for (const name of ['CLEAN', 'AHEAD', 'BEHIND', 'DIVERGED']) {
  if (!root(name).worktreePath || !root(name).head.commit || !root(name).landingBranchTip.commit) process.exit(1);
  if (!root(name).landingBranchTip.presentLocally || !root(name).distanceKnown) process.exit(1);
  if (Object.hasOwn(root(name).landingBranchTip, 'remoteUrl')) process.exit(1);
  if (JSON.stringify(value(name)).includes('freshness-secret-token')) process.exit(1);
}
NODE
pass "fm-playbot-lanes: workspace freshness reports Git evidence without remote URLs"

git -C "$freshness_repo" push origin main:topic >/dev/null
git -C "$freshness_repo" remote add backup "$freshness_remote"
git -C "$freshness_repo" fetch backup topic >/dev/null
git -C "$freshness_repo" branch topic/child main
git -C "$freshness_repo" branch --set-upstream-to=backup/topic topic/child >/dev/null
if out=$(node --no-warnings "$SCRIPT" call get_workspace_freshness \
  '{"project":"project-freshness","workspace":"ws-fresh-clean","landingBranch":"topic"}' 2>&1); then
  fail "workspace freshness borrowed an upstream from a descendant branch"
fi
case "$out" in
  *"landing branch topic has no upstream and this repository has multiple remotes"*) ;;
  *) fail "workspace freshness did not ignore a descendant branch upstream" ;;
esac
git -C "$freshness_repo" remote remove backup
pass "fm-playbot-lanes: landing upstream lookup matches the exact local branch"

if GIT_NO_LAZY_FETCH=1 git -C "$freshness_partial" cat-file -e "$freshness_partial_tip^{commit}" 2>/dev/null; then
  fail "partial-clone fixture already contained the remote-only landing tip"
fi
out=$(node --no-warnings "$SCRIPT" call get_workspace_freshness \
  '{"project":"project-freshness-partial","workspace":"ws-fresh-partial","landingBranch":"main"}')
OUT="$out" REMOTE_HEAD="$freshness_partial_tip" node --no-warnings <<'NODE' \
  || fail "partial-clone freshness did not return unknown distance without lazy fetching"
const root = JSON.parse(process.env.OUT).structuredContent.freshness.roots[0];
if (root.landingBranchTip.commit !== process.env.REMOTE_HEAD) process.exit(1);
if (root.landingBranchTip.presentLocally !== false || root.distanceKnown !== false) process.exit(1);
if (root.relation !== 'behind-or-diverged' || root.commitsAhead !== null || root.commitsBehind !== null) process.exit(1);
NODE
if GIT_NO_LAZY_FETCH=1 git -C "$freshness_partial" cat-file -e "$freshness_partial_tip^{commit}" 2>/dev/null; then
  fail "freshness lazily fetched a remote-only commit into a partial clone"
fi
env -u GIT_NO_LAZY_FETCH git -C "$freshness_partial" cat-file -e "$freshness_partial_tip^{commit}" \
  || fail "partial-clone fixture could not demonstrate Git's default lazy fetch"
pass "fm-playbot-lanes: partial-clone freshness disables lazy object fetching"

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness-incomplete","workspace":"ws-fresh-incomplete","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' \
  || fail "workspace freshness returned a verdict for an incomplete multi-root workspace"
const value = JSON.parse(process.env.OUT);
const message = value.error?.message ?? '';
if (!message.includes('workspace ws-fresh-incomplete root coverage mismatch')) process.exit(1);
if (!message.includes('missing project root id(s): root-freshness-incomplete-two')) process.exit(1);
if (message.includes('root-freshness-incomplete-one,')) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-freshness-incomplete","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' \
  || fail "retirement omitted the incomplete multi-root workspace blocker"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-fresh-incomplete');
const blocker = workspace?.blockers.find(candidate => candidate.code === 'workspace-root-mismatch');
if (!blocker || blocker.message !== 'workspace ws-fresh-incomplete root coverage mismatch: missing project root id(s): root-freshness-incomplete-two') process.exit(1);
if (JSON.stringify(blocker.missingProjectRootIds) !== '["root-freshness-incomplete-two"]') process.exit(1);
if (blocker.extraProjectRootIds.length !== 0 || blocker.duplicateProjectRootIds.length !== 0) process.exit(1);
if (workspace.freshness !== null || workspace.retirable) process.exit(1);
NODE
pass "fm-playbot-lanes: freshness rejects incomplete multi-root workspace coverage"

if out=$(node --no-warnings "$SCRIPT" call get_workspace_freshness '{"project":"project-freshness","landingBranch":"main"}' 2>&1); then
  fail "workspace freshness accepted an omitted workspace selector through the executable call interface"
fi
case "$out" in
  *"requires an explicit workspace selector by id, path, or name"*) ;;
  *) fail "workspace freshness omitted-selector failure did not name the explicit workspace requirement" ;;
esac

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-clean"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "workspace freshness guessed an omitted landing branch"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('requires an explicit landingBranch')) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-unreadable","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "workspace freshness guessed through an unreadable worktree"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('freshness is unreadable') || !value.error.message.includes('workspace root is missing')) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness-shallow","workspace":"ws-fresh-shallow","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "workspace freshness accepted incomplete ancestry from a shallow repository"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('freshness is unreadable') || !value.error.message.includes('repository is shallow')) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-freshness-shallow","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "retirement misattributed a shallow repository to the landing branch"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-fresh-shallow');
const blocker = workspace?.roots[0]?.blockers.find(candidate => candidate.code === 'freshness-unreadable');
if (!blocker?.message.includes('repository is shallow')) process.exit(1);
if (workspace.blockers.some(candidate => candidate.code === 'landing-branch-unresolvable')) process.exit(1);
if (workspace.freshness !== null || workspace.roots[0].freshness !== null || workspace.retirable) process.exit(1);
NODE
pass "fm-playbot-lanes: workspace freshness requires explicit selectors and complete readable Git state"

freshness_race_bin="$FIXTURE_ROOT/freshness-race-bin"
freshness_race_marker="$FIXTURE_ROOT/freshness-race-moved"
real_git=$(command -v git)
mkdir -p "$freshness_race_bin"
cat > "$freshness_race_bin/git" <<'SH'
#!/usr/bin/env bash
set -u
if [ ! -e "$FM_TEST_FRESHNESS_RACE_MARKER" ] \
  && [ "${1:-}" = "-C" ] \
  && [ "${2:-}" = "$FM_TEST_FRESHNESS_RACE_ROOT" ] \
  && [ "${3:-}" = "rev-parse" ] \
  && [ "${4:-}" = "--verify" ] \
  && [ "${5:-}" = "HEAD^{commit}" ]; then
  output=$("$FM_TEST_REAL_GIT" "$@") || exit $?
  : > "$FM_TEST_FRESHNESS_RACE_MARKER"
  "$FM_TEST_REAL_GIT" -C "$FM_TEST_FRESHNESS_RACE_ROOT" reset --hard "$FM_TEST_FRESHNESS_RACE_NEXT" >/dev/null || exit $?
  printf '%s\n' "$output"
  exit 0
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod 0700 "$freshness_race_bin/git"
out=$(FM_TEST_REAL_GIT="$real_git" \
  FM_TEST_FRESHNESS_RACE_MARKER="$freshness_race_marker" \
  FM_TEST_FRESHNESS_RACE_ROOT="$freshness_race" \
  FM_TEST_FRESHNESS_RACE_NEXT="$freshness_race_next" \
  PATH="$freshness_race_bin:$PATH" \
  rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-freshness","landingBranch":"missing-landing"}}}')
OUT="$out" EXPECTED_HEAD="$freshness_race_head" node --no-warnings <<'NODE' \
  || fail "retirement fallback combined a captured head with another commit's subject"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-fresh-race');
const root = workspace.roots[0];
if (root.head.commit !== process.env.EXPECTED_HEAD || root.head.subject !== 'race original head') process.exit(1);
if (!root.blockers.some(blocker => blocker.code === 'landing-branch-unresolvable')) process.exit(1);
NODE
[ "$(git -C "$freshness_race" rev-parse HEAD)" = "$freshness_race_next" ] \
  || fail "retirement head-race fixture did not move HEAD"
pass "fm-playbot-lanes: retirement fallback keeps head subjects snapshot-consistent"

git -C "$freshness_race" reset --hard "$freshness_race_head" >/dev/null
rm -f "$freshness_race_marker"
out=$(FM_TEST_REAL_GIT="$real_git" \
  FM_TEST_FRESHNESS_RACE_MARKER="$freshness_race_marker" \
  FM_TEST_FRESHNESS_RACE_ROOT="$freshness_race" \
  FM_TEST_FRESHNESS_RACE_NEXT="$freshness_race_next" \
  PATH="$freshness_race_bin:$PATH" \
  rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-race","landingBranch":"main"}}}')
OUT="$out" EXPECTED_HEAD="$freshness_race_head" node --no-warnings <<'NODE' \
  || fail "successful workspace freshness mixed Git evidence from two heads"
const root = JSON.parse(process.env.OUT).result.structuredContent.freshness.roots[0];
if (root.head.commit !== process.env.EXPECTED_HEAD || root.head.subject !== 'race original head') process.exit(1);
if (root.commitsAhead !== 1 || root.commitsBehind !== 0 || !root.current) process.exit(1);
if (root.unlandedCommits.length !== 1) process.exit(1);
if (root.unlandedCommits[0].commit !== process.env.EXPECTED_HEAD || root.unlandedCommits[0].subject !== 'race original head') process.exit(1);
NODE
[ "$(git -C "$freshness_race" rev-parse HEAD)" = "$freshness_race_next" ] \
  || fail "successful freshness race fixture did not move HEAD"
pass "fm-playbot-lanes: successful workspace freshness pins one head snapshot"

timeout_git_bin="$FIXTURE_ROOT/timeout-git-bin"
mkdir -p "$timeout_git_bin"
cat > "$timeout_git_bin/git" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = "-C" ] && [ "${3:-}" = "ls-remote" ]; then
  exec "$FM_TEST_SLEEP_BIN" 2
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod 0700 "$timeout_git_bin/git"
sleep_bin=$(command -v sleep)
out=$(FM_TEST_REAL_GIT="$real_git" \
  FM_TEST_SLEEP_BIN="$sleep_bin" \
  PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS=50 \
  PATH="$timeout_git_bin:$PATH" \
  rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-clean","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' \
  || fail "workspace freshness did not surface the ls-remote timeout explicitly"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('freshness is unreadable')) process.exit(1);
if (!value.error.message.includes('git ls-remote timed out after 50ms')) process.exit(1);
NODE
pass "fm-playbot-lanes: workspace freshness bounds remote Git operations"

for bad_timeout in abc 0 -5 300001; do
  out=$(PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS="$bad_timeout" \
    rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-clean","landingBranch":"main"}}}')
  OUT="$out" node --no-warnings <<'NODE' \
    || fail "a malformed PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS ($bad_timeout) was not reported as a configuration error"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('configuration error: PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS')) process.exit(1);
if (value.error.message.includes('Landing branch')) process.exit(1);
NODE
done
pass "fm-playbot-lanes: a malformed remote Git timeout is an explicit configuration error"

credential_helper_bin="$FIXTURE_ROOT/credential-helper-bin"
mkdir -p "$credential_helper_bin"
cat > "$credential_helper_bin/git-remote-credentialfail" <<'SH'
#!/usr/bin/env bash
printf 'remote helper failed for %s\n' "$2" >&2
exit 1
SH
chmod 0700 "$credential_helper_bin/git-remote-credentialfail"
credential_remote='credentialfail::https://freshness-user:freshness-failure-secret@example.invalid/repository.git'
git -C "$freshness_repo" remote set-url origin "$credential_remote"
out=$(PATH="$credential_helper_bin:$PATH" rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-clean","landingBranch":"main"}}}')
git -C "$freshness_repo" remote set-url origin "$freshness_remote"
OUT="$out" node --no-warnings <<'NODE' \
  || fail "a failed remote freshness call exposed URL credentials"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('freshness is unreadable')) process.exit(1);
if (!value.error.message.includes('https://[redacted]@example.invalid/repository.git')) process.exit(1);
if (value.error.message.includes('freshness-user') || value.error.message.includes('freshness-failure-secret')) process.exit(1);
NODE
pass "fm-playbot-lanes: failed remote freshness redacts URL credentials"

git -C "$freshness_repo" worktree remove --force "$freshness_identity" >/dev/null
git clone "$FIXTURE_ROOT/controller-remote.git" "$freshness_identity" >/dev/null
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness","workspace":"ws-fresh-identity","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' \
  || fail "workspace freshness trusted a replacement clone from another repository"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('freshness is unreadable')) process.exit(1);
if (!value.error.message.includes('workspace root repository does not match project root root-freshness')) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-freshness","landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' \
  || fail "retirement inspection trusted a replacement clone from another repository"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-fresh-identity');
const blocker = workspace?.blockers.find(candidate => candidate.code === 'git-unreadable');
if (!blocker?.message.includes('workspace root repository does not match project root root-freshness')) process.exit(1);
if (workspace.freshness !== null || workspace.roots[0].freshness !== null || workspace.retirable) process.exit(1);
NODE
pass "fm-playbot-lanes: freshness and retirement verify repository identity"

# This is the end-to-end reproduction for the fleet-visibility defect. The
# public MCP call used to resolve an omitted workspace through Playbot's UI
# selection and silently return only that workspace, even though the same
# project held a working chat in another active workspace.
list_request='{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_threads","arguments":{"project":"project-worker"}}}'
out=$(rpc "$list_request")
OUT="$out" node --no-warnings <<'NODE' || fail "list_threads omitted an active selected, unselected, or empty workspace"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const result = value.result.structuredContent;
if (result.project.id !== 'project-worker') process.exit(1);
const ids = result.workspaces.map((workspace) => workspace.id);
if (JSON.stringify(ids) !== JSON.stringify(['ws-worker', 'ws-worker-alt', 'ws-worker-empty'])) process.exit(1);
const selected = result.workspaces.find((workspace) => workspace.id === 'ws-worker');
const unselected = result.workspaces.find((workspace) => workspace.id === 'ws-worker-alt');
const empty = result.workspaces.find((workspace) => workspace.id === 'ws-worker-empty');
if (selected.selected !== true || unselected.selected !== false || empty.selected !== false) process.exit(1);
if (selected.threads.length !== 1 || selected.threads[0].id !== 'chat-worker') process.exit(1);
if (unselected.threads.length !== 1 || unselected.threads[0].id !== 'chat-worker-alt') process.exit(1);
if (!Array.isArray(empty.threads) || empty.threads.length !== 0) process.exit(1);
if (result.workspaces.some((workspace) => workspace.id === 'ws-worker-archived')) process.exit(1);
if (result.workspaces.flatMap((workspace) => workspace.threads).some((thread) => thread.archived)) process.exit(1);
NODE
repeat=$(rpc "$list_request")
[ "$out" = "$repeat" ] || fail "identical list_threads calls returned a different order or payload"
pass "fm-playbot-lanes: list_threads groups every active workspace deterministically without filtering on selected"

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_threads","arguments":{"project":"project-worker","workspace":"ws-worker-alt"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "an explicit workspace did not narrow list_threads to that workspace"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const workspaces = value.result.structuredContent.workspaces;
if (workspaces.length !== 1 || workspaces[0].id !== 'ws-worker-alt') process.exit(1);
if (workspaces[0].selected !== false || workspaces[0].threads[0]?.id !== 'chat-worker-alt') process.exit(1);
NODE

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_threads","arguments":{"project":"project-worker","workspace":"ws-worker","includeArchived":true}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "includeArchived widened list_threads beyond the requested active workspace"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const workspaces = value.result.structuredContent.workspaces;
if (workspaces.length !== 1 || workspaces[0].id !== 'ws-worker') process.exit(1);
const ids = workspaces[0].threads.map((thread) => thread.id);
if (!ids.includes('chat-worker') || !ids.includes('chat-worker-archived-parked')) process.exit(1);
if (ids.includes('chat-worker-archived')) process.exit(1);
NODE

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_threads","arguments":{"project":"project-worker","workspace":"missing-workspace"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "an invalid list_threads workspace did not fail closed"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Workspace not found in project-worker: missing-workspace')) process.exit(1);
NODE
pass "fm-playbot-lanes: list_threads workspace filtering is explicit, archived-safe, and fail-closed"

out=$(rpc "$list_request")
cli=$(node --no-warnings "$SCRIPT" call list_threads '{"project":"project-worker"}')
MCP="$out" CLI="$cli" node --no-warnings <<'NODE' || fail "the terminal call path diverged from the MCP result"
const mcp = JSON.parse(process.env.MCP).result;
const cli = JSON.parse(process.env.CLI);
if (JSON.stringify(cli) !== JSON.stringify(mcp)) process.exit(1);
NODE
pass "fm-playbot-lanes: terminal call returns the same result object as MCP"

# A terminal call is transport-identified, so a fresh marker written for a
# concurrent Playbot chat cannot make that terminal impersonate the chat or
# consume the marker before the matching MCP request arrives.
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__identify_current_thread"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
cli=$(node --no-warnings "$SCRIPT" call identify_current_thread '{}')
CLI="$cli" node --no-warnings <<'NODE' || fail "a terminal call borrowed a concurrent Playbot caller marker"
const value = JSON.parse(process.env.CLI).structuredContent;
if (value.controller !== 'external-terminal' || value.thread !== null) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"identify_current_thread","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "the terminal call consumed a Playbot caller marker"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.controller !== 'playbot-chat' || value.thread.id !== 'chat-controller') process.exit(1);
NODE
pass "fm-playbot-lanes: terminal calls stay external without consuming Playbot caller identity"

out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"identify_current_thread","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "normal-terminal caller was not identified without a Playbot controller project"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.controller !== 'external-terminal' || value.thread !== null) process.exit(1);
NODE
pass "fm-playbot-lanes: normal-terminal callers need no Playbot controller project"

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_threads","arguments":{"project":"prototype-game"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "duplicate project names were not rejected"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Ambiguous Playbot project')) process.exit(1);
NODE
pass "fm-playbot-lanes: duplicate project names fail closed"

printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__identify_current_thread"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"identify_current_thread","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "PreToolUse session marker did not identify the controller"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.id !== 'chat-controller') process.exit(1);
NODE
pass "fm-playbot-lanes: caller identity comes from the exact Codex session marker"

printf '%s\n' '{"session_id":"worker-session","cwd":"fixture-worker","tool_name":"mcp__playbot_lanes__identify_current_thread"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"identify_current_thread","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "a Playbot chat outside the controller project could not identify itself"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.controller !== 'playbot-chat' || value.thread.id !== 'chat-worker') process.exit(1);
NODE
pass "fm-playbot-lanes: identity stays readable for chats outside the controller project"

printf '%s\n' '{"session_id":"worker-session","cwd":"fixture-worker","tool_name":"mcp__playbot_lanes__list_projects"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_projects","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "a worker chat was allowed to use the controller MCP"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('not in the configured controller project')) process.exit(1);
NODE
pass "fm-playbot-lanes: cross-project tools are restricted to the configured controller project"

worker_path=$(FIXTURE_ROOT="$FIXTURE_ROOT" node -e 'console.log(require("node:path").join(process.env.FIXTURE_ROOT, "worker"))')
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"read_thread\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\",\"turnLimit\":2}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "read_thread did not read the persisted completion"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.id !== 'chat-worker' || value.finalAnswer !== 'ACK' || value.completion.turnId !== 'turn-worker-1') process.exit(1);
NODE
pass "fm-playbot-lanes: thread reads are bounded and non-resuming"

out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "normal-terminal caller could not read thread status without a controller project"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.id !== 'chat-worker' || value.thread.status !== 'ready') process.exit(1);
NODE
pass "fm-playbot-lanes: normal-terminal callers can poll thread status"

# Resolving the workspace before the thread made every request without an
# explicit workspace fall back to the UI-selected workspace and then scope the
# lookup to it, so a named chat living anywhere else reported "Thread not found".
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a thread in a non-selected workspace did not resolve without an explicit workspace"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const thread = value.result.structuredContent.thread;
if (thread.id !== 'chat-worker-alt' || thread.workspaceId !== 'ws-worker-alt') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"read_thread\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Alt greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a title in a non-selected workspace did not resolve without an explicit workspace"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
if (value.result.structuredContent.thread.id !== 'chat-worker-alt') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"workspace\":\"ws-worker\",\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an explicit wrong workspace did not still fail closed"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Thread not found in workspace ws-worker')) process.exit(1);
NODE
pass "fm-playbot-lanes: a named thread resolves project-wide, and an explicit workspace still narrows it"

# Resolving project-wide must still apply the active-workspace filter the
# explicit-workspace path applies: a chat in an ARCHIVED workspace stays out of
# the default scope entirely, so it is never sent to or answered, and its title
# cannot collide with an active chat's.
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an identically titled chat in an archived workspace made an active chat's title ambiguous"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const thread = value.result.structuredContent.thread;
if (thread.id !== 'chat-worker' || thread.workspaceId !== 'ws-worker') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"chat-worker-archived\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a chat in an archived workspace resolved inside the default project-wide scope"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Thread not found in project project-worker')) process.exit(1);
NODE
pass "fm-playbot-lanes: an archived workspace's chats stay out of the default thread scope"

out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"read_thread\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\",\"turnLimit\":2}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "normal-terminal caller could not read a thread without a controller project"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.id !== 'chat-worker' || value.finalAnswer !== 'ACK') process.exit(1);
NODE
pass "fm-playbot-lanes: normal-terminal callers can read worker conversations"

out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "normal-terminal register_lane was not refused with polling guidance"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('requires a Playbot controller chat')) process.exit(1);
if (!value.error.message.includes('get_thread_status and read_thread')) process.exit(1);
NODE
pass "fm-playbot-lanes: normal-terminal register_lane fails closed toward polling supervision"

printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
lane_id=$(OUT="$out" node -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.lane.id)')
[ -n "$lane_id" ] || fail "register_lane did not return a lane id"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-rollout.jsonl');
const now = '2026-07-29T12:01:00.000Z';
fs.appendFileSync(rollout, [
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'user_message', message: 'Second ping' } }),
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'agent_message', message: 'SECOND ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-2', last_agent_message: 'SECOND ACK', completed_at: 1785326460, duration_ms: 100 } }),
].join('\n') + '\n');
NODE

printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | PLAYBOT_LANES_DRY_RUN=1 node --no-warnings "$SCRIPT" hook-stop
[ -f "$PLAYBOT_LANES_STATE_DIR/last-dry-run-wake.json" ] || fail "Stop hook did not produce a dry-run wake"
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json" node --no-warnings <<'NODE' || fail "Stop hook did not persist the delivered turn id"
const route = JSON.parse(require('node:fs').readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId !== 'turn-worker-2') process.exit(1);
NODE
before=$(cksum "$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json")
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":true}' \
  | PLAYBOT_LANES_DRY_RUN=1 node --no-warnings "$SCRIPT" hook-stop
after=$(cksum "$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json")
[ "$before" = "$after" ] || fail "Stop hook did not deduplicate the completed turn"
pass "fm-playbot-lanes: Stop wake delivery is routed, durable, and turn-deduplicated"

route_lock="$PLAYBOT_LANES_STATE_DIR/.routes-write.lock"
make_route_lock_owner() {
  LOCK_DIR="$route_lock" LOCK_PID="$1" LOCK_IDENTITY="$2" LOCK_TOKEN="$3" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const owner = {
  pid: Number(process.env.LOCK_PID),
  identity: process.env.LOCK_IDENTITY,
  token: process.env.LOCK_TOKEN,
};
const encoded = Buffer.from(owner.identity, 'utf8').toString('base64url');
const name = `owner-${owner.pid}-${encoded}-${owner.token}.json`;
fs.mkdirSync(process.env.LOCK_DIR, { mode: 0o700 });
fs.writeFileSync(path.join(process.env.LOCK_DIR, name), `${JSON.stringify(owner)}\n`, { mode: 0o600 });
NODE
}

node -e '' &
route_dead_pid=$!
wait "$route_dead_pid"
make_route_lock_owner "$route_dead_pid" linux:dead-owner:1 11111111111111111111111111111111
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a dead route-lock owner prevented the next mutation"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane.active !== false) process.exit(1);
NODE
[ ! -e "$route_lock" ] || fail "dead route-lock residue survived successful recovery"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the lane could not be reactivated after dead-owner recovery"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane.active !== true) process.exit(1);
NODE
pass "fm-playbot-lanes: dead route-lock owners recover without wedging mutations"

make_route_lock_owner "$$" linux:reused-pid:1 22222222222222222222222222222222
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a reused PID was mistaken for the durable route-lock owner"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane.active !== false) process.exit(1);
NODE
[ ! -e "$route_lock" ] || fail "PID-reused route-lock residue survived successful recovery"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the lane could not be reactivated after PID-reuse recovery"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane.active !== true) process.exit(1);
NODE
pass "fm-playbot-lanes: PID reuse cannot preserve another route-lock generation"

route_reaper_shim="$FIXTURE_ROOT/pause-route-lock-reaper.cjs"
route_reaper_ready="$FIXTURE_ROOT/route-lock-reaper-ready"
route_reaper_one_out="$FIXTURE_ROOT/route-lock-reaper-one.json"
route_reaper_two_out="$FIXTURE_ROOT/route-lock-reaper-two.json"
cat > "$route_reaper_shim" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalReadFileSync = fs.readFileSync;
const originalWriteFileSync = fs.writeFileSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
let reads = 0;
fs.readFileSync = function pauseConfirmedReaper(file, ...rest) {
  const result = originalReadFileSync.call(fs, file, ...rest);
  if (path.resolve(String(file)) === path.resolve(process.env.FM_TEST_ROUTE_LOCK) && ++reads === 2) {
    originalWriteFileSync.call(fs, process.env.FM_TEST_REAPER_READY, 'ready\n');
    Atomics.wait(wait, 0, 0, 750);
  }
  return result;
};
NODE
node -e '' &
route_reaper_dead_pid=$!
wait "$route_reaper_dead_pid"
printf '%s\n' "{\"pid\":$route_reaper_dead_pid,\"identity\":\"linux:dead-reaper:1\",\"token\":\"44444444444444444444444444444444\"}" > "$route_lock"
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | FM_TEST_ROUTE_LOCK="$route_lock" \
      FM_TEST_REAPER_READY="$route_reaper_ready" \
      NODE_OPTIONS="--require=$route_reaper_shim" \
      node --no-warnings "$SCRIPT" serve > "$route_reaper_one_out"
) &
route_reaper_one_pid=$!
for _ in $(seq 1 100); do
  [ -f "$route_reaper_ready" ] && break
  sleep 0.02
done
[ -f "$route_reaper_ready" ] || fail "the first dead-owner reaper did not reach its confirming read"
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | node --no-warnings "$SCRIPT" serve > "$route_reaper_two_out"
) &
route_reaper_two_pid=$!
wait "$route_reaper_one_pid" || fail "the first concurrent route-lock reaper failed"
wait "$route_reaper_two_pid" || fail "the second concurrent route-lock reaper failed"
OUT_ONE="$route_reaper_one_out" OUT_TWO="$route_reaper_two_out" node --no-warnings <<'NODE' \
  || fail "concurrent route-lock reapers did not serialize through exact ownership"
const fs = require('node:fs');
for (const file of [process.env.OUT_ONE, process.env.OUT_TWO]) {
  const value = JSON.parse(fs.readFileSync(file, 'utf8')).result?.structuredContent;
  if (value?.lane?.active !== false) process.exit(1);
}
NODE
[ ! -e "$route_lock" ] || fail "concurrent reapers left route-lock residue"
rm -f "$route_reaper_shim" "$route_reaper_ready" "$route_reaper_one_out" "$route_reaper_two_out"
pass "fm-playbot-lanes: concurrent dead-owner reapers preserve one lock generation"

route_short_write_shim="$FIXTURE_ROOT/short-route-lock-owner.cjs"
cat > "$route_short_write_shim" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalOpenSync = fs.openSync;
const originalWriteSync = fs.writeSync;
const pendingDescriptors = new Set();
let shortened = false;
fs.openSync = function trackPendingOwner(file, ...rest) {
  const descriptor = originalOpenSync.call(fs, file, ...rest);
  if (path.resolve(String(file)).startsWith(`${path.resolve(process.env.FM_TEST_ROUTE_LOCK)}.pending-`)) pendingDescriptors.add(descriptor);
  return descriptor;
};
fs.writeSync = function shortOwnerWrite(descriptor, data, ...rest) {
  if (pendingDescriptors.has(descriptor) && !shortened && Buffer.isBuffer(data)) {
    shortened = true;
    const [offset, length, position] = rest;
    return originalWriteSync.call(fs, descriptor, data, offset, Math.max(1, Math.floor(length / 2)), position);
  }
  return originalWriteSync.call(fs, descriptor, data, ...rest);
};
NODE
out=$(printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
  | FM_TEST_ROUTE_LOCK="$route_lock" \
    NODE_OPTIONS="--require=$route_short_write_shim" \
    node --no-warnings "$SCRIPT" serve)
OUT="$out" node --no-warnings <<'NODE' || fail "a short owner-record write published an unreadable route lock"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.lane?.active !== false) process.exit(1);
NODE
[ ! -e "$route_lock" ] || fail "short owner-record write left route-lock residue"
rm -f "$route_short_write_shim"
pass "fm-playbot-lanes: route-lock owner publication completes short writes"

route_release_race_shim="$FIXTURE_ROOT/route-lock-release-race.cjs"
route_release_owner_ready="$FIXTURE_ROOT/route-lock-release-owner-ready"
route_release_owner_go="$FIXTURE_ROOT/route-lock-release-owner-go"
route_release_contender_ready="$FIXTURE_ROOT/route-lock-release-contender-ready"
route_release_contender_go="$FIXTURE_ROOT/route-lock-release-contender-go"
route_release_owner_out="$FIXTURE_ROOT/route-lock-release-owner.json"
route_release_contender_out="$FIXTURE_ROOT/route-lock-release-contender.json"
cat > "$route_release_race_shim" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalLstatSync = fs.lstatSync;
const originalWriteFileSync = fs.writeFileSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
let paused = false;
fs.lstatSync = function pauseContenderAfterObservation(file, ...rest) {
  const result = originalLstatSync.call(fs, file, ...rest);
  if (!paused
    && process.env.FM_TEST_LOCK_ROLE === 'contender'
    && path.resolve(String(file)) === path.resolve(process.env.FM_TEST_ROUTE_LOCK)) {
    paused = true;
    originalWriteFileSync.call(fs, process.env.FM_TEST_LOCK_READY, 'ready\n');
    while (!fs.existsSync(process.env.FM_TEST_LOCK_GO)) Atomics.wait(wait, 0, 0, 20);
  }
  return result;
};
fs.writeFileSync = function pauseOwnerMutation(file, ...rest) {
  const resolved = path.resolve(String(file));
  const route = path.resolve(process.env.FM_TEST_ROUTE_FILE);
  if (!paused
    && process.env.FM_TEST_LOCK_ROLE === 'owner'
    && resolved.startsWith(`${route}.`)
    && resolved.endsWith('.tmp')) {
    paused = true;
    const result = originalWriteFileSync.call(fs, file, ...rest);
    originalWriteFileSync.call(fs, process.env.FM_TEST_LOCK_READY, 'ready\n');
    while (!fs.existsSync(process.env.FM_TEST_LOCK_GO)) Atomics.wait(wait, 0, 0, 20);
    return result;
  }
  return originalWriteFileSync.call(fs, file, ...rest);
};
NODE
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | FM_TEST_LOCK_ROLE=owner \
      FM_TEST_ROUTE_LOCK="$route_lock" \
      FM_TEST_ROUTE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json" \
      FM_TEST_LOCK_READY="$route_release_owner_ready" \
      FM_TEST_LOCK_GO="$route_release_owner_go" \
      NODE_OPTIONS="--require=$route_release_race_shim" \
      node --no-warnings "$SCRIPT" serve > "$route_release_owner_out"
) &
route_release_owner_pid=$!
for _ in $(seq 1 100); do
  [ -f "$route_release_owner_ready" ] && break
  sleep 0.02
done
[ -f "$route_release_owner_ready" ] || fail "the route-lock owner did not pause before release"
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | FM_TEST_LOCK_ROLE=contender \
      FM_TEST_ROUTE_LOCK="$route_lock" \
      FM_TEST_ROUTE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json" \
      FM_TEST_LOCK_READY="$route_release_contender_ready" \
      FM_TEST_LOCK_GO="$route_release_contender_go" \
      NODE_OPTIONS="--require=$route_release_race_shim" \
      node --no-warnings "$SCRIPT" serve > "$route_release_contender_out"
) &
route_release_contender_pid=$!
for _ in $(seq 1 100); do
  [ -f "$route_release_contender_ready" ] && break
  sleep 0.02
done
[ -f "$route_release_contender_ready" ] || fail "the route-lock contender did not pause after observing the owner"
touch "$route_release_owner_go"
sleep 0.2
[ ! -s "$route_release_owner_out" ] || fail "the route-lock owner released outside the shared acquisition boundary"
touch "$route_release_contender_go"
wait "$route_release_owner_pid" || fail "the route-lock owner failed during serialized release"
wait "$route_release_contender_pid" || fail "the route-lock contender failed after owner release"
OWNER_OUT="$route_release_owner_out" CONTENDER_OUT="$route_release_contender_out" node --no-warnings <<'NODE' \
  || fail "route-lock release and recovery did not serialize both mutations"
const fs = require('node:fs');
for (const file of [process.env.OWNER_OUT, process.env.CONTENDER_OUT]) {
  const value = JSON.parse(fs.readFileSync(file, 'utf8')).result?.structuredContent;
  if (value?.lane?.active !== false) process.exit(1);
}
NODE
[ ! -e "$route_lock" ] || fail "release-versus-recovery serialization left route-lock residue"
rm -f \
  "$route_release_race_shim" \
  "$route_release_owner_ready" \
  "$route_release_owner_go" \
  "$route_release_contender_ready" \
  "$route_release_contender_go" \
  "$route_release_owner_out" \
  "$route_release_contender_out"
pass "fm-playbot-lanes: route-lock release serializes with recovery"

route_lock_swap="$FIXTURE_ROOT/swap-route-lock-owner.cjs"
cat > "$route_lock_swap" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalReadFileSync = fs.readFileSync;
let swapped = false;
fs.readFileSync = function swapRouteLockOwner(file, ...rest) {
  if (!swapped && path.resolve(String(file)) === path.resolve(process.env.FM_TEST_ROUTE_LOCK)) {
    fs.writeFileSync(file, `${JSON.stringify({
      pid: process.pid,
      identity: 'linux:foreign-generation:1',
      token: process.env.FM_TEST_FOREIGN_TOKEN,
    })}\n`);
    swapped = true;
  }
  return originalReadFileSync.call(fs, file, ...rest);
};
NODE
foreign_token=33333333333333333333333333333333
out=$(printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
  | FM_TEST_ROUTE_LOCK="$route_lock" \
    FM_TEST_FOREIGN_TOKEN="$foreign_token" \
    NODE_OPTIONS="--require=$route_lock_swap" \
    node --no-warnings "$SCRIPT" serve)
OUT="$out" node --no-warnings <<'NODE' || fail "route-lock release did not refuse changed ownership"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('ownership changed before release')) process.exit(1);
NODE
ROUTE_LOCK="$route_lock" FOREIGN_TOKEN="$foreign_token" node --no-warnings <<'NODE' \
  || fail "route-lock release removed another owner's generation"
const owner = JSON.parse(require('node:fs').readFileSync(process.env.ROUTE_LOCK, 'utf8'));
if (owner.token !== process.env.FOREIGN_TOKEN) process.exit(1);
NODE
rm -f "$route_lock"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the lane could not be reactivated after the ownership-release fixture"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane.active !== true) process.exit(1);
NODE
pass "fm-playbot-lanes: route-lock release preserves another owner generation"

route_lock_publish="$FIXTURE_ROOT/pause-route-lock-publish.cjs"
route_lock_publish_ready="$FIXTURE_ROOT/route-lock-publish-ready"
route_lock_publish_release="$FIXTURE_ROOT/route-lock-publish-release"
route_lock_publish_out="$FIXTURE_ROOT/route-lock-publish-out.json"
route_lock_publish_contender_out="$FIXTURE_ROOT/route-lock-publish-contender-out.json"
cat > "$route_lock_publish" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalOpenSync = fs.openSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
let paused = false;
fs.openSync = function pauseBeforeOwnerPublication(file, ...rest) {
  const resolved = path.resolve(String(file));
  const lock = path.resolve(process.env.FM_TEST_ROUTE_LOCK);
  const legacyOwner = path.dirname(resolved) === lock && path.basename(resolved).startsWith('owner-');
  const pendingOwner = resolved.startsWith(`${lock}.pending-`);
  if (!paused && (legacyOwner || pendingOwner)) {
    paused = true;
    fs.writeFileSync(process.env.FM_TEST_ROUTE_READY, 'ready\n');
    while (!fs.existsSync(process.env.FM_TEST_ROUTE_RELEASE)) Atomics.wait(wait, 0, 0, 20);
  }
  return originalOpenSync.call(fs, file, ...rest);
};
NODE
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | FM_TEST_ROUTE_LOCK="$route_lock" \
      FM_TEST_ROUTE_READY="$route_lock_publish_ready" \
      FM_TEST_ROUTE_RELEASE="$route_lock_publish_release" \
      NODE_OPTIONS="--require=$route_lock_publish" \
      node --no-warnings "$SCRIPT" serve > "$route_lock_publish_out"
) &
route_lock_publish_pid=$!
for _ in $(seq 1 100); do
  [ -f "$route_lock_publish_ready" ] && break
  sleep 0.02
done
[ -f "$route_lock_publish_ready" ] || fail "route-lock publisher did not reach its deterministic pause"
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | node --no-warnings "$SCRIPT" serve > "$route_lock_publish_contender_out"
) &
route_lock_publish_contender_pid=$!
sleep 0.2
[ ! -s "$route_lock_publish_contender_out" ] || fail "a contender crossed the pending ownership publication boundary"
touch "$route_lock_publish_release"
wait "$route_lock_publish_pid" || fail "a live pending route-lock owner was reclaimed"
wait "$route_lock_publish_contender_pid" || fail "the pending route-lock contender failed after publication"
OWNER_OUT="$route_lock_publish_out" CONTENDER_OUT="$route_lock_publish_contender_out" node --no-warnings <<'NODE' \
  || fail "pending ownership publication did not serialize both route mutations"
const fs = require('node:fs');
for (const file of [process.env.OWNER_OUT, process.env.CONTENDER_OUT]) {
  const value = JSON.parse(fs.readFileSync(file, 'utf8')).result?.structuredContent;
  if (value?.lane?.active !== false) process.exit(1);
}
NODE
[ ! -e "$route_lock" ] || fail "atomic route-lock publication left final lock residue"
rm -f \
  "$route_lock_publish" \
  "$route_lock_publish_ready" \
  "$route_lock_publish_release" \
  "$route_lock_publish_out" \
  "$route_lock_publish_contender_out"
pass "fm-playbot-lanes: route-lock ownership publishes atomically before acquisition"

printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path"),\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the lane could not be reactivated for portable lock identity coverage"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane.active !== true) process.exit(1);
NODE
route_lock_identity_shim="$FIXTURE_ROOT/route-lock-identity-shim.cjs"
route_lock_identity_ready="$FIXTURE_ROOT/route-lock-identity-ready"
route_lock_identity_release="$FIXTURE_ROOT/route-lock-identity-release"
route_lock_identity_owner_out="$FIXTURE_ROOT/route-lock-identity-owner.json"
route_lock_identity_contender_out="$FIXTURE_ROOT/route-lock-identity-contender.json"
cat > "$route_lock_identity_shim" <<'NODE'
Object.defineProperty(process, 'platform', { value: 'darwin' });
const childProcess = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { syncBuiltinESMExports } = require('node:module');
const originalSpawnSync = childProcess.spawnSync;
const originalWriteFileSync = fs.writeFileSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
childProcess.spawnSync = function stableProcessStart(command, args, options = {}) {
  if ((command === 'ps' || command === '/bin/ps') && args?.includes('lstart=')) {
    const environment = options.env ?? process.env;
    const pid = args.at(-1);
    return {
      status: 0,
      stdout: `start pid=${pid} tz=${environment.TZ ?? ''} locale=${environment.LC_ALL ?? ''}\n`,
      stderr: '',
    };
  }
  return originalSpawnSync.call(childProcess, command, args, options);
};
syncBuiltinESMExports();
fs.writeFileSync = function pauseRouteMutation(file, ...rest) {
  const resolved = path.resolve(String(file));
  const route = path.resolve(process.env.FM_TEST_ROUTE_FILE);
  if (process.env.FM_TEST_PAUSE_ROUTE === '1'
    && resolved.startsWith(`${route}.`)
    && resolved.endsWith('.tmp')) {
    originalWriteFileSync.call(fs, file, ...rest);
    originalWriteFileSync.call(fs, process.env.FM_TEST_ROUTE_READY, 'ready\n');
    while (!fs.existsSync(process.env.FM_TEST_ROUTE_RELEASE)) Atomics.wait(wait, 0, 0, 20);
    return;
  }
  return originalWriteFileSync.call(fs, file, ...rest);
};
NODE
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | TZ=Pacific/Honolulu \
      FM_TEST_ROUTE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json" \
      FM_TEST_ROUTE_READY="$route_lock_identity_ready" \
      FM_TEST_ROUTE_RELEASE="$route_lock_identity_release" \
      FM_TEST_PAUSE_ROUTE=1 \
      NODE_OPTIONS="--require=$route_lock_identity_shim" \
      node --no-warnings "$SCRIPT" serve > "$route_lock_identity_owner_out"
) &
route_lock_identity_owner_pid=$!
for _ in $(seq 1 100); do
  [ -f "$route_lock_identity_ready" ] && break
  sleep 0.02
done
[ -f "$route_lock_identity_ready" ] || fail "portable route-lock owner did not reach its deterministic pause"
(
  printf '%s\n' "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"close_lane\",\"arguments\":{\"laneId\":\"$lane_id\"}}}" \
    | TZ=Asia/Kolkata \
      FM_TEST_ROUTE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$lane_id.json" \
      NODE_OPTIONS="--require=$route_lock_identity_shim" \
      node --no-warnings "$SCRIPT" serve > "$route_lock_identity_contender_out"
) &
route_lock_identity_contender_pid=$!
sleep 0.5
if [ -s "$route_lock_identity_contender_out" ]; then
  touch "$route_lock_identity_release"
  wait "$route_lock_identity_owner_pid" || true
  wait "$route_lock_identity_contender_pid" || true
  fail "caller timezone differences reclaimed a live route-lock owner"
fi
touch "$route_lock_identity_release"
wait "$route_lock_identity_owner_pid" || fail "portable route-lock owner failed after release"
wait "$route_lock_identity_contender_pid" || fail "portable route-lock contender failed after owner release"
OWNER_OUT="$route_lock_identity_owner_out" CONTENDER_OUT="$route_lock_identity_contender_out" node --no-warnings <<'NODE' \
  || fail "portable route-lock identity did not serialize both mutations"
const fs = require('node:fs');
for (const file of [process.env.OWNER_OUT, process.env.CONTENDER_OUT]) {
  const value = JSON.parse(fs.readFileSync(file, 'utf8')).result?.structuredContent;
  if (value?.lane?.active !== false) process.exit(1);
}
NODE
[ ! -e "$route_lock" ] || fail "portable route-lock identity left final lock residue"
rm -f \
  "$route_lock_identity_shim" \
  "$route_lock_identity_ready" \
  "$route_lock_identity_release" \
  "$route_lock_identity_owner_out" \
  "$route_lock_identity_contender_out"
pass "fm-playbot-lanes: route-lock identity ignores caller timezone and locale"

node --no-warnings "$SCRIPT" install >/dev/null
node --no-warnings "$SCRIPT" install >/dev/null
CONFIG="$PLAYBOT_HARNESS_HOME/config.toml" HOOKS="$PLAYBOT_HARNESS_HOME/hooks.json" node --no-warnings <<'NODE' || fail "install was not idempotent"
const fs = require('node:fs');
const config = fs.readFileSync(process.env.CONFIG, 'utf8');
const hooks = JSON.parse(fs.readFileSync(process.env.HOOKS, 'utf8'));
if ((config.match(/\[mcp_servers\.playbot_lanes\]/g) || []).length !== 1) process.exit(1);
const commands = Object.values(hooks.hooks).flatMap(groups => groups.flatMap(group => group.hooks || [])).map(hook => hook.command || '');
if (commands.filter(command => command.includes('hook-pretool')).length !== 1) process.exit(1);
if (commands.filter(command => command.includes('hook-stop')).length !== 1) process.exit(1);
NODE
pass "fm-playbot-lanes: installer merges one MCP server and one hook of each kind"

out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" node --no-warnings <<'NODE' || fail "doctor did not recognize the exact installed hook set as ready"
const value = JSON.parse(process.env.OUT);
if (!value.hooks.ready || value.hooks.preToolUse !== 1 || value.hooks.stop !== 1) process.exit(1);
NODE
pass "fm-playbot-lanes: hook readiness requires one owned hook of each kind"

threads_before=$(FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
process.stdout.write(String(db.prepare('SELECT COUNT(*) AS count FROM workspace_threads').get().count));
db.close();
NODE
)
setup_out=$(node --no-warnings "$SCRIPT" setup)
setup_rc=$?
[ "$setup_rc" -ne 0 ] || fail "setup succeeded without a reachable Playbot renderer"
OUT="$setup_out" node --no-warnings <<'NODE' || fail "setup did not fail closed with inspectable readiness checks"
const value = JSON.parse(process.env.OUT);
if (value.ready !== false || value.changed !== true) process.exit(1);
if (value.checks.renderer !== false || value.checks.controllerPresent !== true) process.exit(1);
if (!value.checks.hooks.ready || value.checks.expectedToolCount !== 39) process.exit(1);
NODE
threads_after=$(FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
process.stdout.write(String(db.prepare('SELECT COUNT(*) AS count FROM workspace_threads').get().count));
db.close();
NODE
)
[ "$threads_before" = "$threads_after" ] || fail "setup created or removed a Playbot chat"
pass "fm-playbot-lanes: setup repairs only when needed and never creates a startup chat"

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_projects","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "list_projects did not expose each workspace root's branch"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const project = value.projects.find(candidate => candidate.id === 'project-worker');
const roots = project.workspaces[0].roots;
if (roots.length !== 1 || roots[0].branch !== 'main' || !roots[0].path) process.exit(1);
NODE
pass "fm-playbot-lanes: workspace root branches are visible in the global topology"

# The remaining tests exercise Playbot IPC end to end against a hermetic fake
# DevTools endpoint whose window.electronAPI.invoke stub records every call and
# emulates workspace and thread creation against the fixture database.
# The fixture serves the Playbot 0.94.0 surface (threads:launch) by default and
# the pre-0.94 surface (workspace:create plus threads:openThread) when the
# ipc-mode file contains "legacy", and the mode/from launch surface when it
# contains "mode".
cat > "$FIXTURE_ROOT/fake-cdp.mjs" <<'NODE'
import crypto from 'node:crypto';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import vm from 'node:vm';
import { DatabaseSync } from 'node:sqlite';

const desktop = path.join(process.env.FIXTURE_ROOT, 'desktop');
const callsFile = path.join(process.env.FIXTURE_ROOT, 'ipc-calls.jsonl');
const channelFile = path.join(process.env.FIXTURE_ROOT, 'channel-state.json');
const channelBadFile = path.join(process.env.FIXTURE_ROOT, 'channel-bad');
const modeFile = path.join(process.env.FIXTURE_ROOT, 'ipc-mode');
const snapshotFile = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const capturedEnvelope = JSON.parse(fs.readFileSync(process.env.PLAYBOT_0117_SNAPSHOT_FIXTURE, 'utf8'));
const versionFile = path.join(process.env.FIXTURE_ROOT, 'app-version');
const missingFile = path.join(process.env.FIXTURE_ROOT, 'ipc-missing');
const reconcileFile = path.join(process.env.FIXTURE_ROOT, 'send-reconciles');
const metadataFlakyFile = path.join(process.env.FIXTURE_ROOT, 'metadata-flaky');
const metadataVersionlessFile = path.join(process.env.FIXTURE_ROOT, 'metadata-versionless');
const sendDropFile = path.join(process.env.FIXTURE_ROOT, 'send-drop-key');
const steerResponseFile = path.join(process.env.FIXTURE_ROOT, 'steer-response');
const refreshFailureFile = path.join(process.env.FIXTURE_ROOT, 'refresh-failure');
const mcpSchemaVersionFile = path.join(process.env.FIXTURE_ROOT, 'mcp-schema-version');
// "current" serves the unprefixed mcpServers:* channels of Playbot 0.145.0 and
// rejects the legacy codex:mcpServers:* names as missing handlers.
const mcpChannelsFile = path.join(process.env.FIXTURE_ROOT, 'mcp-channels');
// The same drop mechanism aimed at the snapshot Playbot returns WITH a completed
// write, so the post-action reads can be driven without touching the pre-action
// read in the same tool call.
const afterDropFile = path.join(process.env.FIXTURE_ROOT, 'after-drop-key');
const sendFailsFile = path.join(process.env.FIXTURE_ROOT, 'send-fails');
const sendHoldsWorkingFile = path.join(process.env.FIXTURE_ROOT, 'send-holds-working');
const sendAcceptedFile = path.join(process.env.FIXTURE_ROOT, 'send-accepted-at');
const sendPriorCompletesFile = path.join(process.env.FIXTURE_ROOT, 'send-prior-completes-at');
const sendCompletesFile = path.join(process.env.FIXTURE_ROOT, 'send-completes-at');
// A modern Playbot whose send path returns something that is not a snapshot at
// all: the verdict is unknown for the same reason a legacy Playbot's is, but on
// a version that can report one, so the two have to be told apart.
const sendNonObjectFile = path.join(process.env.FIXTURE_ROOT, 'send-non-object');
// A Playbot that ACCEPTS the chat-creation capability probe instead of rejecting
// it: the adapter refuses to guess which API it is talking to, so the detection
// itself throws while the send that came before it already succeeded.
const probeAcceptedFile = path.join(process.env.FIXTURE_ROOT, 'launch-accepts-probe');
// A Playbot that persists a different execution reasoning level than the one
// threads:launch requested, the way a catalog fallback or clamp would: the
// adapter's read-back has to report what was persisted, not echo the request.
const launchPersistedExecutionLevelFile = path.join(process.env.FIXTURE_ROOT, 'launch-persisted-execution-level');
// A Playbot whose workspace stops resolving as active right after a chat is
// launched into it, so dispatch's post-creation branch read-back fails.
const launchDeactivatesWorkspaceFile = path.join(process.env.FIXTURE_ROOT, 'launch-deactivates-workspace');
// Playbot's own creation race: the workspaces row can be readable before its
// workspace_roots rows are committed. "never" leaves them uncommitted forever;
// a millisecond count commits them from a later tick of this long-lived server,
// so a reader genuinely watches them appear rather than being told they did.
const workspaceRootsDelayFile = path.join(process.env.FIXTURE_ROOT, 'workspace-roots-delay-ms');
// The other half of the same creation race: the workspaces row of a workspace
// this dispatch just created can stop resolving while a reader is still
// re-reading it, so a later read throws where it resolves rather than reporting
// coverage at all.
const workspaceVanishesAfterFile = path.join(process.env.FIXTURE_ROOT, 'workspace-vanishes-after-ms');
// Where a deferred write that never won the write lock records itself. The
// reader under test polls this same database file, the fixture is not in WAL
// mode, and a throw out of a deferred timer would kill this long-lived server
// and every later check with it, so exhaustion is written here instead.
const deferredWriteFailureFile = path.join(process.env.FIXTURE_ROOT, 'deferred-write-failure');
const workspaceDeleteFailAfterFile = path.join(process.env.FIXTURE_ROOT, 'workspace-delete-fail-after');
const workspaceDeleteRootRowFailAfterFile = path.join(process.env.FIXTURE_ROOT, 'workspace-delete-root-row-fail-after');
const workspaceDeleteSucceedsWithoutRemovalFile = path.join(process.env.FIXTURE_ROOT, 'workspace-delete-succeeds-without-removal');
// Simulates a Playbot launch schema that only ever provisions one project
// root regardless of how many the project has, the way the documented quick
// strategy's single-root provisioning would if a caller mistook it for the
// project strategy's every-root coverage.
const createWorkspaceSingleRootFile = path.join(process.env.FIXTURE_ROOT, 'create-workspace-single-root');
let createCounter = 0;
let threadCounter = 0;
let sendCounter = 0;
let metadataFailures = 0;
let metadataVersionlessReads = 0;

function currentMode() {
  try {
    return fs.readFileSync(modeFile, 'utf8').trim() || 'modern';
  } catch {
    return 'modern';
  }
}

function readFileOr(file, fallback) {
  try {
    const text = fs.readFileSync(file, 'utf8').trim();
    return text || fallback;
  } catch {
    return fallback;
  }
}

function missingChannels() {
  return readFileOr(missingFile, '').split(/\s+/).filter(Boolean);
}

function emptySnapshot(threadId) {
  return {
    threadId,
    phase: { kind: 'ready', threadId: `session-${threadId}` },
    agentStatus: 'ready',
    userInputRequests: [],
    approvalRequests: [],
    mcpElicitationRequests: [],
    respondingRequestIds: [],
    pendingMessages: [],
    outboundMessages: [],
  };
}

// A projection can be REMOVED or arrive as null; both are unreadable shapes and
// both must refuse, so the drop knobs take "<key>" or "<key>:null".
function applyDropSpec(snapshot, spec) {
  const [key, mode] = spec.split(':');
  const partial = { ...snapshot };
  if (mode === 'null') partial[key] = null;
  else delete partial[key];
  return partial;
}

function projectedSnapshot(snapshot, drop = '') {
  if (!readFileOr(path.join(process.env.FIXTURE_ROOT, 'snapshot-envelope'), '')) {
    return drop ? applyDropSpec(snapshot, drop) : snapshot;
  }
  const state = { ...capturedEnvelope.state, ...snapshot };
  return { ...capturedEnvelope, state: drop ? applyDropSpec(state, drop) : state };
}

function loadSnapshots() {
  try {
    return JSON.parse(fs.readFileSync(snapshotFile, 'utf8'));
  } catch {
    return {};
  }
}

function saveSnapshots(store) {
  fs.writeFileSync(snapshotFile, `${JSON.stringify(store, null, 2)}\n`);
}

function snapshotFor(threadId) {
  const store = loadSnapshots();
  return store[threadId] ?? emptySnapshot(threadId);
}

// A write from a later tick of this long-lived server, through its own handle,
// against a database the reader under test is polling read-only. The fixture is
// deliberately not in WAL mode, so a contended write can raise SQLITE_BUSY; it
// waits for the lock, retries on a bounded schedule, and on exhaustion records
// itself so the check that needed the write fails instead of the server dying
// and taking every later check with it. One transaction per attempt keeps a
// retry from applying a partial write twice.
function scheduleDeferredWrite(mutate, delayMs, attemptsLeft = 20) {
  setTimeout(() => {
    let later;
    try {
      later = new DatabaseSync(path.join(desktop, 'playbot.db'), { timeout: 5000 });
      later.exec('BEGIN IMMEDIATE');
      try {
        mutate(later);
        later.exec('COMMIT');
      } catch (error) {
        try {
          later.exec('ROLLBACK');
        } catch {
          // Nothing to roll back when the transaction never opened.
        }
        throw error;
      }
    } catch (error) {
      if (attemptsLeft > 0) {
        scheduleDeferredWrite(mutate, 50, attemptsLeft - 1);
        return;
      }
      fs.appendFileSync(deferredWriteFailureFile, `${error instanceof Error ? error.message : String(error)}\n`);
    } finally {
      later?.close();
    }
  }, delayMs);
}

function createWorkspaceRows(db, spec) {
  const mode = currentMode();
  if (mode === 'mode' || mode === 'current' || mode === 'computer') {
    if (Object.keys(spec).some((key) => !['projectId', 'mode', 'baseRef', 'branch'].includes(key))) throw new Error('new workspace payload has unrecognized keys');
    if (spec.mode !== 'from') throw new Error('new workspace payload requires mode from');
  } else if (spec.strategy !== 'project') throw new Error('fixture implements only the project strategy');
  const project = db.prepare('SELECT id FROM projects WHERE id = ?').get(spec.projectId);
  if (!project) throw new Error(`Unknown project: ${spec.projectId}`);
  createCounter += 1;
  const id = `ws-created-${createCounter}`;
  const branch = readFileOr(path.join(process.env.FIXTURE_ROOT, 'ignore-requested-branch'), '') ? `generated-${createCounter}` : spec.branch ?? `generated-${createCounter}`;
  const now = new Date().toISOString();
  db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
    .run(id, spec.projectId, spec.name ?? null, 'worktree', 0, 'active', now, now);
  const allRoots = db.prepare(`
    SELECT pr.id AS root_id, r.path AS repo_path FROM project_roots pr
    JOIN repositories r ON r.id = pr.repository_id WHERE pr.project_id = ?
  `).all(spec.projectId);
  const roots = readFileOr(createWorkspaceSingleRootFile, '') ? allRoots.slice(0, 1) : allRoots;
  const rows = [];
  for (const root of roots) {
    const worktreePath = path.join(root.repo_path, '.worktrees', branch);
    const created = spawnSync('git', ['-C', root.repo_path, 'worktree', 'add', '--detach', worktreePath, 'main'], { encoding: 'utf8' });
    if (created.status !== 0) throw new Error((created.stderr || created.stdout || 'git worktree add failed').trim());
    rows.push([id, root.root_id, worktreePath, branch]);
  }
  const rootsDelay = readFileOr(workspaceRootsDelayFile, '');
  const commitRoots = (handle) => {
    for (const row of rows) handle.prepare('INSERT INTO workspace_roots (workspace_id, project_root_id, path, branch) VALUES (?, ?, ?, ?)').run(...row);
  };
  if (!rootsDelay) {
    commitRoots(db);
  } else if (rootsDelay !== 'never') {
    scheduleDeferredWrite(commitRoots, Number(rootsDelay));
  }
  const vanishesAfter = readFileOr(workspaceVanishesAfterFile, '');
  if (vanishesAfter) {
    scheduleDeferredWrite((handle) => {
      handle.prepare('DELETE FROM workspaces WHERE id = ?').run(id);
    }, Number(vanishesAfter));
  }
  return { id, name: spec.name ?? null };
}

function launchThread(db, payload) {
  for (const key of Object.keys(payload)) {
    if (!['activate', 'destination', 'message', 'thread'].includes(key)) throw new Error(`Unrecognized key: ${key}`);
  }
  const thread = payload.thread ?? {};
  for (const key of Object.keys(thread)) {
    if (!['title', 'approvalMode', 'planMode', 'sessionId', 'sessionProviderKey', 'ephemeral', 'draftInput', 'planningModel', 'planningReasoningLevel', 'executionModel', 'executionReasoningLevel', 'modeProfilesLinked'].includes(key)) {
      throw new Error(`Unrecognized thread key: ${key}`);
    }
  }
  if (typeof thread.title !== 'string' || !thread.title.trim()) throw new Error('thread.title must be a non-empty string');
  if (!['default', 'auto-review', 'full-access'].includes(thread.approvalMode)) throw new Error('thread.approvalMode is invalid');
  if (typeof thread.planMode !== 'boolean') throw new Error('thread.planMode must be a boolean');
  if (payload.message !== undefined) throw new Error('fixture does not implement launch messages');
  const destination = payload.destination ?? {};
  let workspace;
  let createdWorkspace = false;
  if (destination.kind === 'existing-workspace') {
    workspace = db.prepare('SELECT id, name FROM workspaces WHERE id = ?').get(destination.workspaceId);
    if (!workspace) throw new Error(`Workspace not found: ${destination.workspaceId}`);
  } else if (destination.kind === 'new-workspace') {
    workspace = createWorkspaceRows(db, destination.workspace ?? {});
    createdWorkspace = true;
  } else {
    throw new Error("Invalid discriminator value. Expected 'existing-workspace' | 'new-workspace'");
  }
  threadCounter += 1;
  const id = `thread-created-${threadCounter}`;
  const now = new Date().toISOString();
  db.prepare(`INSERT INTO workspace_threads (
    id, workspace_id, title, position, is_active, session_id, approval_mode,
    plan_mode, ephemeral, draft_input, pending_queue_json, agent_status,
    has_unread, last_user_activity_at, created_at, updated_at, archived
  ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
    .run(id, workspace.id, thread.title, 0, 1, null, thread.approvalMode, thread.planMode ? 1 : 0, 0, '', null, 'ready', 0, now, now, now, 0);
  db.prepare(`UPDATE workspace_threads SET
    planning_model = ?, planning_reasoning_level = ?, execution_model = ?,
    execution_reasoning_level = ?, mode_profiles_linked = ? WHERE id = ?`)
    .run(thread.planningModel ?? null, thread.planningReasoningLevel ?? null,
      thread.executionModel ?? null, readFileOr(launchPersistedExecutionLevelFile, '') || (thread.executionReasoningLevel ?? null),
      thread.modeProfilesLinked === undefined ? null : Number(thread.modeProfilesLinked), id);
  if (readFileOr(launchDeactivatesWorkspaceFile, '')) {
    db.prepare("UPDATE workspaces SET archive_state = 'archiving' WHERE id = ?").run(workspace.id);
  }
  const activate = payload.activate !== false;
  return {
    workspace: { id: workspace.id, name: workspace.name ?? null },
    thread: { id, workspaceId: workspace.id, title: thread.title },
    selectedWorkspaceId: activate ? workspace.id : null,
    activate,
    createdWorkspace,
  };
}

async function electronInvoke(channel, payload, computer) {
  fs.appendFileSync(callsFile, `${JSON.stringify({ channel, payload, computer })}\n`);
  const mode = currentMode();
  const current = mode === 'current' || mode === 'computer';
  if (mode === 'computer-stack' && /^mcpServers:/.test(channel) && computer?.computer !== 'this') {
    throw new Error(`${channel} names no computer.`);
  }
  if (mode.startsWith('computer') && (channel.startsWith('threads:') || channel.startsWith('workspace:')) && computer?.computer !== 'this') {
    if (channel === 'threads:launch') throw new Error('threads:launch names no computer.');
    throw new Error(`${channel} names no computer.`);
  }
  if (missingChannels().includes(channel)) throw new Error(`No handler registered for '${channel}'`);
  const db = new DatabaseSync(path.join(desktop, 'playbot.db'));
  try {
    if (channel.startsWith('conversations:')) {
      const initialId = '11111111-1111-4111-8111-111111111111';
      const initial = { channels: [{ id: initialId, name: 'fixture', kind: 'channel', memberCount: 2 }], members: { [initialId]: [{ type: 'user', id: '22222222-2222-4222-8222-222222222222', name: 'Owner' }, { type: 'agent', id: '33333333-3333-4333-8333-333333333333', name: 'Firstmate' }] }, messages: { [initialId]: [] } };
      const state = fs.existsSync(channelFile) ? JSON.parse(fs.readFileSync(channelFile, 'utf8')) : initial;
      const save = () => fs.writeFileSync(channelFile, JSON.stringify(state));
      if (channel === 'conversations:channels') return fs.existsSync(channelBadFile) ? { broken: true } : state.channels;
      if (channel === 'conversations:organizationMembers') return { members: [{ id: '22222222-2222-4222-8222-222222222222', name: 'Owner' }, { id: '44444444-4444-4444-8444-444444444444', name: 'Colleague' }], canManage: false };
      if (channel === 'conversations:agents') return [{ id: '33333333-3333-4333-8333-333333333333', name: 'Firstmate' }];
      if (channel === 'conversations:create') {
        const row = { id: crypto.randomUUID(), name: payload.name, kind: 'channel', memberCount: 1 };
        state.channels.push(row); state.members[row.id] = [initial.members[initialId][0]]; state.messages[row.id] = []; save(); return row;
      }
      const id = payload?.conversationId;
      if (!state.channels.some((item) => item.id === id)) throw new Error(`Unknown conversation ${id}`);
      if (channel === 'conversations:participants') return { participants: state.members[id] };
      if (channel === 'conversations:addMember' || channel === 'conversations:joinAgent') {
        const member = channel.endsWith('addMember') ? { type: 'user', id: payload.userId, name: 'Member' } : { type: 'agent', id: payload.agentId, name: 'Agent' };
        if (!state.members[id].some((item) => item.type === member.type && item.id === member.id)) state.members[id].push(member);
        save(); return member;
      }
      if (channel === 'conversations:post') {
        const existing = state.messages[id].find((item) => item.clientMessageId === payload.clientMessageId);
        if (existing) return existing;
        const item = { id: crypto.randomUUID(), seq: state.messages[id].length + 1, conversationId: id, sender: initial.members[initialId][0], clientMessageId: payload.clientMessageId, body: payload.body, mentions: payload.mentions ?? [], payload: { kind: 'text' }, parentMessageId: payload.parentMessageId ?? null, alsoInChannel: payload.alsoInChannel ?? false, createdAt: new Date().toISOString() };
        state.messages[id].push(item); save(); return item;
      }
      if (channel === 'conversations:read' || channel === 'conversations:messages') {
        const all = channel.endsWith('read') || !payload.withChanges
          ? state.messages[id].filter((item) => !item.parentMessageId || item.alsoInChannel)
          : state.messages[id];
        const selected = all.filter((item) => payload.after === undefined || item.seq > payload.after).filter((item) => payload.before === undefined || item.seq < payload.before);
        // The live raw IPC can return one message while head is farther ahead
        // and hasMore is false; the watcher must follow head, not that flag.
        const bounded = channel.endsWith('messages') ? selected.slice(0, 1) : selected.slice(0, payload.limit ?? 40);
        const messages = bounded.map((item) => channel.endsWith('read')
          ? { id: item.id, seq: item.seq, from: item.sender, kind: item.payload.kind, text: item.body, files: [], parentMessageId: item.parentMessageId, sentAt: item.createdAt }
          : item);
        return { messages, hasMore: channel.endsWith('messages') ? false : selected.length > messages.length, head: state.messages[id].length };
      }
      if (channel === 'conversations:replies') {
        const parent = state.messages[id].find((item) => item.id === payload.messageId);
        if (!parent) throw new Error('Message not found');
        const selected = state.messages[id].filter((item) => item.parentMessageId === parent.id && (payload.after === undefined || item.seq > payload.after));
        const replies = selected.slice(0, payload.limit ?? 40);
        return { parent, replies, hasMore: selected.length > replies.length };
      }
      throw new Error(`fixture does not implement channel ${channel}`);
    }
    if (channel === 'engine:listWorkspaceProjects') return [];
    if (channel === 'app:metadata') {
      // One transient failure, then healthy again: a version read must recover
      // inside the same long-lived server process.
      if (readFileOr(metadataFlakyFile, '') && metadataFailures === 0) {
        metadataFailures += 1;
        throw new Error('Playbot window is not available');
      }
      // A read that RESOLVES but carries no version string is the same bad
      // moment reached through the other branch, and must recover the same way.
      if (readFileOr(metadataVersionlessFile, '') && metadataVersionlessReads === 0) {
        metadataVersionlessReads += 1;
        return { name: 'Playbot' };
      }
      return { name: 'Playbot', version: readFileOr(versionFile, '0.95.0') };
    }
    if (channel === 'threads:getSnapshot') {
      const snapshot = snapshotFor(payload.threadId);
      const drop = readFileOr(path.join(process.env.FIXTURE_ROOT, 'snapshot-drop-key'), '');
      return projectedSnapshot(snapshot, drop);
    }
    if (channel === 'threads:respondToUserInput') {
      const store = loadSnapshots();
      const snapshot = store[payload.threadId] ?? emptySnapshot(payload.threadId);
      const index = (snapshot.userInputRequests ?? []).findIndex((request) => String(request.id) === String(payload.requestId));
      if (index < 0) throw new Error(`No pending user input request with id ${payload.requestId}`);
      snapshot.userInputRequests.splice(index, 1);
      snapshot.agentStatus = snapshot.userInputRequests.length > 0 ? 'pending_input' : 'working';
      store[payload.threadId] = snapshot;
      saveSnapshots(store);
      const afterDrop = readFileOr(afterDropFile, '');
      return projectedSnapshot(snapshot, afterDrop);
    }
    if (channel === 'threads:recallMessage') {
      const store = loadSnapshots();
      const snapshot = store[payload.threadId] ?? emptySnapshot(payload.threadId);
      const index = (snapshot.pendingMessages ?? []).findIndex((message) => message.id === payload.messageId);
      // The knob is read on BOTH outcomes: an unreadable projection has to be
      // reachable alongside not-recallable, not only alongside a recall.
      const afterDrop = readFileOr(afterDropFile, '');
      const projected = (value) => projectedSnapshot(value, afterDrop);
      if (index < 0) return { outcome: 'not-recallable', snapshot: projected(snapshot) };
      const [message] = snapshot.pendingMessages.splice(index, 1);
      store[payload.threadId] = snapshot;
      saveSnapshots(store);
      db.prepare('UPDATE workspace_threads SET pending_queue_json = ? WHERE id = ?')
        .run(JSON.stringify({ messages: snapshot.pendingMessages }), payload.threadId);
      return {
        outcome: 'recalled',
        message: { id: message.id, input: { text: message.text } },
        snapshot: projected(snapshot),
      };
    }
    if (/^(codex:)?mcpServers:(list|reload|upsert)$/.test(channel)) {
      // Playbot 0.145.0 serves only the unprefixed channels; earlier builds
      // serve only the codex:-prefixed ones.
      const current = readFileOr(mcpChannelsFile, '') === 'current';
      if (channel.startsWith('codex:') === current) throw new Error(`No handler registered for '${channel}'`);
      if (channel.endsWith(':reload')) fs.writeFileSync(mcpSchemaVersionFile, '0.10.0\n');
      return [{
        name: 'playbot_lanes',
        enabled: true,
        error: null,
        toolCount: 39,
        env: { PLAYBOT_LANES_SCHEMA_VERSION: readFileOr(mcpSchemaVersionFile, '0.10.0') },
      }];
    }
    if (channel === 'threads:launch') {
      if (mode !== 'modern' && mode !== 'mode' && mode !== 'unknown') throw new Error("No handler registered for 'threads:launch'");
      if (payload.destination?.kind === 'new-workspace' && Object.keys(payload.destination.workspace ?? {}).length === 0) {
        if (readFileOr(probeAcceptedFile, '')) return { thread: { id: 'thread-probe-accepted' } };
        if (mode === 'mode') throw new Error(JSON.stringify([
          { code: 'invalid_value', values: ['open', 'from', 'copy'], path: ['destination', 'workspace', 'mode'], message: 'Invalid option: expected one of "open"|"from"|"copy"' },
        ]));
        if (mode === 'modern') throw new Error('destination.workspace.strategy Invalid option: expected project');
        throw new Error('unexpected workspace validation shape');
      }
      return launchThread(db, payload);
    }
    if (channel === 'workspace:planNewChat') {
      if (mode !== 'current' && mode !== 'computer' && mode !== 'computer-unknown') throw new Error(`No handler registered for '${channel}'`);
      if (payload.action !== 'fork' || payload.includeLocalChanges !== false || payload.primary.source.kind !== 'branch') throw new Error('invalid new-chat intent');
      return { destination: { kind: 'new-workspace', workspace: { projectId: payload.projectId, mode: 'from' } } };
    }
    if (channel === 'threads:launchTask') {
      if (mode !== 'current' && mode !== 'current-unknown' && mode !== 'computer' && mode !== 'computer-unknown') throw new Error(`No handler registered for '${channel}'`);
      if (payload.destination?.kind === 'new-workspace' && Object.keys(payload.destination.workspace ?? {}).length === 0) {
        if (mode === 'current-unknown' || mode === 'computer-unknown') throw new Error('unexpected workspace validation shape');
        throw new Error(JSON.stringify([{ code: 'invalid_value', values: ['open', 'from', 'copy'], path: ['destination', 'workspace', 'mode'] }]));
      }
      const destination = payload.destination?.kind === 'new-chat'
        ? readFileOr(path.join(process.env.FIXTURE_ROOT, 'launch-task-returns-existing'), '')
          ? { kind: 'existing-workspace', workspaceId: 'ws-worker' }
          : { kind: 'new-workspace', workspace: { projectId: payload.destination.intent.projectId, mode: 'from', baseRef: payload.destination.intent.primary.source.branch } }
        : payload.destination;
      const result = launchThread(db, {
        activate: payload.activate,
        destination,
        thread: { title: payload.title, approvalMode: payload.approvalMode, planMode: payload.planMode,
          planningModel: payload.planningModel, planningReasoningLevel: payload.planningReasoningLevel,
          executionModel: payload.executionModel, executionReasoningLevel: payload.executionReasoningLevel,
          modeProfilesLinked: payload.modeProfilesLinked },
      });
      return { workspaceId: result.workspace.id, threadId: result.thread.id, url: 'playbot://thread' };
    }
    if (channel === 'workspace:renameBranch') {
      if (!current) throw new Error(`No handler registered for '${channel}'`);
      const roots = db.prepare('SELECT path FROM workspace_roots WHERE workspace_id = ?').all(payload.workspaceId);
      for (const root of roots) {
        const result = spawnSync('git', ['-C', root.path, 'checkout', '-B', payload.newBranch], { encoding: 'utf8' });
        if (result.status !== 0) throw new Error(result.stderr || result.stdout);
      }
      db.prepare('UPDATE workspace_roots SET branch = ? WHERE workspace_id = ?').run(payload.newBranch, payload.workspaceId);
      return {};
    }
    if (channel === 'workspace:update') {
      if (!current) throw new Error(`No handler registered for '${channel}'`);
      db.prepare('UPDATE workspaces SET name = ? WHERE id = ?').run(payload.changes.name, payload.id);
      return {};
    }
    if (channel === 'git-actions:launch') {
      if (payload.action !== 'fix-checks' || payload.activate !== false) throw new Error('unexpected quick action');
      const id = 'chat-fix-action';
      db.prepare(`INSERT INTO workspace_threads (id,workspace_id,title,position,is_active,session_id,approval_mode,plan_mode,ephemeral,draft_input,pending_queue_json,agent_status,has_unread,last_user_activity_at,created_at,updated_at,archived,execution_model,execution_reasoning_level) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`)
        .run(id,payload.workspaceId,`Fix failing CI checks for pull request #${payload.pullRequestNumber}, verify the fix, commit it, and push the branch`,0,0,null,'full-access',0,1,'',null,'working',0,'','','',0,'gpt-6.2-sol','medium');
      return { threadId: id };
    }
    if (channel === 'workspace:create') {
      if (mode !== 'legacy') throw new Error("No handler registered for 'workspace:create'");
      return createWorkspaceRows(db, payload);
    }
    if (channel === 'workspace:delete') {
      if (!payload || Object.keys(payload).sort().join(',') !== 'preserveWorktrees,workspaceId') {
        throw new Error('workspace:delete payload keys are not exact');
      }
      if (payload.preserveWorktrees !== false) throw new Error('fixture requires preserveWorktrees=false');
      const workspace = db.prepare('SELECT id, kind FROM workspaces WHERE id = ?').get(payload.workspaceId);
      if (!workspace) throw new Error(`Workspace not found: ${payload.workspaceId}`);
      if (workspace.kind === 'local') throw new Error('Cannot delete the Local workspace');
      if (readFileOr(workspaceDeleteSucceedsWithoutRemovalFile, '')) return null;
      const roots = db.prepare(`
        SELECT wr.project_root_id, wr.path, wr.branch, r.path AS repository_path FROM workspace_roots wr
        JOIN project_roots pr ON pr.id = wr.project_root_id
        JOIN repositories r ON r.id = pr.repository_id
        WHERE wr.workspace_id = ?
        ORDER BY pr.position
      `).all(payload.workspaceId);
      const rootRowFailAfter = Number(readFileOr(workspaceDeleteRootRowFailAfterFile, '0'));
      if (rootRowFailAfter > 0) {
        const removeRootRow = db.prepare(`
          DELETE FROM workspace_roots
          WHERE workspace_id = ? AND project_root_id = ? AND path = ? AND branch = ?
        `);
        for (const root of roots.slice(0, rootRowFailAfter)) {
          removeRootRow.run(payload.workspaceId, root.project_root_id, root.path, root.branch);
        }
        throw new Error(`fixture rejected after removing ${Math.min(rootRowFailAfter, roots.length)} root row(s)`);
      }
      const failAfter = Number(readFileOr(workspaceDeleteFailAfterFile, '0'));
      let removedCount = 0;
      for (const root of roots) {
        if (failAfter > 0 && removedCount >= failAfter) throw new Error(`fixture rejected after removing ${removedCount} root(s)`);
        const removed = spawnSync('git', ['-C', root.repository_path, 'worktree', 'remove', '--force', root.path], { encoding: 'utf8' });
        if (removed.status !== 0) {
          // Playbot logs and skips a root its Git lookup cannot find, such as an
          // orphaned directory whose worktree metadata is gone, after pruning.
          spawnSync('git', ['-C', root.repository_path, 'worktree', 'prune'], { encoding: 'utf8' });
          const listed = spawnSync('git', ['-C', root.repository_path, 'worktree', 'list', '--porcelain', '-z'], { encoding: 'utf8' });
          const registered = String(listed.stdout).split('\0').some((field) => field === `worktree ${root.path}`);
          if (registered) throw new Error((removed.stderr || removed.stdout || 'git worktree remove failed').trim());
        }
        removedCount += 1;
      }
      db.prepare('DELETE FROM workspace_threads WHERE workspace_id = ?').run(payload.workspaceId);
      db.prepare('DELETE FROM workspace_roots WHERE workspace_id = ?').run(payload.workspaceId);
      db.prepare('DELETE FROM workspaces WHERE id = ?').run(payload.workspaceId);
      return null;
    }
    if (channel === 'threads:openThread') {
      if (mode !== 'legacy') throw new Error("No handler registered for 'threads:openThread'");
      const now = new Date().toISOString();
      db.prepare(`INSERT INTO workspace_threads (
        id, workspace_id, title, position, is_active, session_id, approval_mode,
        plan_mode, ephemeral, draft_input, pending_queue_json, agent_status,
        has_unread, last_user_activity_at, created_at, updated_at, archived
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
        .run(payload.id, payload.workspaceId, payload.title, 0, 1, null, payload.approvalMode, payload.planMode ? 1 : 0, 0, '', null, 'ready', 0, now, now, now, 0);
      return null;
    }
    if (channel === 'threads:archiveThread') {
      if (current) throw new Error("No handler registered for 'threads:archiveThread'");
      const changed = db.prepare('UPDATE workspace_threads SET archived = 1 WHERE id = ?').run(payload.threadId);
      if (Number(changed.changes) !== 1) throw new Error(`Thread not found: ${payload.threadId}`);
      return null;
    }
    if (channel === 'threads:archive') {
      if (!current) throw new Error("No handler registered for 'threads:archive'");
      if (Object.keys(payload).join(',') !== 'threadId') throw new Error('archive payload has unexpected keys');
      const changed = db.prepare('UPDATE workspace_threads SET archived = 1 WHERE id = ?').run(payload.threadId);
      if (Number(changed.changes) !== 1) throw new Error(`Thread not found: ${payload.threadId}`);
      return { threadId: payload.threadId };
    }
    if (channel === 'threads:steerMessage') {
      const store = loadSnapshots();
      const snapshot = store[payload.threadId] ?? emptySnapshot(payload.threadId);
      const message = (snapshot.pendingMessages ?? []).find((candidate) => candidate.id === payload.messageId);
      if (snapshot.phase?.kind === 'prompting' && snapshot.phase.turnId && message && message.steering !== true) {
        message.steering = true;
      }
      store[payload.threadId] = snapshot;
      saveSnapshots(store);
      if (readFileOr(refreshFailureFile, '') === 'steer') {
        db.prepare('UPDATE workspace_threads SET archived = 1 WHERE id = ?').run(payload.threadId);
      }
      const responseMode = readFileOr(steerResponseFile, '');
      if (responseMode === 'omit') {
        return projectedSnapshot({
          ...snapshot,
          pendingMessages: snapshot.pendingMessages.filter((candidate) => candidate.id !== payload.messageId),
          outboundMessages: snapshot.outboundMessages.filter((candidate) => candidate.id !== payload.messageId),
        });
      }
      if (responseMode === 'substitute') {
        return projectedSnapshot({
          ...snapshot,
          pendingMessages: snapshot.pendingMessages.map((candidate) => candidate.id === payload.messageId
            ? { ...candidate, id: `substitute-${payload.messageId}` }
            : candidate),
          outboundMessages: snapshot.outboundMessages.map((candidate) => candidate.id === payload.messageId
            ? { ...candidate, id: `substitute-${payload.messageId}` }
            : candidate),
        });
      }
      return current ? null : projectedSnapshot(snapshot);
    }
    if (channel === 'threads:send' || channel === 'threads:sendMessage') {
      if (current && channel === 'threads:send') {
        // Playbot from mid-December 2026 words a missing channel differently.
        if (readFileOr(path.join(process.env.FIXTURE_ROOT, 'ipc-unknown-wording'), '')) throw new Error("Error invoking remote method 'threads:send': Error: Unknown IPC channel: threads:send");
        throw new Error("No handler registered for 'threads:send'");
      }
      if (!current && channel === 'threads:sendMessage') throw new Error("No handler registered for 'threads:sendMessage'");
      // A legacy Playbot returns nothing here, which is what leaves delivery
      // unconfirmed; a modern one returns the thread snapshot and holds the
      // message whenever the chat is parked on a card or already has a queue.
      if (mode !== 'modern' && !current) return null;
      if (readFileOr(sendNonObjectFile, '')) return 'accepted';
      const store = loadSnapshots();
      const snapshot = store[payload.threadId] ?? emptySnapshot(payload.threadId);
      sendCounter += 1;
      const priorCompletesAt = readFileOr(sendPriorCompletesFile, '');
      if (priorCompletesAt) {
        db.prepare('UPDATE workspace_threads SET agent_status = ?, updated_at = ? WHERE id = ?')
          .run('ready', priorCompletesAt, payload.threadId);
      }
      if (!readFileOr(reconcileFile, '')) {
        const workerStatus = db.prepare('SELECT agent_status FROM workspace_threads WHERE id = ?').get(payload.threadId)?.agent_status;
        const held = (readFileOr(sendHoldsWorkingFile, '') && workerStatus === 'working')
          || (snapshot.userInputRequests ?? []).length > 0
          || (snapshot.pendingMessages ?? []).length > 0;
        // Playbot's queued projection carries no createdAtMs; its outbound one does.
        if (readFileOr(sendFailsFile, '')) {
          snapshot.outboundMessages.push({ id: `msg-sent-${sendCounter}`, text: payload.text, status: 'failed', reason: 'Message not sent', createdAtMs: 1000 + sendCounter });
        } else if (held) snapshot.pendingMessages.push(payload.text === 'Idless force'
          ? { text: payload.text }
          : { id: `msg-sent-${sendCounter}`, text: payload.text });
        else snapshot.outboundMessages.push({ id: `msg-sent-${sendCounter}`, text: payload.text, status: 'sending', createdAtMs: 1000 + sendCounter });
      }
      store[payload.threadId] = snapshot;
      saveSnapshots(store);
      const acceptedAt = readFileOr(sendAcceptedFile, new Date(Date.parse('2026-08-25T08:00:00.000Z') + sendCounter * 1000).toISOString());
      db.prepare('UPDATE workspace_threads SET pending_queue_json = ?, last_user_activity_at = ?, updated_at = ? WHERE id = ?')
        .run(JSON.stringify({ messages: snapshot.pendingMessages }), acceptedAt, acceptedAt, payload.threadId);
      if (readFileOr(refreshFailureFile, '') === 'send') {
        db.prepare('UPDATE workspace_threads SET archived = 1 WHERE id = ?').run(payload.threadId);
      }
      const completesAt = readFileOr(sendCompletesFile, '');
      if (completesAt) {
        db.prepare('UPDATE workspace_threads SET agent_status = ?, updated_at = ? WHERE id = ?')
          .run('ready', completesAt, payload.threadId);
      }
      const sendDrop = readFileOr(sendDropFile, '');
      return current ? { workspaceId: 'ws-worker', threadId: payload.threadId, url: 'playbot://thread' } : projectedSnapshot(snapshot, sendDrop);
    }
    throw new Error(`fixture does not implement channel ${channel}`);
  } finally {
    db.close();
  }
}

function encodeFrame(text) {
  const payload = Buffer.from(text, 'utf8');
  let header;
  if (payload.length < 126) {
    header = Buffer.from([0x81, payload.length]);
  } else if (payload.length < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 126;
    header.writeUInt16BE(payload.length, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x81;
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(payload.length), 2);
  }
  return Buffer.concat([header, payload]);
}

function drainFrames(state, onMessage, onClose) {
  for (;;) {
    const buf = state.buf;
    if (buf.length < 2) return;
    const opcode = buf[0] & 0x0f;
    const masked = (buf[1] & 0x80) !== 0;
    let length = buf[1] & 0x7f;
    let offset = 2;
    if (length === 126) {
      if (buf.length < 4) return;
      length = buf.readUInt16BE(2);
      offset = 4;
    } else if (length === 127) {
      if (buf.length < 10) return;
      length = Number(buf.readBigUInt64BE(2));
      offset = 10;
    }
    const maskLength = masked ? 4 : 0;
    if (buf.length < offset + maskLength + length) return;
    const mask = masked ? buf.subarray(offset, offset + 4) : null;
    const payload = Buffer.from(buf.subarray(offset + maskLength, offset + maskLength + length));
    if (mask) for (let i = 0; i < payload.length; i += 1) payload[i] ^= mask[i % 4];
    state.buf = buf.subarray(offset + maskLength + length);
    if (opcode === 1) onMessage(payload.toString('utf8'));
    if (opcode === 8) return onClose();
  }
}

async function handleCdp(message) {
  if (message.method !== 'Runtime.evaluate') return { id: message.id, result: {} };
  try {
    const sandbox = { window: { electronAPI: { invoke: electronInvoke } } };
    const value = await vm.runInNewContext(`(async () => (${message.params.expression}))()`, sandbox);
    return { id: message.id, result: { result: { value } } };
  } catch (error) {
    const text = error instanceof Error ? error.message : String(error);
    // Playbot 0.163 throws in the renderer, so CDP carries a stack description.
    if (currentMode() === 'computer-stack') {
      return { id: message.id, result: { exceptionDetails: { text: `Uncaught (in promise) Error: ${text}`, exception: { description: `Error: ${text}\n    at Object.invoke (fake-renderer.js:1:1)` } } } };
    }
    return { id: message.id, result: { exceptionDetails: { text } } };
  }
}

const server = http.createServer((req, res) => {
  if (req.url === '/json') {
    res.setHeader('content-type', 'application/json');
    res.end(JSON.stringify([{ type: 'page', webSocketDebuggerUrl: `ws://127.0.0.1:${server.address().port}/page` }]));
    return;
  }
  res.statusCode = 404;
  res.end();
});
server.on('upgrade', (req, socket) => {
  const accept = crypto.createHash('sha1')
    .update(`${req.headers['sec-websocket-key']}258EAFA5-E914-47DA-95CA-C5AB0DC85B11`)
    .digest('base64');
  socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
  const state = { buf: Buffer.alloc(0) };
  socket.on('data', (chunk) => {
    state.buf = Buffer.concat([state.buf, chunk]);
    drainFrames(state, async (text) => {
      const response = await handleCdp(JSON.parse(text));
      socket.write(encodeFrame(JSON.stringify(response)));
    }, () => {
      socket.write(Buffer.from([0x88, 0x00]));
      socket.end();
    });
  });
  socket.on('error', () => {});
});
server.listen(0, '127.0.0.1', () => {
  fs.writeFileSync(path.join(desktop, 'DevToolsActivePort'), `${server.address().port}\n`);
});
NODE

node --no-warnings "$FIXTURE_ROOT/fake-cdp.mjs" &
FAKE_CDP_PID=$!
PID_REUSE_PROCESS=
trap 'kill "$FAKE_CDP_PID" 2>/dev/null; [ -z "$PID_REUSE_PROCESS" ] || kill "$PID_REUSE_PROCESS" 2>/dev/null; fm_test_cleanup' EXIT
for _ in $(seq 1 50); do
  [ -f "$PLAYBOT_DESKTOP_DIR/DevToolsActivePort" ] && break
  sleep 0.1
done
[ -f "$PLAYBOT_DESKTOP_DIR/DevToolsActivePort" ] || fail "fake Playbot DevTools endpoint did not start"

# The channel commands run through the same public CLI/MCP path as Playbot
# callers, against the fixture's stateful IPC rather than source inspection.
channel_list=$(node --no-warnings "$SCRIPT" call list_channels '{"project":"project-worker"}') || fail "list_channels failed"
CHANNEL_LIST="$channel_list" node --no-warnings -e 'const x=JSON.parse(process.env.CHANNEL_LIST).structuredContent;if(x.sourceCount!==1||x.channels.length!==1||x.channels[0].boundToProject)process.exit(1)' || fail "channel list source count or binding was wrong"
channel_create=$(node --no-warnings "$SCRIPT" call create_channel '{"project":"project-worker","name":"fixture-channel"}') || fail "create_channel failed"
channel_id=$(CHANNEL_CREATE="$channel_create" node --no-warnings -e 'const x=JSON.parse(process.env.CHANNEL_CREATE).structuredContent;if(x.beforeCount!==1||x.afterCount!==2||x.delivery.state!=="confirmed")process.exit(1);console.log(x.channel.id)') || fail "channel create readback failed"
channel_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID})')
channel_members=$(node --no-warnings "$SCRIPT" call list_channel_members "$channel_args") || fail "list_channel_members failed"
CHANNEL_MEMBERS="$channel_members" node --no-warnings -e 'const x=JSON.parse(process.env.CHANNEL_MEMBERS).structuredContent;if(x.sourceCount!==1||x.participants.length!==1||x.availableSourceCounts.people!==2||x.availableSourceCounts.agents!==1||x.available.people.length!==2||x.available.agents.length!==1)process.exit(1)' || fail "channel member or available roster source count was wrong"
add_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,type:"agent",id:"33333333-3333-4333-8333-333333333333"})')
add_result=$(node --no-warnings "$SCRIPT" call add_channel_member "$add_args") || fail "add_channel_member failed"
ADD_RESULT="$add_result" node --no-warnings -e 'const x=JSON.parse(process.env.ADD_RESULT).structuredContent;if(!x.added||x.delivery.state!=="confirmed")process.exit(1)' || fail "agent addition was not confirmed"
post_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"Fixture root post",links:["https://example.com/result"],clientMessageId:"fixture-root"})')
post_result=$(node --no-warnings "$SCRIPT" call post_channel_message "$post_args") || fail "post_channel_message failed"
post_id=$(POST_RESULT="$post_result" node --no-warnings -e 'const x=JSON.parse(process.env.POST_RESULT).structuredContent;if(x.delivery.state!=="confirmed")process.exit(1);console.log(x.messageId)') || fail "root post delivery was not confirmed"
reply_args=$(CHANNEL_ID="$channel_id" POST_ID="$post_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"Fixture reply",parentMessageId:process.env.POST_ID,clientMessageId:"fixture-reply"})')
reply_result=$(node --no-warnings "$SCRIPT" call post_channel_message "$reply_args") || fail "thread reply failed"
REPLY_RESULT="$reply_result" node --no-warnings -e 'const x=JSON.parse(process.env.REPLY_RESULT).structuredContent;if(x.delivery.state!=="confirmed")process.exit(1)' || fail "thread reply delivery was not confirmed"
replies_args=$(CHANNEL_ID="$channel_id" POST_ID="$post_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,messageId:process.env.POST_ID})')
replies_result=$(node --no-warnings "$SCRIPT" call read_channel_replies "$replies_args") || fail "read_channel_replies failed"
REPLIES_RESULT="$replies_result" node --no-warnings -e 'const x=JSON.parse(process.env.REPLIES_RESULT).structuredContent;if(x.sourceCount!==1||x.replies.length!==1)process.exit(1)' || fail "reply source count was wrong"
read_result=$(node --no-warnings "$SCRIPT" call read_channel "$channel_args") || fail "read_channel failed"
READ_RESULT="$read_result" node --no-warnings -e 'const x=JSON.parse(process.env.READ_RESULT).structuredContent;if(x.sourceCount!==1||x.messages.length!==1||x.taskCards.length!==0)process.exit(1)' || fail "channel read source count was wrong"
CHANNEL_ID="$channel_id" FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not stage a fixture task card"
const fs=require('node:fs');const path=require('node:path');const file=path.join(process.env.FIXTURE_ROOT,'channel-state.json');const state=JSON.parse(fs.readFileSync(file,'utf8'));const rows=state.messages[process.env.CHANNEL_ID];rows.push({id:'55555555-5555-4555-8555-555555555555',seq:rows.length+1,conversationId:process.env.CHANNEL_ID,sender:{type:'agent',id:'33333333-3333-4333-8333-333333333333'},clientMessageId:'fixture-task',body:'Task card',mentions:[],payload:{kind:'task'},parentMessageId:null,alsoInChannel:false,createdAt:new Date().toISOString()});fs.writeFileSync(file,JSON.stringify(state));
NODE
task_read=$(node --no-warnings "$SCRIPT" call read_channel "$channel_args") || fail "task card channel read failed"
TASK_READ="$task_read" node --no-warnings -e 'const x=JSON.parse(process.env.TASK_READ).structuredContent;if(x.sourceCount!==2||x.taskCards.length!==1||x.taskCards[0].kind!=="task")process.exit(1)' || fail "exposed task card was not returned"
bad_secret_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"password=do-not-post"})')
node --no-warnings "$SCRIPT" call post_channel_message "$bad_secret_args" >/dev/null 2>&1 && fail "obvious secret was posted"
bad_link_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"Link probe",links:["https://user:password@example.com/result"]})')
node --no-warnings "$SCRIPT" call post_channel_message "$bad_link_args" >/dev/null 2>&1 && fail "URL credentials were posted"
bad_token_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"Link probe",links:["https://example.com/result?token=do-not-post"]})')
node --no-warnings "$SCRIPT" call post_channel_message "$bad_token_args" >/dev/null 2>&1 && fail "token query parameter was posted"
touch "$FIXTURE_ROOT/channel-bad"
node --no-warnings "$SCRIPT" call list_channels '{"project":"project-worker"}' >/dev/null 2>&1 && fail "known-bad channel list was accepted"
rm "$FIXTURE_ROOT/channel-bad"
pass "fm-playbot-lanes: channel tools validate source counts, replies, members, secret guard, and a known-bad IPC fixture"

mkdir -p "$PLAYBOT_LANES_CONTROLLER_ROOT/state"
watch_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,taskId:"fixture-channel-watch",ownerId:"22222222-2222-4222-8222-222222222222",firstmateAgentId:"33333333-3333-4333-8333-333333333333"})')
node --no-warnings "$SCRIPT" call arm_channel_watch "$watch_args" >/dev/null || fail "arm_channel_watch failed"
watch_quiet=$(node --no-warnings "$SCRIPT" channel-poll --state "$PLAYBOT_LANES_CONTROLLER_ROOT/state" --task fixture-channel-watch) || fail "initial channel poll failed"
[ -z "$watch_quiet" ] || fail "initial channel poll was not quiet"
mention_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"@Firstmate please inspect",mentions:[{type:"agent",id:"33333333-3333-4333-8333-333333333333"}],clientMessageId:"fixture-mention"})')
node --no-warnings "$SCRIPT" call post_channel_message "$mention_args" >/dev/null || fail "fixture mention failed"
watch_wake=$(node --no-warnings "$SCRIPT" channel-poll --state "$PLAYBOT_LANES_CONTROLLER_ROOT/state" --task fixture-channel-watch) || fail "addressed channel poll failed"
case "$watch_wake" in *"unacknowledged addressed post"*) ;; *) fail "channel mention did not wake" ;; esac
watch_list_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,taskId:"fixture-channel-watch"})')
watch_list=$(node --no-warnings "$SCRIPT" call list_channel_watch "$watch_list_args") || fail "list_channel_watch failed"
WATCH_LIST="$watch_list" node --no-warnings -e 'const x=JSON.parse(process.env.WATCH_LIST).structuredContent;if(x.sourceCount!==1||x.pending.length!==1||!x.pending[0].id||x.pending[0].parentMessageId!==null)process.exit(1)' || fail "channel watch pending identity was unreadable"
watch_repeat=$(node --no-warnings "$SCRIPT" channel-poll --state "$PLAYBOT_LANES_CONTROLLER_ROOT/state" --task fixture-channel-watch) || fail "repeated channel poll failed"
[ "$watch_repeat" = "$watch_wake" ] || fail "unacknowledged mention was not durable"
mention_seq=$(CHANNEL_ID="$channel_id" node --no-warnings "$SCRIPT" call read_channel "$channel_args" | node --no-warnings -e 'let s="";process.stdin.on("data",x=>s+=x).on("end",()=>{const x=JSON.parse(s).structuredContent;console.log(x.messages.at(-1).seq)})')
ack_args=$(CHANNEL_ID="$channel_id" SEQ="$mention_seq" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,taskId:"fixture-channel-watch",through:Number(process.env.SEQ)})')
node --no-warnings "$SCRIPT" call ack_channel_watch "$ack_args" >/dev/null || fail "ack_channel_watch failed"
watch_after=$(node --no-warnings "$SCRIPT" channel-poll --state "$PLAYBOT_LANES_CONTROLLER_ROOT/state" --task fixture-channel-watch) || fail "post-ack channel poll failed"
[ -z "$watch_after" ] || fail "acknowledged mention kept waking"
pass "fm-playbot-lanes: registered channel watch wakes until the addressed post is acknowledged"

all_watch_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,taskId:"fixture-all-watch",ownerId:"22222222-2222-4222-8222-222222222222"})')
all_watch=$(node --no-warnings "$SCRIPT" call arm_channel_watch "$all_watch_args") || fail "external Firstmate channel watch failed"
ALL_WATCH="$all_watch" node --no-warnings -e 'const x=JSON.parse(process.env.ALL_WATCH).structuredContent;if(x.mode!=="all-activity")process.exit(1)' || fail "external Firstmate watch did not cover all activity"
unmentioned_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"Unmentioned request for external Firstmate",clientMessageId:"fixture-unmentioned"})')
node --no-warnings "$SCRIPT" call post_channel_message "$unmentioned_args" >/dev/null || fail "unmentioned fixture post failed"
unmentioned_reply_args=$(CHANNEL_ID="$channel_id" POST_ID="$post_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,body:"Unmentioned reply for external Firstmate",parentMessageId:process.env.POST_ID,clientMessageId:"fixture-unmentioned-reply"})')
node --no-warnings "$SCRIPT" call post_channel_message "$unmentioned_reply_args" >/dev/null || fail "unmentioned fixture reply failed"
all_wake=$(node --no-warnings "$SCRIPT" channel-poll --state "$PLAYBOT_LANES_CONTROLLER_ROOT/state" --task fixture-all-watch) || fail "external Firstmate channel poll failed"
case "$all_wake" in *"unacknowledged new post"*) ;; *) fail "external Firstmate missed unmentioned channel activity" ;; esac
all_list_args=$(CHANNEL_ID="$channel_id" node --no-warnings -p 'JSON.stringify({project:"project-worker",channel:process.env.CHANNEL_ID,taskId:"fixture-all-watch"})')
all_list=$(node --no-warnings "$SCRIPT" call list_channel_watch "$all_list_args") || fail "external Firstmate watch list failed"
ALL_LIST="$all_list" POST_ID="$post_id" node --no-warnings -e 'const x=JSON.parse(process.env.ALL_LIST).structuredContent;if(x.sourceCount!==2||x.pending.length!==2||!x.pending.some(p=>p.parentMessageId===process.env.POST_ID))process.exit(1)' || fail "channel watch skipped a reply behind the live head"
pass "fm-playbot-lanes: external Firstmate watch catches unstructured channel requests"

INSTALLATION="$PLAYBOT_LANES_STATE_DIR/installation.json" node --no-warnings <<'NODE' || fail "could not stage the stale loaded MCP identity"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.INSTALLATION, 'utf8'));
value.buildIdentity = 'sha256:stale-loaded-source';
value.reloadSucceeded = true;
fs.writeFileSync(process.env.INSTALLATION, `${JSON.stringify(value, null, 2)}\n`);
NODE
setup_out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" node --no-warnings "$SCRIPT" setup)
OUT="$setup_out" node --no-warnings <<'NODE' || fail "setup accepted a stale loaded MCP identity with the current tool count"
const value = JSON.parse(process.env.OUT);
if (value.ready !== true || value.changed !== true) process.exit(1);
if (value.checks.renderer !== true || value.checks.controllerPresent !== false) process.exit(1);
if (!value.checks.hooks.ready || value.checks.toolCount !== 39) process.exit(1);
if (value.checks.configuredSchemaVersion !== '0.10.0') process.exit(1);
if (value.checks.schemaVersion !== '0.10.0' || value.checks.expectedSchemaVersion !== '0.10.0') process.exit(1);
if (!value.checks.buildIdentityMatches || value.installation?.reloadSucceeded !== true) process.exit(1);
NODE
setup_out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" node --no-warnings "$SCRIPT" setup)
OUT="$setup_out" node --no-warnings <<'NODE' || fail "setup reloaded an MCP whose build identity was already current"
const value = JSON.parse(process.env.OUT);
if (value.ready !== true || value.changed !== false) process.exit(1);
if (!value.checks.buildIdentityMatches || value.checks.toolCount !== 39) process.exit(1);
NODE
pass "fm-playbot-lanes: setup reloads a stale MCP identity without requiring a controller project"

printf '0.3.0\n' > "$FIXTURE_ROOT/mcp-schema-version"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
setup_out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" node --no-warnings "$SCRIPT" setup)
OUT="$setup_out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "setup accepted a stale MCP schema without using Playbot's supported reload"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const mcpCalls = calls.filter(call => call.channel.startsWith('codex:mcpServers:'));
if (value.ready !== true || value.changed !== true) process.exit(1);
if (value.checks.configuredSchemaVersion !== '0.10.0') process.exit(1);
if (value.checks.schemaVersion !== '0.10.0' || value.checks.expectedSchemaVersion !== '0.10.0') process.exit(1);
if (!value.installation.reload.startsWith('reloaded ')) process.exit(1);
if (mcpCalls.filter(call => call.channel === 'codex:mcpServers:reload').length !== 1) process.exit(1);
if (mcpCalls.some(call => !['codex:mcpServers:list', 'codex:mcpServers:upsert', 'codex:mcpServers:reload'].includes(call.channel))) process.exit(1);
if (mcpCalls.filter(call => call.channel === 'codex:mcpServers:upsert').length !== 1) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
setup_out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" node --no-warnings "$SCRIPT" setup)
OUT="$setup_out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "setup reloaded an already-current MCP schema"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (value.ready !== true || value.changed !== false) process.exit(1);
if (calls.some(call => call.channel === 'codex:mcpServers:reload')) process.exit(1);
NODE
pass "fm-playbot-lanes: setup reloads stale MCP schemas exactly once"

printf 'current\n' > "$FIXTURE_ROOT/mcp-channels"
printf '0.3.0\n' > "$FIXTURE_ROOT/mcp-schema-version"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
setup_out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" node --no-warnings "$SCRIPT" setup)
OUT="$setup_out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "setup did not reload through the unprefixed mcpServers channels of a current Playbot"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const mcpCalls = calls.map(call => call.channel).filter(channel => /mcpServers:/.test(channel));
if (value.ready !== true || value.changed !== true) process.exit(1);
if (value.checks.renderer !== true || value.checks.mcpEnabled !== true || value.checks.toolCount !== value.checks.expectedToolCount) process.exit(1);
if (value.installation.reloadSucceeded !== true || !value.installation.reload.startsWith('reloaded ')) process.exit(1);
if (value.diagnostics.mcpServerChannels !== 'mcpServers') process.exit(1);
if (mcpCalls.some(channel => channel.startsWith('codex:'))) process.exit(1);
if (mcpCalls.filter(channel => channel === 'mcpServers:reload').length !== 1) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/mcp-channels"
out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" node --no-warnings <<'NODE' || fail "doctor did not fall back to the legacy codex:mcpServers channels"
const value = JSON.parse(process.env.OUT);
if (value.mcpServerChannels !== 'codex:mcpServers' || value.mcpServer?.toolCount !== 39) process.exit(1);
NODE
pass "fm-playbot-lanes: setup reloads through current unprefixed MCP channels and falls back to legacy ones"

worker_json=$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$worker_path")

out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" node --no-warnings <<'NODE' || fail "doctor did not detect the modern threads:launch chat-creation API"
const value = JSON.parse(process.env.OUT);
if (value.chatCreation !== 'launch') process.exit(1);
NODE
pass "fm-playbot-lanes: doctor detects the 0.94.0 threads:launch API from the safe capability probe"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"name\":\"iso\",\"baseBranch\":\"develop\",\"branch\":\"fm-branch-1\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "create_workspace did not launch with the exact new-workspace payload and archive its setup chat"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:archiveThread') process.exit(1);
if (calls[0].payload.destination.kind !== 'new-workspace' || Object.keys(calls[0].payload.destination.workspace).length !== 0) process.exit(1);
const payload = calls[1].payload;
if (payload.activate !== false || payload.destination.kind !== 'new-workspace') process.exit(1);
const spec = payload.destination.workspace;
if (Object.keys(spec).sort().join(',') !== 'baseBranch,branch,name,projectId,strategy') process.exit(1);
if (spec.strategy !== 'project' || spec.projectId !== 'project-worker') process.exit(1);
if (spec.name !== 'iso' || spec.baseBranch !== 'develop' || spec.branch !== 'fm-branch-1') process.exit(1);
if (payload.thread.title !== 'Firstmate workspace setup' || payload.thread.approvalMode !== 'default' || payload.thread.planMode !== false) process.exit(1);
if (calls[2].payload.threadId !== 'thread-created-1') process.exit(1);
const workspace = JSON.parse(process.env.OUT).result.structuredContent.workspace;
if (workspace.id !== 'ws-created-1' || workspace.name !== 'iso' || workspace.kind !== 'worktree') process.exit(1);
if (workspace.roots.length !== 1 || workspace.roots[0].branch !== 'fm-branch-1' || !workspace.roots[0].path) process.exit(1);
NODE
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "create_workspace left its setup chat unarchived"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
const row = db.prepare('SELECT archived FROM workspace_threads WHERE id = ?').get('thread-created-1');
db.close();
if (!row || row.archived !== 1) process.exit(1);
NODE
pass "fm-playbot-lanes: create_workspace launches the 0.94.0 new-workspace payload and archives its setup chat"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"name\":\"  \"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "create_workspace did not omit empty optional fields from the strict payload"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const spec = calls[1].payload.destination.workspace;
if (Object.keys(spec).sort().join(',') !== 'projectId,strategy') process.exit(1);
const workspace = JSON.parse(process.env.OUT).result.structuredContent.workspace;
if (workspace.id !== 'ws-created-2' || workspace.roots[0].branch !== 'generated-2') process.exit(1);
NODE
pass "fm-playbot-lanes: create_workspace omits blank optional fields so Playbot's strict schema accepts the payload"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Unknown model\",\"model\":\"gpt-does-not-exist\",\"reasoningEffort\":\"xhigh\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "create_chat did not reject a model missing from Playbot's catalog"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes("Unknown Playbot model 'gpt-does-not-exist'")) process.exit(1);
if (!value.error.message.includes('gpt-5.6-sol, gpt-6-astra')) process.exit(1);
if (value.error.message.includes('codex-auto-review')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "create_chat reached Playbot before rejecting an unknown model"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Hidden model\",\"model\":\"codex-auto-review\",\"reasoningEffort\":\"medium\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "create_chat did not reject a model Playbot's picker hides"
const value = JSON.parse(process.env.OUT);
if (value.result) process.exit(1);
if (!value.error?.message.includes("Playbot model 'codex-auto-review' is hidden from Playbot's model picker")) process.exit(1);
if (!value.error.message.includes('gpt-5.6-sol, gpt-6-astra') || value.error.message.includes('codex-auto-review, ')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "create_chat reached Playbot before rejecting a hidden model"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Unsupported effort\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"ultra\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "create_chat did not reject an unsupported reasoning level"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes("Unsupported reasoningEffort 'ultra' for Playbot model 'gpt-6-astra'")) process.exit(1);
if (!value.error.message.includes('low, medium, xhigh')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "create_chat reached Playbot before rejecting an unsupported reasoning level"
pass "fm-playbot-lanes: worker model and reasoning validation uses Playbot's catalog before launch"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Direct chat\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "create_chat did not launch into the existing workspace without activating it"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch') process.exit(1);
const payload = calls[1].payload;
if (payload.destination.kind !== 'existing-workspace' || payload.destination.workspaceId !== 'ws-worker') process.exit(1);
if (payload.thread.title !== 'Direct chat' || payload.thread.approvalMode !== 'full-access' || payload.thread.planMode !== false) process.exit(1);
if (Object.keys(payload.thread).sort().join(',') !== 'approvalMode,planMode,title') process.exit(1);
if (payload.activate !== false) process.exit(1);
const thread = JSON.parse(process.env.OUT).result.structuredContent.thread;
if (thread.id !== 'thread-created-3' || thread.workspaceId !== 'ws-worker' || thread.title !== 'Direct chat') process.exit(1);
if (thread.model !== null || thread.reasoningEffort !== null) process.exit(1);
NODE
pass "fm-playbot-lanes: create_chat without a worker profile preserves the default launch payload"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
# Dispatch must refuse an ordinary brief before creating or sending anything.
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"chat-worker\",\"message\":\"Execution contract: workspace=crewmate\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch accepted an ordinary crewmate brief"
const error = JSON.parse(process.env.OUT).error;
if (!error?.message.includes('workspace mismatch')) process.exit(1);
NODE
[ ! -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "workspace mismatch reached Playbot IPC"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
printf 'yes\n' > "$FIXTURE_ROOT/ignore-requested-branch"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"baseBranch\":\"develop\",\"branch\":\"fm-branch-3\"},\"title\":\"Isolated task\",\"message\":\"Do the isolated work\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "dispatch did not create the workspace and worker chat in one launch: $out"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:send') process.exit(1);
const payload = calls[1].payload;
if (payload.destination.kind !== 'new-workspace' || payload.activate !== false) process.exit(1);
if (payload.destination.workspace.baseBranch !== 'develop' || payload.destination.workspace.branch !== 'fm-branch-3') process.exit(1);
if (payload.thread.title !== 'Isolated task') process.exit(1);
if (payload.thread.planningModel !== 'gpt-6-astra' || payload.thread.executionModel !== 'gpt-6-astra') process.exit(1);
if (payload.thread.planningReasoningLevel !== 'xhigh' || payload.thread.executionReasoningLevel !== 'xhigh') process.exit(1);
if (payload.thread.modeProfilesLinked !== true) process.exit(1);
if (calls[2].payload.threadId !== 'thread-created-4' || calls[2].payload.text !== 'Do the isolated work') process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.workspace.roots[0].branch !== 'generated-3') process.exit(1);
if (value.thread.workspaceId !== 'ws-created-3' || value.lane.worker.workspaceId !== 'ws-created-3') process.exit(1);
if (value.thread.model !== 'gpt-6-astra' || value.thread.reasoningEffort !== 'xhigh') process.exit(1);
if (value.lane.supervisor.id !== 'chat-controller' || !value.lane.active) process.exit(1);
if (!value.freshness.current || value.freshness.roots[0].commitsAhead !== 0 || value.freshness.roots[0].commitsBehind !== 0) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ignore-requested-branch"
pass "fm-playbot-lanes: dispatch sends linked model profiles and reports Playbot's read-back values"

# The fake Playbot now persists a lower execution level than the one dispatch
# requested. The refusal can only name the persisted value if it is read back
# from Playbot state rather than echoed from the request, and the task must not
# be sent on a profile the caller did not choose.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'medium\n' > "$FIXTURE_ROOT/launch-persisted-execution-level"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Fallback effort task\",\"message\":\"Do the fallback work\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
rm -f "$FIXTURE_ROOT/launch-persisted-execution-level"
OUT="$out" FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "dispatch sent the task on an effort Playbot persisted differently from the request"
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const calls = fs.readFileSync(path.join(process.env.FIXTURE_ROOT, 'ipc-calls.jsonl'), 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch') process.exit(1);
if (calls[1].payload.thread.executionReasoningLevel !== 'xhigh' || calls[1].payload.thread.planningReasoningLevel !== 'xhigh') process.exit(1);
const value = JSON.parse(process.env.OUT);
if (value.result) process.exit(1);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
const rows = db.prepare('SELECT id, execution_model, execution_reasoning_level, pending_queue_json FROM workspace_threads WHERE workspace_id = ? AND title = ?').all('ws-worker', 'Fallback effort task');
db.close();
if (rows.length !== 1 || rows[0].execution_model !== 'gpt-6-astra' || rows[0].execution_reasoning_level !== 'medium' || rows[0].pending_queue_json !== null) process.exit(1);
const message = value.error?.message ?? '';
if (!message.includes(`Chat ${rows[0].id} was created in workspace ws-worker`)) process.exit(1);
if (!message.includes('persisted model gpt-6-astra at effort medium instead of the requested gpt-6-astra at xhigh')) process.exit(1);
if (!message.includes('No task was sent to it') || !message.includes(`archive chat ${rows[0].id} with archive_chat`)) process.exit(1);
NODE
pass "fm-playbot-lanes: dispatch refuses to send when Playbot persisted a different effort than requested"

# The created chat's workspace stops reading back as active. Dispatch must not
# echo a requested branch or leave a bare topology error: it names the created
# chat and workspace and the deliberate send_message recovery, and sends nothing.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/launch-deactivates-workspace"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Readback lost task\",\"message\":\"Do the readback work\"}}}")
rm -f "$FIXTURE_ROOT/launch-deactivates-workspace"
OUT="$out" FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "dispatch did not preserve the created chat with a send_message recovery when read-back failed: $out"
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const calls = fs.readFileSync(path.join(process.env.FIXTURE_ROOT, 'ipc-calls.jsonl'), 'utf8').trim().split('\n').map(JSON.parse);
if (calls.some(call => call.channel === 'threads:send')) process.exit(1);
const value = JSON.parse(process.env.OUT);
if (value.result) process.exit(1);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const rows = db.prepare('SELECT id, archived, pending_queue_json FROM workspace_threads WHERE workspace_id = ? AND title = ?').all('ws-worker', 'Readback lost task');
db.prepare("UPDATE workspaces SET archive_state = 'active' WHERE id = ?").run('ws-worker');
db.close();
if (rows.length !== 1 || rows[0].archived !== 0 || rows[0].pending_queue_json !== null) process.exit(1);
const message = value.error?.message ?? '';
if (!message.includes(`Chat ${rows[0].id} was created in workspace ws-worker`)) process.exit(1);
if (!message.includes('Workspace not found')) process.exit(1);
if (!message.includes(`deliver this task with send_message against chat ${rows[0].id} rather than dispatching again`)) process.exit(1);
NODE
pass "fm-playbot-lanes: a failed post-creation read-back keeps the chat and names the send_message recovery"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'medium\n' > "$FIXTURE_ROOT/launch-persisted-execution-level"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Fallback effort chat\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
rm -f "$FIXTURE_ROOT/launch-persisted-execution-level"
OUT="$out" FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "create_chat returned success on an effort Playbot persisted differently from the request"
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const calls = fs.readFileSync(path.join(process.env.FIXTURE_ROOT, 'ipc-calls.jsonl'), 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch') process.exit(1);
if (calls[1].payload.thread.executionReasoningLevel !== 'xhigh') process.exit(1);
const value = JSON.parse(process.env.OUT);
if (value.result) process.exit(1);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
const rows = db.prepare('SELECT id, execution_model, execution_reasoning_level FROM workspace_threads WHERE workspace_id = ? AND title = ?').all('ws-worker', 'Fallback effort chat');
db.close();
if (rows.length !== 1 || rows[0].execution_model !== 'gpt-6-astra' || rows[0].execution_reasoning_level !== 'medium') process.exit(1);
const message = value.error?.message ?? '';
if (!message.includes(`Chat ${rows[0].id} was created in workspace ws-worker`)) process.exit(1);
if (!message.includes('persisted model gpt-6-astra at effort medium instead of the requested gpt-6-astra at xhigh')) process.exit(1);
if (!message.includes(`archive chat ${rows[0].id} with archive_chat`)) process.exit(1);
NODE
pass "fm-playbot-lanes: create_chat refuses when Playbot persisted a different effort than requested"

# Clients that serialize unset optional fields as JSON null must get the same
# default-preserving launch as clients that omit them, while a null model beside
# a real effort is still the refused half-selection.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Null profile\",\"model\":null,\"reasoningEffort\":null}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "create_chat with null model and reasoningEffort did not preserve the default launch payload"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch') process.exit(1);
if (Object.keys(calls[1].payload.thread).sort().join(',') !== 'approvalMode,planMode,title') process.exit(1);
const thread = JSON.parse(process.env.OUT).result.structuredContent.thread;
if (thread.workspaceId !== 'ws-worker' || thread.title !== 'Null profile') process.exit(1);
if (thread.model !== null || thread.reasoningEffort !== null) process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Null effort\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":null}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "create_chat with a null reasoningEffort did not use the model's catalog default"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch') process.exit(1);
if (calls[1].payload.thread.executionModel !== 'gpt-6-astra' || calls[1].payload.thread.executionReasoningLevel !== 'medium') process.exit(1);
if (calls[1].payload.thread.planningReasoningLevel !== 'medium' || calls[1].payload.thread.modeProfilesLinked !== true) process.exit(1);
const thread = JSON.parse(process.env.OUT).result.structuredContent.thread;
if (thread.model !== 'gpt-6-astra' || thread.reasoningEffort !== 'medium') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Null model\",\"model\":null,\"reasoningEffort\":\"xhigh\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "create_chat accepted a reasoningEffort with a null model"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('model is required when selecting a worker model or reasoningEffort')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "create_chat reached Playbot before rejecting a null model beside a reasoningEffort"
pass "fm-playbot-lanes: null model and reasoningEffort count as omitted while a null model beside an effort is refused"

# A profile can only be applied at creation, so dispatch that resolves an
# existing chat by id or by exact title has to refuse before any IPC rather than
# silently sending the task on that chat's current model.
for existing_selector in '"thread":"chat-worker"' '"title":"Greeting"'; do
  rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
  out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"workspace\":\"ws-worker\",$existing_selector,\"message\":\"Profile on existing chat\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
  OUT="$out" node --no-warnings <<'NODE' || fail "dispatch with $existing_selector did not refuse a worker profile on an existing chat"
const value = JSON.parse(process.env.OUT);
if (value.result) process.exit(1);
if (!value.error?.message.includes('only apply when creating a worker chat')) process.exit(1);
NODE
  [ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch with $existing_selector reached Playbot despite refusing the worker profile"
done
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "the existing chat was changed by a refused dispatch profile"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
const row = db.prepare('SELECT execution_model, execution_reasoning_level, planning_model, mode_profiles_linked, pending_queue_json FROM workspace_threads WHERE id = ?').get('chat-worker');
db.close();
if (!row || row.execution_model !== null || row.execution_reasoning_level !== null || row.planning_model !== null || row.mode_profiles_linked !== null) process.exit(1);
if (row.pending_queue_json !== null) process.exit(1);
NODE
pass "fm-playbot-lanes: dispatch refuses a worker profile on an existing chat before any IPC"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-branch-4\"},\"title\":\"Terminal task\",\"message\":\"Do the terminal work\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "normal-terminal dispatch did not create and send without a controller chat"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:send') process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane !== null || value.thread.workspaceId !== 'ws-created-4') process.exit(1);
if (value.supervision?.mode !== 'poll') process.exit(1);
if (!value.freshness.current || !value.freshness.roots[0].headIsCleanFastForwardOfLandingTip) process.exit(1);
if (value.supervision.tools.join(',') !== 'get_thread_status,read_thread,get_thread_card') process.exit(1);
NODE
pass "fm-playbot-lanes: normal-terminal dispatch uses explicit polling supervision"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-no-landing\"},\"title\":\"No landing branch\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch guessed a landing branch while creating a workspace"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('requires an explicit landingBranch')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch created a workspace before validating landingBranch"
pass "fm-playbot-lanes: new-workspace dispatch requires landingBranch before creation"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":{\"branch\":\"main\"},\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-invalid-landing\"},\"title\":\"Invalid landing branch\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch coerced a malformed landing branch"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('requires an explicit landingBranch')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch created a workspace before rejecting a malformed landingBranch"
pass "fm-playbot-lanes: new-workspace dispatch rejects malformed landingBranch before creation"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch silently ignored landingBranch without newWorkspace"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('landingBranch is only valid together with newWorkspace')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch contacted Playbot before rejecting landingBranch without newWorkspace"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":null,\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Ignored landing\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch silently ignored a null landingBranch without newWorkspace"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('landingBranch is only valid together with newWorkspace')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch created a chat before rejecting a null landingBranch without newWorkspace"
pass "fm-playbot-lanes: dispatch rejects landingBranch without newWorkspace before any side effect"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"mode\":\"local-only\",\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch silently ignored mode with no firstmate lane identity to arm"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('mode is only valid when taskId arms a firstmate lane identity')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch contacted Playbot before rejecting mode with no lane identity to arm"
pass "fm-playbot-lanes: dispatch rejects mode when no firstmate lane identity is being armed"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"workspace\":\"ws-worker\",\"newWorkspace\":{},\"title\":\"Conflict\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "workspace plus newWorkspace was not rejected"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('not both')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{},\"thread\":\"Greeting\",\"message\":\"x\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "thread plus newWorkspace was not rejected"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('cannot be combined with newWorkspace')) process.exit(1);
NODE
pass "fm-playbot-lanes: ambiguous workspace targeting fails closed"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Plain send\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "existing-workspace targeting changed behavior"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.id !== 'chat-worker' || value.thread.workspaceId !== 'ws-worker') process.exit(1);
NODE
pass "fm-playbot-lanes: existing-workspace selection is unchanged"

# The 0.157 surface has a flat launch payload, a project-bearing new-chat
# intent, and a send response without a snapshot.
printf 'current\n' > "$FIXTURE_ROOT/ipc-mode"
out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" node --no-warnings <<'NODE' || fail "doctor did not detect threads:launchTask"
const value = JSON.parse(process.env.OUT);
if (value.chatCreation !== 'launchTask') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Current profile\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 create_chat did not use the flat launch payload"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launchTask,threads:launchTask') process.exit(1);
const payload = calls[2].payload;
if (payload.destination.kind !== 'existing-workspace' || payload.destination.workspaceId !== 'ws-worker') process.exit(1);
if (payload.title !== 'Current profile' || payload.executionModel !== 'gpt-6-astra' || payload.executionReasoningLevel !== 'xhigh' || payload.modeProfilesLinked !== true) process.exit(1);
if (payload.thread !== undefined || payload.activate !== false) process.exit(1);
if (JSON.parse(process.env.OUT).result.structuredContent.thread.model !== 'gpt-6-astra') process.exit(1);
NODE
current_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Current send\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 send_message did not read back delivery after sendMessage"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:launch,threads:launchTask,threads:sendMessage,threads:getSnapshot') process.exit(1);
if (calls[3].payload.steerIfRunning !== false || calls[3].payload.text !== 'Current send') process.exit(1);
if (JSON.parse(process.env.OUT).result.structuredContent.delivery.state !== 'sending') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf '1\n' > "$FIXTURE_ROOT/ipc-unknown-wording"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Unknown channel send\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "send_message did not fall back to sendMessage on Unknown IPC channel"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:launch,threads:launchTask,threads:sendMessage,threads:getSnapshot') process.exit(1);
if (calls[3].payload.steerIfRunning !== false || calls[3].payload.text !== 'Unknown channel send') process.exit(1);
if (JSON.parse(process.env.OUT).result.structuredContent.delivery.state !== 'sending') process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-unknown-wording"
pass "fm-playbot-lanes: Unknown IPC channel wording falls back to threads:sendMessage"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"name\":\"current-iso\",\"baseBranch\":\"main\",\"branch\":\"fm-current-branch\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 create_workspace did not use new-chat and finalize it"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launchTask,workspace:planNewChat,threads:launchTask,workspace:renameBranch,workspace:update,threads:archive') process.exit(1);
const intent = calls[3].payload.destination.intent;
if (intent.projectId !== 'project-worker' || intent.primary.source.branch !== 'main' || intent.action !== 'fork' || intent.includeLocalChanges !== false) process.exit(1);
if (calls[4].payload.newBranch !== 'fm-current-branch' || calls[5].payload.changes.name !== 'current-iso') process.exit(1);
const workspace = JSON.parse(process.env.OUT).result.structuredContent.workspace;
if (workspace.name !== 'current-iso' || workspace.roots[0].branch !== 'fm-current-branch') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Current dispatch\",\"message\":\"Current task\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 dispatch did not create and send a worker"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const channels = calls.map(call => call.channel);
if (channels.join(',') !== 'threads:launch,threads:launchTask,threads:launchTask,threads:send,threads:sendMessage,threads:getSnapshot') process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.title !== 'Current dispatch' || value.delivery.state !== 'sending') process.exit(1);
NODE

FIXTURE_ROOT="$FIXTURE_ROOT" CURRENT_THREAD="$current_thread" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE workspace_threads SET agent_status = 'working' WHERE id = ?").run(process.env.CURRENT_THREAD);
db.close();
const file = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const snapshots = JSON.parse(fs.readFileSync(file, 'utf8'));
snapshots[process.env.CURRENT_THREAD] = { threadId: process.env.CURRENT_THREAD, phase: { kind: 'prompting', turnId: 'current-turn' }, agentStatus: 'working', userInputRequests: [], approvalRequests: [], mcpElicitationRequests: [], respondingRequestIds: [], pendingMessages: [], outboundMessages: [] };
fs.writeFileSync(file, JSON.stringify(snapshots));
NODE
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
current_thread_json=$(node -e 'process.stdout.write(JSON.stringify(process.argv[1]))' "$current_thread")
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":$current_thread_json,\"message\":\"Current force\",\"force\":true}}}")
rm -f "$FIXTURE_ROOT/send-holds-working"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 force did not read the post-steer snapshot"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:launch,threads:launchTask,threads:sendMessage,threads:getSnapshot,threads:steerMessage,threads:getSnapshot') process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.force.state !== 'applied' || value.delivery.state !== 'steering') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"archive_chat\",\"arguments\":{\"project\":$worker_json,\"thread\":$current_thread_json,\"confirm\":true}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 archive_chat did not use threads:archive"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:archiveThread,threads:launch,threads:launchTask,threads:archive') process.exit(1);
if (JSON.parse(process.env.OUT).error) process.exit(1);
NODE
pass "fm-playbot-lanes: 0.157 launch, dispatch, send, force, workspace creation, and archive use their verified contracts"

printf 'yes\n' > "$FIXTURE_ROOT/launch-task-returns-existing"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-unsafe-retarget\"},\"title\":\"Retarget guard\"}}}")
rm -f "$FIXTURE_ROOT/launch-task-returns-existing"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.157 new-chat retargeted an existing workspace"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (!value.error?.message.includes('existing workspace ws-worker') || !value.error.message.includes('no branch was renamed')) process.exit(1);
if (calls.some(call => call.channel === 'workspace:renameBranch' || call.channel === 'workspace:update')) process.exit(1);
NODE
pass "fm-playbot-lanes: a changed plan never renames an existing workspace"

printf 'current-unknown\n' > "$FIXTURE_ROOT/ipc-mode"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Unknown current schema\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "unknown 0.157 launch schema was accepted"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('unknown workspace schema') || !value.error.message.includes('refusing to guess')) process.exit(1);
NODE
pass "fm-playbot-lanes: an unknown current launch schema refuses before creation"

# The fake endpoint now serves the pre-0.94 surface, so the same adapter must
# detect the missing threads:launch handler and fall back to the legacy
# workspace:create and threads:openThread channels.
printf 'legacy\n' > "$FIXTURE_ROOT/ipc-mode"

out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" node --no-warnings <<'NODE' || fail "doctor did not detect the legacy threads:openThread chat-creation API"
const value = JSON.parse(process.env.OUT);
if (value.chatCreation !== 'openThread') process.exit(1);
NODE
pass "fm-playbot-lanes: doctor detects the pre-0.94 chat-creation API on a legacy Playbot"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Legacy selected model\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "legacy create_chat silently dropped the selected worker profile"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (!value.error?.message.includes('legacy threads:openThread')) process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launchTask') process.exit(1);
NODE
pass "fm-playbot-lanes: legacy openThread creation refuses worker profile selection"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"name\":\"legacy-iso\",\"branch\":\"fm-legacy-1\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "legacy create_workspace did not fall back to workspace:create"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launchTask,workspace:create') process.exit(1);
const payload = calls[2].payload;
if (Object.keys(payload).sort().join(',') !== 'branch,name,projectId,strategy') process.exit(1);
if (payload.strategy !== 'project' || payload.name !== 'legacy-iso' || payload.branch !== 'fm-legacy-1') process.exit(1);
const workspace = JSON.parse(process.env.OUT).result.structuredContent.workspace;
if (workspace.id !== 'ws-created-6' || workspace.roots[0].branch !== 'fm-legacy-1') process.exit(1);
NODE
pass "fm-playbot-lanes: create_workspace falls back to workspace:create on a legacy Playbot"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-legacy-2\"},\"title\":\"Legacy task\",\"message\":\"Do the legacy work\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "legacy dispatch did not fall back to the pre-0.94 create-and-send sequence"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launchTask,workspace:create,threads:openThread,threads:send') process.exit(1);
if (calls[3].payload.workspaceId !== 'ws-created-7' || calls[3].payload.title !== 'Legacy task') process.exit(1);
if (!String(calls[3].payload.id).startsWith('chat-lane-')) process.exit(1);
if (calls[4].payload.threadId !== calls[3].payload.id || calls[4].payload.text !== 'Do the legacy work') process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane !== null || value.thread.workspaceId !== 'ws-created-7') process.exit(1);
NODE
pass "fm-playbot-lanes: dispatch falls back to the pre-0.94 channels on a legacy Playbot"

printf 'modern\n' > "$FIXTURE_ROOT/ipc-mode"

# ---------------------------------------------------------------------------
# The post-creation freshness read races Playbot's registration of the very
# workspace roots it just created, so dispatch re-reads that ONE shape on a
# bounded schedule instead of orphaning the workspace and chat it made. Every
# other refusal, and every caller-supplied workspace, still refuses on the
# first read.
# ---------------------------------------------------------------------------

settle_dispatch() {
  PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" \
    rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"$2\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$1\"},\"title\":\"Settle $1\",\"message\":\"Do the $1 work\"}}}"
}

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl" "$FIXTURE_ROOT/deferred-write-failure"
# Git worktree creation can exceed 600 ms on a loaded CI host, letting the
# deferred roots arrive before dispatch makes its first registration read.
printf '5000\n' > "$FIXTURE_ROOT/workspace-roots-delay-ms"
out=$(settle_dispatch fm-settle-late main)
rm -f "$FIXTURE_ROOT/workspace-roots-delay-ms"
[ ! -e "$FIXTURE_ROOT/deferred-write-failure" ] \
  || fail "the fixture never managed to register the withheld roots: $(cat "$FIXTURE_ROOT/deferred-write-failure")"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "dispatch did not wait for the created workspace's roots to be registered"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (!value) process.exit(1);
if (!value.freshness?.current || value.freshness.roots[0].commitsBehind !== 0) process.exit(1);
const settle = value.workspaceSettle;
if (!settle || settle.reads < 2 || settle.outcome !== 'registered') process.exit(1);
if (!(settle.waitedMs > 0) || settle.timeoutMs !== 30000) process.exit(1);
if (!settle.note.includes('re-read')) process.exit(1);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const sent = calls.filter(call => call.channel === 'threads:send');
if (sent.length !== 1 || sent[0].payload.text !== 'Do the fm-settle-late work') process.exit(1);
NODE
pass "fm-playbot-lanes: dispatch settles a created workspace whose roots are registered late and reports the wait"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'never\n' > "$FIXTURE_ROOT/workspace-roots-delay-ms"
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=900 settle_dispatch fm-settle-never main)
rm -f "$FIXTURE_ROOT/workspace-roots-delay-ms"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" ORPHAN_FILE="$FIXTURE_ROOT/settle-orphan.json" node --no-warnings <<'NODE' || fail "a created workspace whose roots never appeared was not refused with its recovery"
const fs = require('node:fs');
const message = JSON.parse(process.env.OUT).error?.message ?? '';
const match = /^Workspace (\S+) and chat (\S+) were created, but dispatch stopped before sending because freshness could not be read: workspace \1 root coverage mismatch: missing project root id\(s\): root-worker\. Its roots were still unregistered after (\d+) reads over (\d+)ms\. Both still exist: once workspace \1 reads fresh, deliver this task with send_message against chat \2 rather than dispatching again\.$/.exec(message);
if (!match) process.exit(1);
if (Number(match[3]) < 2 || Number(match[4]) < 900) process.exit(1);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.some(call => call.channel === 'threads:send')) process.exit(1);
if (calls.some(call => call.channel === 'workspace:delete' || call.channel === 'threads:archiveThread')) process.exit(1);
fs.writeFileSync(process.env.ORPHAN_FILE, JSON.stringify({ workspace: match[1], thread: match[2] }));
NODE
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "the refused dispatch did not leave its created workspace and chat in place"
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const orphan = JSON.parse(fs.readFileSync(path.join(process.env.FIXTURE_ROOT, 'settle-orphan.json'), 'utf8'));
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
try {
  if (!db.prepare('SELECT id FROM workspaces WHERE id = ?').get(orphan.workspace)) process.exit(1);
  if (!db.prepare('SELECT id FROM workspace_threads WHERE id = ?').get(orphan.thread)) process.exit(1);
  if (db.prepare('SELECT COUNT(*) AS n FROM workspace_roots WHERE workspace_id = ?').get(orphan.workspace).n !== 0) process.exit(1);
  // Register the roots the fixture withheld, so the rest of the suite sees an
  // ordinary created workspace rather than this test's frozen race.
  db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
    .run(orphan.workspace, 'root-worker', path.join(process.env.FIXTURE_ROOT, 'worker', '.worktrees', 'fm-settle-never'), 'fm-settle-never');
} finally {
  db.close();
}
NODE
pass "fm-playbot-lanes: a created workspace whose roots never register refuses with both ids and the send_message recovery"

# A wait that ends in a read which cannot resolve at all is still a wait: the
# refusal has to carry the recovery, because the workspace and chat were created
# either way and a caller told only "freshness could not be read" would dispatch
# a second pair rather than recover this one. The workspace is withdrawn well
# after the first read has landed but far inside the settle budget, so at least
# one read completes and the attempt that ends the wait is the one that cannot
# resolve.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl" "$FIXTURE_ROOT/deferred-write-failure"
printf 'never\n' > "$FIXTURE_ROOT/workspace-roots-delay-ms"
printf '1000\n' > "$FIXTURE_ROOT/workspace-vanishes-after-ms"
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=20000 settle_dispatch fm-settle-vanish main)
rm -f "$FIXTURE_ROOT/workspace-roots-delay-ms" "$FIXTURE_ROOT/workspace-vanishes-after-ms"
[ ! -e "$FIXTURE_ROOT/deferred-write-failure" ] \
  || fail "the fixture never managed to withdraw the created workspace: $(cat "$FIXTURE_ROOT/deferred-write-failure")"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" ORPHAN_FILE="$FIXTURE_ROOT/settle-vanish-orphan.json" node --no-warnings <<'NODE' || fail "a re-read that failed to resolve lost the wait and its recovery"
const fs = require('node:fs');
const response = JSON.parse(process.env.OUT);
const message = response.error?.message ?? '';
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const evidence = () => `error=${JSON.stringify(response.error ?? null)}; completedReads=${match?.[4] ?? 'unavailable'}; waitedMs=${match?.[3] ?? 'unavailable'}; ipcCalls=${JSON.stringify(calls)}`;
const reject = (condition) => { console.error(`${condition}: ${evidence()}`); process.exit(1); };
const match = /^Workspace (\S+) and chat (\S+) were created, but dispatch stopped before sending because freshness could not be read: Workspace not found in [^:]+: \1\. Dispatch re-read it over (\d+)ms across (\d+) completed read\(s\) and refused on that reading\. Both still exist: once workspace \1 reads fresh, deliver this task with send_message against chat \2 rather than dispatching again\.$/.exec(message);
if (!match) reject('vanished workspace refusal did not include the expected recovery');
if (Number(match[3]) < 100) reject('vanished workspace refusal reported too little wait time');
if (Number(match[4]) < 1) reject('vanished workspace refusal reported no completed reads');
const sent = calls.filter(call => call.channel === 'threads:send');
if (sent.length) reject(`vanished workspace reached threads:send: ${JSON.stringify(sent)}`);
const deleted = calls.filter(call => call.channel === 'workspace:delete' || call.channel === 'threads:archiveThread');
if (deleted.length) reject(`vanished workspace reached deletion IPC: ${JSON.stringify(deleted)}`);
fs.writeFileSync(process.env.ORPHAN_FILE, JSON.stringify({ workspace: match[1], thread: match[2] }));
NODE
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "the withdrawn workspace's chat was not left behind for recovery"
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const orphan = JSON.parse(fs.readFileSync(path.join(process.env.FIXTURE_ROOT, 'settle-vanish-orphan.json'), 'utf8'));
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
try {
  if (!db.prepare('SELECT id FROM workspace_threads WHERE id = ?').get(orphan.thread)) process.exit(1);
  // Drop the chat the fixture's withdrawn workspace left dangling, so the rest
  // of the suite reads ordinary state rather than this test's frozen race.
  db.prepare('DELETE FROM workspace_threads WHERE id = ?').run(orphan.thread);
} finally {
  db.close();
}
NODE
pass "fm-playbot-lanes: a wait that ends in an unresolvable read still refuses with the recovery"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
settle_started=$SECONDS
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=60000 settle_dispatch fm-settle-mismatch branch-that-does-not-exist)
settle_elapsed=$((SECONDS - settle_started))
[ "$settle_elapsed" -lt 20 ] || fail "a created workspace with an unresolvable landing branch waited on the settle budget ($settle_elapsed s)"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "a created workspace with an unresolvable landing branch was not refused on the first read"
const fs = require('node:fs');
const message = JSON.parse(process.env.OUT).error?.message ?? '';
if (!/^Workspace \S+ and chat \S+ were created, but dispatch stopped before sending because freshness could not be read: \S[^\n]*$/.test(message)) process.exit(1);
if (/reads over|still unregistered|Both still exist|send_message|re-read/.test(message)) process.exit(1);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.some(call => call.channel === 'threads:send')) process.exit(1);
NODE
pass "fm-playbot-lanes: a created workspace whose landing branch is unresolvable refuses immediately with no retry"

settle_started=$SECONDS
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=60000 rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_workspace_freshness","arguments":{"project":"project-freshness-incomplete","workspace":"ws-fresh-incomplete","landingBranch":"main"}}}')
settle_elapsed=$((SECONDS - settle_started))
[ "$settle_elapsed" -lt 20 ] || fail "a caller-supplied workspace with incomplete coverage was waited on ($settle_elapsed s)"
OUT="$out" node --no-warnings <<'NODE' || fail "a caller-supplied workspace with incomplete coverage was not refused unchanged"
const message = JSON.parse(process.env.OUT).error?.message ?? '';
if (message !== 'workspace ws-fresh-incomplete root coverage mismatch: missing project root id(s): root-freshness-incomplete-two') process.exit(1);
NODE
pass "fm-playbot-lanes: a caller-supplied workspace is never waited on for its own root registration"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
settle_started=$SECONDS
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=60000 settle_dispatch fm-settle-immediate main)
settle_elapsed=$((SECONDS - settle_started))
[ "$settle_elapsed" -lt 20 ] || fail "a dispatch whose roots were already registered still waited ($settle_elapsed s)"
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "the already-registered dispatch result changed"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (!value?.freshness?.current) process.exit(1);
if (Object.hasOwn(value, 'workspaceSettle')) process.exit(1);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.filter(call => call.channel === 'threads:send').length !== 1) process.exit(1);
NODE
pass "fm-playbot-lanes: a created workspace whose roots are already registered is dispatched with no wait and an unchanged result"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=abc settle_dispatch fm-settle-bad-budget main)
OUT="$out" node --no-warnings <<'NODE' || fail "a malformed settle budget was not reported as a configuration error"
const message = JSON.parse(process.env.OUT).error?.message ?? '';
if (!message.includes('configuration error: PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS must be a positive integer')) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "dispatch created a workspace before validating the settle budget"
pass "fm-playbot-lanes: a malformed settle budget is a configuration error before any workspace is created"

# ---------------------------------------------------------------------------
# Question cards, answering, and the pending-message queue.
# ---------------------------------------------------------------------------

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
fs.writeFileSync(path.join(process.env.FIXTURE_ROOT, 'snapshots.json'), `${JSON.stringify({
  'chat-worker-alt': {
    threadId: 'chat-worker-alt',
    phase: { kind: 'prompting', threadId: 'worker-alt-session', turnId: 'turn-alt-1' },
    agentStatus: 'pending_input',
    userInputRequests: [{
      id: 10,
      method: 'item/tool/requestUserInput',
      params: {
        threadId: 'worker-alt-session',
        turnId: 'turn-alt-1',
        itemId: 'call_alt_1',
        questions: [{
          id: 'gate_ruling',
          header: 'Gate ruling',
          question: 'Keep payout at 0.0?',
          isOther: true,
          isSecret: false,
          options: [
            { label: 'Proceed (Recommended)', description: 'Apply the two narrow fixes.' },
            { label: 'Keep current commit', description: 'Approve what is there.' },
          ],
        }],
      },
    }],
    approvalRequests: [],
    mcpElicitationRequests: [],
    respondingRequestIds: [],
    pendingMessages: [
      { id: 'msg-1', text: 'First steer' },
      { id: 'msg-2', text: 'Superseding steer' },
    ],
    outboundMessages: [{ id: 'msg-0', text: 'Rejected steer', status: 'failed', reason: 'Message not sent', createdAtMs: 0 }],
  },
}, null, 2)}\n`);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
# The detector and its own confirming read share one scope, so every candidate it
# offers is resolvable by the get_thread_card pointer it hands back: the parked
# chat in the ARCHIVED workspace is out of scope for both, and the parked chat in
# an active-but-unselected workspace is in scope for both.
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_parked_threads\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$worker_json}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "list_parked_threads did not report the parked candidate with a confirm pointer"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.candidates.length !== 1) process.exit(1);
if (value.candidates[0].id !== 'chat-worker-alt' || value.candidates[0].workspaceId !== 'ws-worker-alt') process.exit(1);
if (value.candidates[0].status !== 'pending_input' || value.candidates[0].queuedCount !== 0) process.exit(1);
const freshness = value.candidates[0].freshness;
if (!freshness.current || freshness.roots[0].commitsAhead !== 0 || freshness.roots[0].commitsBehind !== 0) process.exit(1);
if (value.candidates.some(candidate => candidate.id === 'chat-worker-retired-parked')) process.exit(1);
if (value.confirmWith !== 'get_thread_card' || !value.note.includes('confirm each candidate')) process.exit(1);
NODE
[ -f "$FIXTURE_ROOT/ipc-calls.jsonl" ] && fail "list_parked_threads talked to Playbot instead of staying a persisted read"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-retired-parked\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the confirming read resolved a chat the detector must therefore never offer"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Thread not found in project project-worker')) process.exit(1);
NODE
pass "fm-playbot-lanes: list_parked_threads detects candidates from persisted state without touching Playbot"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare(`INSERT INTO workspace_threads (
  id, workspace_id, title, position, is_active, session_id, approval_mode,
  plan_mode, ephemeral, draft_input, pending_queue_json, agent_status,
  has_unread, last_user_activity_at, created_at, updated_at, archived
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
  .run('chat-fresh-parked', 'ws-fresh-clean', 'Fresh parked', 0, 1, null, 'full-access', 0, 0, '', null, 'pending_input', 0, now, now, now, 0);
db.close();
NODE
git -C "$freshness_repo" push origin main:refs/heads/proto/godot/frog-pile >/dev/null

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_parked_threads","arguments":{"landingBranch":"main"}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "global parked detection accepted one project's landing branch for every project"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('landingBranch is only valid with an explicit project')) process.exit(1);
NODE

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_parked_threads","arguments":{"project":"project-worker","landingBranch":"main","landingBranches":{"project-worker":"main"}}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "project-scoped parked detection accepted a global landing map"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('landingBranches is only valid when project is omitted')) process.exit(1);
NODE

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_parked_threads","arguments":{"landingBranches":{"project-worker":"main","project-freshness":"proto/godot/frog-pile"}}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "list_parked_threads did not apply per-project landing targets"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (Object.hasOwn(value, 'project') || Object.hasOwn(value, 'landingBranch')) process.exit(1);
if (value.candidates.length !== 2) process.exit(1);
const candidates = Object.fromEntries(value.candidates.map(candidate => [candidate.id, candidate]));
if (candidates['chat-worker-alt']?.freshness.workspace.projectId !== 'project-worker') process.exit(1);
if (candidates['chat-fresh-parked']?.freshness.workspace.projectId !== 'project-freshness') process.exit(1);
if (candidates['chat-worker-alt'].freshness.landingBranch !== 'main') process.exit(1);
if (candidates['chat-fresh-parked'].freshness.landingBranch !== 'proto/godot/frog-pile') process.exit(1);
if (!candidates['chat-worker-alt'].freshness.current || !candidates['chat-fresh-parked'].freshness.current) process.exit(1);
NODE

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_parked_threads","arguments":{"landingBranches":{"project-worker":"main"}}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "global parked detection attached freshness to an uncovered project"
const candidates = Object.fromEntries(JSON.parse(process.env.OUT).result.structuredContent.candidates.map(candidate => [candidate.id, candidate]));
if (!Object.hasOwn(candidates['chat-worker-alt'], 'freshness')) process.exit(1);
if (Object.hasOwn(candidates['chat-fresh-parked'], 'freshness')) process.exit(1);
NODE

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_parked_threads","arguments":{}}}')
OUT="$out" node --no-warnings <<'NODE' || fail "global parked detection required freshness targets"
const candidates = JSON.parse(process.env.OUT).result.structuredContent.candidates;
if (candidates.length !== 2 || candidates.some(candidate => Object.hasOwn(candidate, 'freshness'))) process.exit(1);
NODE
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('DELETE FROM workspace_threads WHERE id = ?').run('chat-fresh-parked');
db.close();
NODE
pass "fm-playbot-lanes: parked detection uses only explicit per-project landing targets"

freshness_publisher="$FIXTURE_ROOT/freshness-publisher"
git clone "$freshness_remote" "$freshness_publisher" >/dev/null
git -C "$freshness_publisher" config user.name "Firstmate tests"
git -C "$freshness_publisher" config user.email "firstmate-tests@example.invalid"
printf 'remote only\n' >> "$freshness_publisher/freshness.txt"
git -C "$freshness_publisher" commit -am "remote-only landing advance" >/dev/null
git -C "$freshness_publisher" tag remote-only-tag
git -C "$freshness_publisher" branch remote-only-other
git -C "$freshness_publisher" push origin main remote-only-other remote-only-tag >/dev/null
remote_only_head=$(git -C "$freshness_publisher" rev-parse HEAD)
freshness_head_before=$(git -C "$freshness_clean" rev-parse HEAD)
freshness_branch_before=$(git -C "$freshness_clean" symbolic-ref HEAD)
freshness_index_before=$(git -C "$freshness_clean" write-tree)
freshness_status_before=$(git -C "$freshness_clean" status --porcelain=v1 --untracked-files=all)
freshness_file_before=$(cksum "$freshness_clean/freshness.txt")
freshness_tracking_before=$(git -C "$freshness_clean" rev-parse refs/remotes/origin/main)
freshness_git_dir=$(git -C "$freshness_clean" rev-parse --path-format=absolute --git-common-dir)
freshness_git_state_before=$(find "$freshness_git_dir" -type f -exec cksum {} \; | LC_ALL=C sort)
freshness_dot_git_before=$(cksum "$freshness_clean/.git")
out=$(freshness_call ws-fresh-clean)
freshness_git_state_after=$(find "$freshness_git_dir" -type f -exec cksum {} \; | LC_ALL=C sort)
freshness_dot_git_after=$(cksum "$freshness_clean/.git")
OUT="$out" REMOTE_HEAD="$remote_only_head" LOCAL_HEAD="$freshness_head_before" node --no-warnings <<'NODE' \
  || fail "freshness did not report an absent remote tip as an unknown-distance result"
const root = JSON.parse(process.env.OUT).structuredContent.freshness.roots[0];
if (root.head.commit !== process.env.LOCAL_HEAD || root.landingBranchTip.commit !== process.env.REMOTE_HEAD) process.exit(1);
if (root.landingBranchTip.presentLocally !== false || root.distanceKnown !== false) process.exit(1);
if (root.relation !== 'behind-or-diverged') process.exit(1);
if (root.commitsAhead !== null || root.commitsBehind !== null || root.unlandedCommits !== null) process.exit(1);
if (root.current || root.headIsCleanFastForwardOfLandingTip) process.exit(1);
NODE
[ "$freshness_git_state_after" = "$freshness_git_state_before" ] \
  || fail "freshness changed workspace repository state"
[ "$freshness_dot_git_after" = "$freshness_dot_git_before" ] \
  || fail "freshness changed the worktree Git link"
[ "$(git -C "$freshness_clean" rev-parse HEAD)" = "$freshness_head_before" ] \
  || fail "freshness moved the checked-out branch"
[ "$(git -C "$freshness_clean" symbolic-ref HEAD)" = "$freshness_branch_before" ] \
  || fail "freshness changed the checked-out branch"
[ "$(git -C "$freshness_clean" write-tree)" = "$freshness_index_before" ] \
  || fail "freshness changed the index"
[ "$(git -C "$freshness_clean" status --porcelain=v1 --untracked-files=all)" = "$freshness_status_before" ] \
  || fail "freshness changed worktree status"
[ "$(cksum "$freshness_clean/freshness.txt")" = "$freshness_file_before" ] \
  || fail "freshness changed worktree content"
[ "$(git -C "$freshness_clean" rev-parse refs/remotes/origin/main)" = "$freshness_tracking_before" ] \
  || fail "freshness changed the remote-tracking ref"
if git -C "$freshness_clean" cat-file -e "$remote_only_head^{commit}" 2>/dev/null; then
  fail "freshness imported the absent remote landing commit"
fi
if git -C "$freshness_clean" show-ref --verify --quiet refs/remotes/origin/remote-only-other; then
  fail "freshness imported another remote-tracking ref"
fi
if git -C "$freshness_clean" show-ref --verify --quiet refs/tags/remote-only-tag; then
  fail "freshness imported a tag"
fi
pass "fm-playbot-lanes: absent remote tips return unknown distance without repository writes"

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"project-freshness","landingBranch":"main"}}}')
OUT="$out" REMOTE_HEAD="$remote_only_head" node --no-warnings <<'NODE' \
  || fail "retirement inventory did not preserve unknown-distance freshness"
const value = JSON.parse(process.env.OUT).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-fresh-clean');
const root = workspace?.roots[0];
if (root?.landing.commit !== process.env.REMOTE_HEAD || root.freshness.distanceKnown !== false) process.exit(1);
if (root.commitsAhead !== null || root.commitsBehind !== null) process.exit(1);
if (!root.blockers.some(blocker => blocker.code === 'landing-tip-not-present-locally')) process.exit(1);
if (workspace.freshness.workspace.id !== 'ws-fresh-clean') process.exit(1);
if (workspace.freshness.workspace.projectId !== 'project-freshness') process.exit(1);
if (workspace.freshness.landingBranch !== 'main' || workspace.freshness.roots[0].projectRootId !== 'root-freshness') process.exit(1);
NODE
pass "fm-playbot-lanes: retirement reuses the full workspace freshness shape"

git -C "$freshness_clean" remote add release "$freshness_remote"
git -C "$freshness_clean" branch --track release/1.0 origin/main >/dev/null
for ambiguous_landing in release/1.0 refs/heads/release/1.0; do
  out=$(node --no-warnings "$SCRIPT" call get_workspace_freshness \
    "{\"project\":\"project-freshness\",\"workspace\":\"ws-fresh-clean\",\"landingBranch\":\"$ambiguous_landing\"}" 2>&1) \
    && fail "workspace freshness accepted ambiguous landing branch $ambiguous_landing"
  case "$out" in
    *"is ambiguous because release is a configured remote"*"use refs/remotes/release/1.0"*) ;;
    *) fail "workspace freshness did not explain ambiguous landing branch $ambiguous_landing" ;;
  esac
done
out=$(node --no-warnings "$SCRIPT" call get_workspace_freshness \
  '{"project":"project-freshness","workspace":"ws-fresh-clean","landingBranch":"refs/remotes/release/main"}')
OUT="$out" REMOTE_HEAD="$remote_only_head" node --no-warnings <<'NODE' \
  || fail "workspace freshness rejected an unambiguous remote landing branch"
const root = JSON.parse(process.env.OUT).structuredContent.freshness.roots[0];
if (root.landingBranch !== 'refs/remotes/release/main') process.exit(1);
if (root.landingBranchTip.remote !== 'release' || root.landingBranchTip.commit !== process.env.REMOTE_HEAD) process.exit(1);
NODE
pass "fm-playbot-lanes: remote-prefixed landing branches require unambiguous refs"

# The detector advertises no parameter that widens its scope, because
# get_thread_card has none to match, and it ignores one if a client sends it
# anyway: a thread-level archived chat is outside the confirming read's scope,
# so offering it would hand back a candidate that pointer refuses to resolve.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_parked_threads\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$worker_json,\"includeArchived\":true}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the parked detector offered an archived chat its own confirming read cannot resolve"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.candidates.length !== 1 || value.candidates[0].id !== 'chat-worker-alt') process.exit(1);
if (value.candidates.some(candidate => candidate.id === 'chat-worker-archived-parked')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-archived-parked\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the confirming read resolved an archived chat, so the detector's scope is not the one it points at"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Thread not found in project project-worker')) process.exit(1);
NODE
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')
OUT="$out" node --no-warnings <<'NODE' || fail "list_parked_threads exposed an unintended input schema"
const tools = JSON.parse(process.env.OUT).result.tools;
const detector = tools.find(tool => tool.name === 'list_parked_threads');
if (!detector) process.exit(1);
if (JSON.stringify(Object.keys(detector.inputSchema.properties)) !== '["project","landingBranch","landingBranches"]') process.exit(1);
NODE
pass "fm-playbot-lanes: the parked detector exposes only its scoped target inputs"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "get_thread_card did not enumerate the card's questions and options"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.parked !== true || value.status !== 'pending_input') process.exit(1);
if (value.playbot.version !== '0.95.0' || !value.playbot.verifiedVersions) process.exit(1);
if (value.cards.length !== 1) process.exit(1);
const card = value.cards[0];
if (card.requestId !== 10 || card.kind !== 'question' || card.answerable !== true) process.exit(1);
if (card.sessionId !== 'worker-alt-session' || card.turnId !== 'turn-alt-1' || card.itemId !== 'call_alt_1') process.exit(1);
const question = card.questions[0];
if (question.id !== 'gate_ruling' || question.header !== 'Gate ruling') process.exit(1);
if (question.isOther !== true || question.freeTextOnly !== false) process.exit(1);
if (question.options.map(option => option.label).join('|') !== 'Proceed (Recommended)|Keep current commit') process.exit(1);
if (value.queue.queued.map(message => message.id).join(',') !== 'msg-1,msg-2') process.exit(1);
if (value.queue.failed.length !== 1 || value.queue.failed[0].reason !== 'Message not sent') process.exit(1);
NODE
pass "fm-playbot-lanes: get_thread_card enumerates a named chat's card without focusing it"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":999999,\"answers\":{\"gate_ruling\":\"Proceed (Recommended)\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "answer_thread_card accepted a requestId that is not pending on the named chat"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('No pending request 999999')) process.exit(1);
if (!value.error.message.includes('10 (question)')) process.exit(1);
NODE
# Playbot resolves a request id against one process-wide registry, so an id that
# is genuinely pending on ANOTHER chat must be refused here rather than answering
# that other worker's card.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker\",\"requestId\":10,\"answers\":{\"gate_ruling\":\"Proceed (Recommended)\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a request id pending on another chat was not refused on the named chat"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('No pending request 10 on this chat and it holds no pending card at all')) process.exit(1);
NODE
CALLS_AFTER="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "a refused answer still wrote to Playbot"
const fs = require('node:fs');
let calls = [];
try {
  calls = fs.readFileSync(process.env.CALLS_AFTER, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
} catch {
  calls = [];
}
if (calls.some(call => call.channel === 'threads:respondToUserInput')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":10,\"answers\":{\"not_a_question\":\"x\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "answer_thread_card accepted an answer for a question the card does not ask"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Question not on request 10: not_a_question')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":10,\"expectTurnId\":\"turn-alt-0\",\"answers\":{\"gate_ruling\":\"Proceed (Recommended)\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "answer_thread_card ignored a turn id that had moved"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('belongs to turn turn-alt-1, not turn-alt-0')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":10,\"skip\":true,\"answers\":{\"gate_ruling\":\"Proceed (Recommended)\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "answer_thread_card accepted skip together with an answer"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('omit answers')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":10,\"answers\":{}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an empty answers object was silently treated as a skip"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('pass skip=true')) process.exit(1);
NODE
pass "fm-playbot-lanes: answer_thread_card refuses a borrowed request id, an unknown question, a moved turn, and an implicit skip"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":10,\"expectTurnId\":\"turn-alt-1\",\"expectItemId\":\"call_alt_1\",\"answers\":{\"gate_ruling\":\"Proceed (Recommended)\"}}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "answer_thread_card did not send the option label Playbot itself reported"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const respond = calls.filter(call => call.channel === 'threads:respondToUserInput');
if (respond.length !== 1) process.exit(1);
if (respond[0].payload.threadId !== 'chat-worker-alt' || respond[0].payload.requestId !== 10) process.exit(1);
if (JSON.stringify(respond[0].payload.response) !== JSON.stringify({ answers: { gate_ruling: { answers: ['Proceed (Recommended)'] } } })) process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.answered !== true || value.skipped !== false || value.requestId !== 10) process.exit(1);
if (value.cardsRemaining.length !== 0 || value.statusAfter !== 'working') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":10,\"answers\":{\"gate_ruling\":\"Keep current commit\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "answering an already-answered card was not reported as no longer pending"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('No pending request 10')) process.exit(1);
if (!value.error.message.includes('holds no pending card at all')) process.exit(1);
NODE
pass "fm-playbot-lanes: answer_thread_card answers the card once and reports a second attempt as already answered"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a persisted pending_input with no live card was not flagged as a false candidate"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.parked !== false || value.cards.length !== 0) process.exit(1);
if (value.warnings.length !== 1 || !value.warnings[0].includes('treat it as not parked')) process.exit(1);
NODE
pass "fm-playbot-lanes: get_thread_card contradicts a persisted pending_input that holds no live card"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_queued_messages\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "list_queued_messages did not separate queued from failed messages"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.queued.map(message => `${message.id}:${message.text}`).join(',') !== 'msg-1:First steer,msg-2:Superseding steer') process.exit(1);
if (value.sending.length !== 0 || value.failed.map(message => message.id).join(',') !== 'msg-0') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"messageId\":\"msg-1\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "drop_queued_message did not recall the superseded steer"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.outcome !== 'recalled' || value.recalled.id !== 'msg-1') process.exit(1);
if (value.queueAfter.queued.map(message => message.id).join(',') !== 'msg-2') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"messageId\":\"msg-1\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an already-delivered message was reported as an error instead of not-recallable"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
if (value.result.structuredContent.outcome !== 'not-recallable') process.exit(1);
NODE
pass "fm-playbot-lanes: queued messages are listable and one can be dropped instead of resent"

printf 'threads:getSnapshot\n' > "$FIXTURE_ROOT/ipc-missing"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a renamed Playbot channel did not fail loudly with the channel and version"
const value = JSON.parse(process.env.OUT);
if (!value.error) process.exit(1);
if (!value.error.message.includes("does not register the 'threads:getSnapshot' channel")) process.exit(1);
if (!value.error.message.includes('Playbot 0.95.0')) process.exit(1);
if (!value.error.message.includes('re-verify the channel names')) process.exit(1);
NODE
printf '0.99.0\n' > "$FIXTURE_ROOT/app-version"
printf 'threads:recallMessage\n' > "$FIXTURE_ROOT/ipc-missing"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"messageId\":\"msg-2\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a missing recall channel did not name the upgraded Playbot version"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('Playbot 0.99.0')) process.exit(1);
if (!value.error.message.includes("does not register the 'threads:recallMessage' channel")) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-missing" "$FIXTURE_ROOT/app-version"
printf 'userInputRequests\n' > "$FIXTURE_ROOT/snapshot-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a changed snapshot shape was not refused by name"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('without userInputRequests')) process.exit(1);
if (!value.error.message.includes('re-verify the snapshot shape')) process.exit(1);
NODE
printf 'userInputRequests:null\n' > "$FIXTURE_ROOT/snapshot-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a null card projection read as no card instead of refusing by name"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('without userInputRequests')) process.exit(1);
if (!value.error.message.includes('re-verify the snapshot shape')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/snapshot-drop-key"
pass "fm-playbot-lanes: a renamed channel or changed snapshot shape refuses and names what is missing"

# serve is one long-lived process, so a single unreadable version read must not
# pin the provenance stamp to null for the rest of its life - neither when the
# read fails nor when it resolves carrying no version string.
printf 'yes\n' > "$FIXTURE_ROOT/metadata-flaky"
card_request_one="{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}"
card_request_two="{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}"
out=$(printf '%s\n%s\n' "$card_request_one" "$card_request_two" | node --no-warnings "$SCRIPT" serve)
OUT="$out" node --no-warnings <<'NODE' || fail "a transient version read failure was cached for the life of the server process"
const responses = process.env.OUT.trim().split('\n').filter(Boolean).map(line => JSON.parse(line));
if (responses.length !== 2) process.exit(1);
const first = responses.find(response => response.id === 1);
const second = responses.find(response => response.id === 2);
if (first.error || second.error) process.exit(1);
if (first.result.structuredContent.playbot.version !== null) process.exit(1);
if (second.result.structuredContent.playbot.version !== '0.95.0') process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/metadata-flaky"
printf 'yes\n' > "$FIXTURE_ROOT/metadata-versionless"
out=$(printf '%s\n%s\n' "$card_request_one" "$card_request_two" | node --no-warnings "$SCRIPT" serve)
OUT="$out" node --no-warnings <<'NODE' || fail "a version read that resolved without a version string was cached for the life of the server process"
const responses = process.env.OUT.trim().split('\n').filter(Boolean).map(line => JSON.parse(line));
if (responses.length !== 2) process.exit(1);
const first = responses.find(response => response.id === 1);
const second = responses.find(response => response.id === 2);
if (first.error || second.error) process.exit(1);
if (first.result.structuredContent.playbot.version !== null) process.exit(1);
if (second.result.structuredContent.playbot.version !== '0.95.0') process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/metadata-versionless"
pass "fm-playbot-lanes: a version read that failed or carried no version recovers instead of sticking at unreadable"

# ---------------------------------------------------------------------------
# Delivery verdicts: a message Playbot only holds must never read as delivered.
# ---------------------------------------------------------------------------

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Held steer\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "a send onto an existing queue was not reported as held"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (value.thread.id !== 'chat-worker-alt') process.exit(1);
if (value.delivery.state !== 'queued') process.exit(1);
if (!value.delivery.messageId || value.delivery.queuedTotal !== 2 || value.delivery.queuedAhead !== 1) process.exit(1);
if (!value.delivery.note.includes('has not seen it')) process.exit(1);
if (!value.delivery.note.includes('Do not resend')) process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:send') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Live steer\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a dispatched send was not reported as in flight"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'sending' || !value.delivery.messageId || value.delivery.queuedTotal !== 0) process.exit(1);
if (value.delivery.note !== undefined) process.exit(1);
NODE
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Accepted steer\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an accepted send was not reported as delivered"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'delivered') process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/send-reconciles"
pass "fm-playbot-lanes: send_message reports held, in-flight, and delivered separately"

# force=true uses Playbot's own exact-message steering action only after the
# ordinary send response proves that specific message is held. The response
# snapshot must then mark that same id as steering before the MCP reports it as
# such. No selected chat or workspace participates in either lookup or action.
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')
OUT="$out" node --no-warnings <<'NODE' || fail "the steering surfaces did not advertise the explicit force flag"
const tools = JSON.parse(process.env.OUT).result.tools;
for (const name of ['send_message', 'dispatch']) {
  const tool = tools.find(candidate => candidate.name === name);
  if (!tool || tool.inputSchema.properties.force?.type !== 'boolean') process.exit(1);
  if (tool.inputSchema.properties.force.default !== false) process.exit(1);
}
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Immediate steer\",\"force\":true}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "force=true did not promote the exact held message into the active turn"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:steerMessage') process.exit(1);
if (calls[0].payload.threadId !== 'chat-worker-alt' || calls[1].payload.threadId !== 'chat-worker-alt') process.exit(1);
if (calls[0].payload.text !== 'Immediate steer' || calls[1].payload.messageId !== value.delivery.messageId) process.exit(1);
if (value.thread.id !== 'chat-worker-alt' || value.thread.workspaceId !== 'ws-worker-alt') process.exit(1);
if (value.delivery.state !== 'steering' || value.force.state !== 'applied') process.exit(1);
if (value.force.mechanism !== 'threads:steerMessage' || value.force.activeTurn !== 'continues') process.exit(1);
if (!value.force.evidence.includes('steering=true')) process.exit(1);
if (calls.some(call => ['threads:setActiveThread', 'workspace:select', 'threads:stop', 'threads:archiveThread'].includes(call.channel))) process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Immediate dispatch steer\",\"force\":true}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "dispatch did not expose the same force semantics for an existing busy thread"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:steerMessage') process.exit(1);
if (calls.some(call => call.channel === 'threads:launch')) process.exit(1);
if (calls[1].payload.messageId !== value.delivery.messageId) process.exit(1);
if (value.thread.id !== 'chat-worker-alt' || value.delivery.state !== 'steering') process.exit(1);
if (value.force.state !== 'applied' || value.supervision.mode !== 'poll') process.exit(1);
NODE
pass "fm-playbot-lanes: force steers the exact queued message without interrupting or retargeting another chat"

for failure_phase in send steer; do
  printf '%s\n' "$failure_phase" > "$FIXTURE_ROOT/refresh-failure"
  rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
  out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"$failure_phase refresh failure\",\"force\":true}}}")
  rm -f "$FIXTURE_ROOT/refresh-failure"
  FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET archived = 0 WHERE id = ?').run('chat-worker-alt');
db.close();
NODE
  OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "a $failure_phase-time local refresh prevented or hid exact-message steering"
const fs = require('node:fs');
const response = JSON.parse(process.env.OUT);
const value = response.result?.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (!value || response.error) process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:steerMessage') process.exit(1);
if (calls[1].payload.messageId !== value.delivery.messageId) process.exit(1);
if (value.thread.id !== 'chat-worker-alt' || value.thread.workspaceId !== 'ws-worker-alt') process.exit(1);
if (value.delivery.state !== 'steering' || value.force.state !== 'applied') process.exit(1);
NODE
done
pass "fm-playbot-lanes: local refresh failures cannot prevent or hide exact-message steering"

# A force action happens after Playbot has accepted the ordinary send. If the
# steering response cannot be observed, the result must remain unknown rather
# than claiming either immediate steering or ordinary delivery.
printf 'threads:steerMessage\n' > "$FIXTURE_ROOT/ipc-missing"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Unconfirmed force\",\"force\":true}}}")
rm -f "$FIXTURE_ROOT/ipc-missing"
OUT="$out" node --no-warnings <<'NODE' || fail "an unconfirmed force response was reported as delivered"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'unknown' || value.force.state !== 'unknown') process.exit(1);
if (!value.force.reason.includes("No handler registered for 'threads:steerMessage'")) process.exit(1);
if (!value.delivery.note.includes('Immediate steering is unconfirmed')) process.exit(1);
NODE

for response_mode in omit substitute; do
  printf '%s\n' "$response_mode" > "$FIXTURE_ROOT/steer-response"
  rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
  out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"$response_mode force evidence\",\"force\":true}}}")
  OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "force with a $response_mode exact message id was reported as delivered"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:send,threads:steerMessage') process.exit(1);
if (!value.delivery.messageId || calls[1].payload.messageId !== value.delivery.messageId) process.exit(1);
if (value.delivery.state !== 'unknown' || value.force.state !== 'not-applied') process.exit(1);
if (!value.delivery.note.includes('exact queued message id')) process.exit(1);
if (!value.force.evidence.includes('did not contain the exact queued message id')) process.exit(1);
NODE
done
rm -f "$FIXTURE_ROOT/steer-response"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Idless force\",\"force\":true}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "force guessed at a held message Playbot returned without an exact id"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (value.delivery.state !== 'queued' || value.delivery.messageId !== null) process.exit(1);
if (value.force.state !== 'not-applied' || !value.force.reason.includes('no exact queued message id')) process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:send') process.exit(1);
NODE
pass "fm-playbot-lanes: force never claims delivery without Playbot confirmation"

# A send snapshot that IS returned but has lost the queue projection is a
# renamed shape, not a legacy Playbot, so it must refuse by name instead of
# masquerading as an unconfirmed send forever.
printf 'pendingMessages\n' > "$FIXTURE_ROOT/send-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Unreadable steer\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a send snapshot missing the queue projection degraded quietly instead of naming the field"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('without pendingMessages')) process.exit(1);
if (!value.error.message.includes('Playbot 0.95.0')) process.exit(1);
if (!value.error.message.includes('re-verify the snapshot shape')) process.exit(1);
NODE
printf 'pendingMessages:null\n' > "$FIXTURE_ROOT/send-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Unreadable null steer\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a null queue projection was reported as delivered instead of refusing by name"
const value = JSON.parse(process.env.OUT);
if (value.result) process.exit(1);
if (!value.error || !value.error.message.includes('without pendingMessages')) process.exit(1);
if (!value.error.message.includes('re-verify the snapshot shape')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/send-drop-key"
pass "fm-playbot-lanes: a send snapshot whose queue projection is missing or unreadable refuses by name"

# That refusal lands AFTER Playbot accepted the send, so dispatch must not read
# it as a failed send: the task may already be with the worker, and an inactive
# lane silently loses every later wake for it. Only a send that never reached
# Playbot may tear the lane down. Both halves drive the same lane, so the only
# difference between them is where the failure happened.
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
alt_lane=$(OUT="$out" node -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.lane.id)')
[ -n "$alt_lane" ] || fail "could not register a lane onto the parked worker"

printf 'pendingMessages\n' > "$FIXTURE_ROOT/send-drop-key"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Unreadable dispatch\"}}}")
rm -f "$FIXTURE_ROOT/send-drop-key"
OUT="$out" LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$alt_lane.json" node --no-warnings <<'NODE' || fail "an unreadable verdict on an accepted send tore the dispatch lane down"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('without pendingMessages')) process.exit(1);
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.active !== true || route.error !== undefined) process.exit(1);
NODE
pass "fm-playbot-lanes: an unreadable verdict refuses without deactivating the lane it was dispatched on"

printf 'threads:send\n' > "$FIXTURE_ROOT/ipc-missing"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Undelivered dispatch\"}}}")
rm -f "$FIXTURE_ROOT/ipc-missing"
OUT="$out" LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$alt_lane.json" node --no-warnings <<'NODE' || fail "a dispatch whose send never reached Playbot left the lane active"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes("No handler registered for 'threads:send'")) process.exit(1);
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.active !== false) process.exit(1);
if (!String(route.error).includes("threads:send")) process.exit(1);
NODE
pass "fm-playbot-lanes: a dispatch whose send never reached Playbot deactivates the lane"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Held task\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch reported a task Playbot is only holding as delivered"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.thread.id !== 'chat-worker-alt') process.exit(1);
if (value.delivery.state !== 'queued') process.exit(1);
if (value.supervision.tools.join(',') !== 'get_thread_status,read_thread,get_thread_card') process.exit(1);
NODE
pass "fm-playbot-lanes: dispatch onto a parked worker reports the task as held, not delivered"

printf 'legacy\n' > "$FIXTURE_ROOT/ipc-mode"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Unconfirmed steer\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a send with no snapshot back was reported as delivered instead of unconfirmed"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'unknown' || value.delivery.messageId !== null) process.exit(1);
if (!value.delivery.note.includes('delivery is unconfirmed')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\",\"message\":\"Unconfirmed legacy force\",\"force\":true}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "force on a Playbot with no send snapshot guessed that a queued message existed"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (value.delivery.state !== 'unknown' || value.force.state !== 'unknown') process.exit(1);
if (!value.force.evidence.includes('no exact queued message was available')) process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:send') process.exit(1);
NODE
printf 'modern\n' > "$FIXTURE_ROOT/ipc-mode"
pass "fm-playbot-lanes: a Playbot that returns no send snapshot leaves delivery explicitly unconfirmed"

# ---------------------------------------------------------------------------
# The persisted queue count: an unreadable ledger must never read as empty.
# ---------------------------------------------------------------------------

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const update = db.prepare('UPDATE workspace_threads SET pending_queue_json = ? WHERE id = ?');
update.run(JSON.stringify({ messages: [{ id: 'held-1', text: 'First steer' }, { id: 'held-2', text: 'Second steer' }] }), 'chat-worker');
update.run(JSON.stringify({ queueVersion: 2, entries: [{ id: 'held-1' }] }), 'chat-controller');
update.run(JSON.stringify({ messages: [] }), 'chat-worker-alt');
db.close();
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$worker_json,\"thread\":\"Greeting\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a recognized two-message ledger was not counted"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
if (value.result.structuredContent.thread.queuedCount !== 2) process.exit(1);
if (!value.result.structuredContent.freshness.current) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":\"firstmate\",\"thread\":\"Firstmate\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an unrecognized queue ledger was reported as an empty queue"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
if (value.result.structuredContent.thread.queuedCount !== null) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_status\",\"arguments\":{\"landingBranch\":\"main\",\"project\":$worker_json,\"thread\":\"chat-worker-alt\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an empty ledger was not counted as zero"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
if (value.result.structuredContent.thread.queuedCount !== 0) process.exit(1);
NODE
pass "fm-playbot-lanes: an unreadable persisted queue reads as unknown, never as empty"

# ---------------------------------------------------------------------------
# Answering: verbatim values, partial answers, and an in-flight response.
# ---------------------------------------------------------------------------

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const file = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const store = JSON.parse(fs.readFileSync(file, 'utf8'));
// A two-question card whose first option label carries surrounding whitespace,
// and whose request Playbot already has a response in flight for.
store['chat-worker-alt'] = {
  threadId: 'chat-worker-alt',
  phase: { kind: 'prompting', threadId: 'worker-alt-session', turnId: 'turn-alt-2' },
  agentStatus: 'pending_input',
  userInputRequests: [{
    id: 11,
    method: 'item/tool/requestUserInput',
    params: {
      threadId: 'worker-alt-session',
      turnId: 'turn-alt-2',
      itemId: 'call_alt_2',
      questions: [
        { id: 'payout', header: 'Payout', question: 'Keep it?', isOther: false, isSecret: false,
          options: [{ label: '  Keep 0.0 (Recommended)  ', description: 'Padded on purpose.' }, { label: 'Fix now', description: '' }] },
        { id: 'comments', header: 'Comments', question: 'Where?', isOther: false, isSecret: false,
          options: [{ label: 'Block', description: '' }, { label: 'Inline', description: '' }] },
      ],
    },
  }],
  approvalRequests: [],
  mcpElicitationRequests: [],
  respondingRequestIds: [11],
  pendingMessages: [],
  outboundMessages: [],
};
fs.writeFileSync(file, `${JSON.stringify(store, null, 2)}\n`);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":11,\"answers\":{\"payout\":\"  Keep 0.0 (Recommended)  \"}}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "a partial answer with a padded option label was not sent verbatim and reported as partial"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const respond = calls.filter(call => call.channel === 'threads:respondToUserInput');
if (respond.length !== 1) process.exit(1);
// Playbot uses the option label as the answer value, so the padding must survive.
if (JSON.stringify(respond[0].payload.response) !== JSON.stringify({ answers: { payout: { answers: ['  Keep 0.0 (Recommended)  '] } } })) process.exit(1);
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.answered !== true || value.partial !== true) process.exit(1);
if (value.answeredQuestions.join(',') !== 'payout') process.exit(1);
if (value.unansweredQuestions.join(',') !== 'comments') process.exit(1);
if (value.alreadyResponding !== true) process.exit(1);
if (!value.warnings.some(warning => warning.includes('response in flight'))) process.exit(1);
if (!value.warnings.some(warning => warning.includes('Partial answer'))) process.exit(1);
NODE
pass "fm-playbot-lanes: a partial answer sends its option label verbatim and reports what went unanswered"

# ---------------------------------------------------------------------------
# A write that already succeeded must never be reported as a failure, and the
# snapshot Playbot returns with it must never read as an empty queue or a
# cleared card when that projection is unreadable.
# ---------------------------------------------------------------------------

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const file = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const store = JSON.parse(fs.readFileSync(file, 'utf8'));
store['chat-worker-alt'] = {
  threadId: 'chat-worker-alt',
  phase: { kind: 'prompting', threadId: 'worker-alt-session', turnId: 'turn-alt-3' },
  agentStatus: 'pending_input',
  userInputRequests: [{
    id: 12,
    method: 'item/tool/requestUserInput',
    params: {
      threadId: 'worker-alt-session',
      turnId: 'turn-alt-3',
      itemId: 'call_alt_3',
      questions: [{ id: 'ruling', header: 'Ruling', question: 'Proceed?', isOther: false, isSecret: false,
        options: [{ label: 'Proceed', description: '' }] }],
    },
  }],
  approvalRequests: [],
  mcpElicitationRequests: [],
  respondingRequestIds: [],
  pendingMessages: [{ id: 'msg-9', text: 'Held steer to recall' }],
  outboundMessages: [],
};
fs.writeFileSync(file, `${JSON.stringify(store, null, 2)}\n`);
NODE

printf 'pendingMessages:null\n' > "$FIXTURE_ROOT/after-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"messageId\":\"msg-9\"}}}")
rm -f "$FIXTURE_ROOT/after-drop-key"
OUT="$out" node --no-warnings <<'NODE' || fail "a recall that succeeded reported an unreadable queue as empty or failed outright"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const result = value.result.structuredContent;
if (result.outcome !== 'recalled' || result.recalled.id !== 'msg-9') process.exit(1);
if (result.queueAfter.queued !== null) process.exit(1);
if (!Array.isArray(result.queueAfter.sending) || !Array.isArray(result.queueAfter.failed)) process.exit(1);
if (!result.warnings.some(warning => warning.includes('pendingMessages'))) process.exit(1);
if (!result.warnings.some(warning => warning.includes('null rather than empty'))) process.exit(1);
NODE

printf 'userInputRequests:null\n' > "$FIXTURE_ROOT/after-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":12,\"answers\":{\"ruling\":\"Proceed\"}}}}")
rm -f "$FIXTURE_ROOT/after-drop-key"
OUT="$out" node --no-warnings <<'NODE' || fail "an answer that succeeded reported an unreadable card projection as cleared or failed outright"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const result = value.result.structuredContent;
if (result.answered !== true || result.requestId !== 12) process.exit(1);
if (result.cardsRemaining !== null) process.exit(1);
if (!result.warnings.some(warning => warning.includes('userInputRequests'))) process.exit(1);
if (!result.warnings.some(warning => warning.includes('cardsRemaining is null rather than empty'))) process.exit(1);
NODE
pass "fm-playbot-lanes: a completed answer or recall reports an unreadable projection as null, never as empty"

# A recall Playbot did NOT apply must not be warned about as if it had been, and
# an unreadable projection must still not read as empty on that path either.
printf 'pendingMessages:null\n' > "$FIXTURE_ROOT/after-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"messageId\":\"msg-9\"}}}")
rm -f "$FIXTURE_ROOT/after-drop-key"
OUT="$out" node --no-warnings <<'NODE' || fail "a recall Playbot never applied was warned about as applied"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const result = value.result.structuredContent;
if (result.outcome !== 'not-recallable' || result.recalled !== null) process.exit(1);
if (result.queueAfter.queued !== null) process.exit(1);
if (result.warnings.length !== 1) process.exit(1);
if (result.warnings.some(warning => warning.includes('The recall was applied'))) process.exit(1);
if (!result.warnings[0].includes('NOT applied')) process.exit(1);
if (!result.warnings[0].includes('not-recallable')) process.exit(1);
if (!result.warnings[0].includes('pendingMessages')) process.exit(1);
NODE

# An unreadable respondingRequestIds alone leaves cardsRemaining populated and
# correct, so nothing may claim it is null: each card reports responding: null.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const file = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const store = JSON.parse(fs.readFileSync(file, 'utf8'));
store['chat-worker-alt'] = {
  threadId: 'chat-worker-alt',
  phase: { kind: 'prompting', threadId: 'worker-alt-session', turnId: 'turn-alt-4' },
  agentStatus: 'pending_input',
  userInputRequests: [{
    id: 13,
    method: 'item/tool/requestUserInput',
    params: {
      threadId: 'worker-alt-session',
      turnId: 'turn-alt-4',
      itemId: 'call_alt_4',
      questions: [{ id: 'ruling', header: 'Ruling', question: 'Proceed?', isOther: false, isSecret: false,
        options: [{ label: 'Proceed', description: '' }] }],
    },
  }],
  // Survives the answer, so cardsRemaining is populated afterwards.
  approvalRequests: [{
    id: 20,
    method: 'item/tool/requestApproval',
    params: { threadId: 'worker-alt-session', turnId: 'turn-alt-4', itemId: 'call_alt_5', questions: [] },
  }],
  mcpElicitationRequests: [],
  respondingRequestIds: [],
  pendingMessages: [],
  outboundMessages: [],
};
fs.writeFileSync(file, `${JSON.stringify(store, null, 2)}\n`);
NODE

printf 'respondingRequestIds:null\n' > "$FIXTURE_ROOT/after-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"requestId\":13,\"answers\":{\"ruling\":\"Proceed\"}}}}")
rm -f "$FIXTURE_ROOT/after-drop-key"
OUT="$out" node --no-warnings <<'NODE' || fail "a readable cardsRemaining was reported as null because a sibling projection was unreadable"
const value = JSON.parse(process.env.OUT);
if (value.error) process.exit(1);
const result = value.result.structuredContent;
if (result.answered !== true || result.requestId !== 13) process.exit(1);
if (!Array.isArray(result.cardsRemaining) || result.cardsRemaining.length !== 1) process.exit(1);
if (result.cardsRemaining[0].requestId !== 20 || result.cardsRemaining[0].kind !== 'approval') process.exit(1);
if (result.cardsRemaining.some(card => card.responding !== null)) process.exit(1);
if (result.warnings.some(warning => warning.includes('cardsRemaining is null'))) process.exit(1);
NODE
pass "fm-playbot-lanes: a post-action warning never contradicts the payload it ships with"

# ---------------------------------------------------------------------------
# The Stop-hook wake must not record a rejected wake as notified.
# ---------------------------------------------------------------------------

printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"thread\":\"Greeting\"}}}")
wake_lane=$(OUT="$out" node -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.lane.id)')
[ -n "$wake_lane" ] || fail "could not register a lane for the wake-delivery test"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-rollout.jsonl');
const at = '2026-07-29T12:05:00.000Z';
fs.appendFileSync(rollout, [
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'agent_message', message: 'THIRD ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-3', last_agent_message: 'THIRD ACK', completed_at: 1785326520, duration_ms: 100 } }),
].join('\n') + '\n');
NODE

rm -f "$PLAYBOT_LANES_STATE_DIR/last-hook-error.json"
printf 'yes\n' > "$FIXTURE_ROOT/send-fails"
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" ERR_FILE="$PLAYBOT_LANES_STATE_DIR/last-hook-error.json" node --no-warnings <<'NODE' || fail "a rejected lane wake was recorded as notified and left no trace"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
// Advancing this would suppress the retry forever, and nothing throws on a rejection.
if (route.lastNotifiedTurnId === 'turn-worker-3') process.exit(1);
const error = JSON.parse(fs.readFileSync(process.env.ERR_FILE, 'utf8'));
if (error.turnId !== 'turn-worker-3' || error.delivery.state !== 'failed') process.exit(1);
if (!error.error.includes('Playbot rejected the lane wake')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/send-fails"
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" node --no-warnings <<'NODE' || fail "the retried wake did not land once Playbot accepted it"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId !== 'turn-worker-3') process.exit(1);
if (route.lastNotifiedDelivery !== 'sending' && route.lastNotifiedDelivery !== 'delivered') process.exit(1);
NODE
pass "fm-playbot-lanes: a rejected lane wake stays eligible for retry and is recorded, then lands on retry"

# An accepted send whose verdict cannot be read is NOT a rejected send: Playbot
# has the message. Leaving the turn unnotified would resend the identical wake on
# the next hook run and grow the very invisible queue this surface exposes, so
# the wake counts as notified and the unreadable verdict is recorded instead.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-rollout.jsonl');
const at = '2026-07-29T12:06:00.000Z';
fs.appendFileSync(rollout, [
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'agent_message', message: 'FOURTH ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-4', last_agent_message: 'FOURTH ACK', completed_at: 1785326580, duration_ms: 100 } }),
].join('\n') + '\n');
NODE

rm -f "$PLAYBOT_LANES_STATE_DIR/last-hook-error.json"
printf 'pendingMessages\n' > "$FIXTURE_ROOT/send-drop-key"
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
rm -f "$FIXTURE_ROOT/send-drop-key"
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" ERR_FILE="$PLAYBOT_LANES_STATE_DIR/last-hook-error.json" node --no-warnings <<'NODE' || fail "an accepted wake with an unreadable verdict was left eligible for a duplicate resend"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId !== 'turn-worker-4') process.exit(1);
if (route.lastNotifiedDelivery !== 'unreadable' || !route.lastNotifiedError) process.exit(1);
const error = JSON.parse(fs.readFileSync(process.env.ERR_FILE, 'utf8'));
if (error.turnId !== 'turn-worker-4' || error.sendReachedPlaybot !== true) process.exit(1);
NODE
# Re-running the hook must not send that wake a second time.
before=$(cksum "$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json")
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
after=$(cksum "$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json")
[ "$before" = "$after" ] || fail "an accepted-but-unreadable wake was resent on the next hook run"
pass "fm-playbot-lanes: an accepted wake with an unreadable verdict counts as notified and is never resent"

# An "unknown" verdict means opposite things on the two Playbot generations, and
# the wake is classified with the chat-creation detection the adapter already has.
# On a Playbot whose send path CAN report a verdict, no snapshot back is a real
# anomaly, and advancing the turn would lose the wake silently; on a pre-0.94
# Playbot threads:send returns nothing by design, so unknown carries no
# information and the wake must still land. The same turn drives both halves, so
# the only difference between them is the Playbot generation.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-rollout.jsonl');
const at = '2026-07-29T12:07:00.000Z';
fs.appendFileSync(rollout, [
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'agent_message', message: 'FIFTH ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-5', last_agent_message: 'FIFTH ACK', completed_at: 1785326640, duration_ms: 100 } }),
].join('\n') + '\n');
NODE

rm -f "$PLAYBOT_LANES_STATE_DIR/last-hook-error.json"
printf 'yes\n' > "$FIXTURE_ROOT/send-non-object"
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
rm -f "$FIXTURE_ROOT/send-non-object"
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" ERR_FILE="$PLAYBOT_LANES_STATE_DIR/last-hook-error.json" node --no-warnings <<'NODE' || fail "an unconfirmed wake on a verdict-reporting Playbot was recorded as notified"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId === 'turn-worker-5') process.exit(1);
// The route still describes the previous turn's accepted-but-unreadable wake,
// untouched, so the next hook run resends this one.
if (route.lastNotifiedDelivery !== 'unreadable' || !route.lastNotifiedError) process.exit(1);
const error = JSON.parse(fs.readFileSync(process.env.ERR_FILE, 'utf8'));
if (error.turnId !== 'turn-worker-5' || error.delivery.state !== 'unknown') process.exit(1);
if (!error.error.includes('delivery is unconfirmed')) process.exit(1);
NODE
printf 'legacy\n' > "$FIXTURE_ROOT/ipc-mode"
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
printf 'modern\n' > "$FIXTURE_ROOT/ipc-mode"
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" node --no-warnings <<'NODE' || fail "a wake to a pre-0.94 Playbot was withheld because its send path cannot report a verdict"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId !== 'turn-worker-5' || route.lastNotifiedDelivery !== 'unknown') process.exit(1);
NODE
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" node --no-warnings <<'NODE' || fail "a successful wake still carried the previous notification's error"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedError !== undefined) process.exit(1);
NODE
pass "fm-playbot-lanes: an unconfirmed wake advances only on a Playbot whose send path cannot report a verdict"

# The detection that classifies an unknown verdict runs AFTER threads:send has
# returned, so a Playbot that accepts the capability probe - which the adapter
# refuses to guess from - must not turn a send that reached Playbot into a record
# claiming it never did. The conservative default still holds: an unclassifiable
# unknown does not advance.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-rollout.jsonl');
const at = '2026-07-29T12:08:00.000Z';
fs.appendFileSync(rollout, [
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'agent_message', message: 'SIXTH ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-6', last_agent_message: 'SIXTH ACK', completed_at: 1785326700, duration_ms: 100 } }),
].join('\n') + '\n');
NODE

rm -f "$PLAYBOT_LANES_STATE_DIR/last-hook-error.json"
printf 'yes\n' > "$FIXTURE_ROOT/send-non-object"
printf 'yes\n' > "$FIXTURE_ROOT/launch-accepts-probe"
printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
rm -f "$FIXTURE_ROOT/send-non-object" "$FIXTURE_ROOT/launch-accepts-probe"
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" ERR_FILE="$PLAYBOT_LANES_STATE_DIR/last-hook-error.json" node --no-warnings <<'NODE' || fail "a probe failure after a completed send was recorded as a send that never reached Playbot"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId === 'turn-worker-6') process.exit(1);
const error = JSON.parse(fs.readFileSync(process.env.ERR_FILE, 'utf8'));
if (error.turnId !== 'turn-worker-6') process.exit(1);
// The verdict the send DID produce has to be in the record, and nothing in it
// may claim the send never reached Playbot.
if (!error.delivery || error.delivery.state !== 'unknown') process.exit(1);
if (error.sendReachedPlaybot === false) process.exit(1);
if (!error.error.includes('capability probe')) process.exit(1);
NODE
pass "fm-playbot-lanes: a chat-creation probe that fails after the send does not mislabel the wake as undelivered"

# A routed worker is addressed by exact thread id, so it stays wakeable wherever
# its chat lives - including a project Playbot no longer marks active, which
# rowForSession already resolves the caller from. And a route that cannot be
# processed at all must not stop the routes behind it in the same hook run.
FIXTURE_ROOT="$FIXTURE_ROOT" PLAYBOT_LANES_STATE_DIR="$PLAYBOT_LANES_STATE_DIR" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-rollout.jsonl');
const at = '2026-07-29T12:09:00.000Z';
fs.appendFileSync(rollout, [
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'agent_message', message: 'SEVENTH ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: at, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-7', last_agent_message: 'SEVENTH ACK', completed_at: 1785326760, duration_ms: 100 } }),
].join('\n') + '\n');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE projects SET deletion_state = 'pending_deletion' WHERE id = ?").run('project-worker');
db.close();
// A persisted route, the adapter's own state file, pointing at a supervisor chat
// that no longer exists. It sorts ahead of the live lane, so a route the hook
// cannot process is reached first.
fs.writeFileSync(path.join(process.env.PLAYBOT_LANES_STATE_DIR, 'routes', 'lane-orphan-supervisor.json'), `${JSON.stringify({
  version: 1,
  id: 'lane-orphan-supervisor',
  active: true,
  supervisor: { id: 'chat-that-no-longer-exists' },
  worker: { id: 'chat-worker' },
  createdAt: at,
  updatedAt: '2030-01-01T00:00:00.000Z',
  lastNotifiedTurnId: null,
  lastNotifiedAt: null,
}, null, 2)}\n`);
NODE

printf '%s\n' '{"session_id":"worker-session","stop_hook_active":false}' \
  | node --no-warnings "$SCRIPT" hook-stop >/dev/null
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE projects SET deletion_state = 'active' WHERE id = ?").run('project-worker');
db.close();
NODE
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$wake_lane.json" ORPHAN="$PLAYBOT_LANES_STATE_DIR/routes/lane-orphan-supervisor.json" node --no-warnings <<'NODE' || fail "a worker outside an active project, behind an unprocessable route, lost its wake"
const fs = require('node:fs');
const route = JSON.parse(fs.readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.lastNotifiedTurnId !== 'turn-worker-7') process.exit(1);
if (route.lastNotifiedDelivery !== 'sending' && route.lastNotifiedDelivery !== 'delivered') process.exit(1);
const orphan = JSON.parse(fs.readFileSync(process.env.ORPHAN, 'utf8'));
if (orphan.lastNotifiedTurnId !== null) process.exit(1);
NODE
rm -f "$PLAYBOT_LANES_STATE_DIR/routes/lane-orphan-supervisor.json"
pass "fm-playbot-lanes: a worker in a project Playbot no longer marks active still wakes its supervisor"

# ---------------------------------------------------------------------------
# Dispatch arms the external-terminal caller's watcher poll itself.
#
# The defect being fixed is not a missing file: it is a real dispatch producing a
# worker with nothing watching it, because arming was the caller's discipline
# rather than the server's job. So these tests do not stop at "a file was
# written". They arm through a real dispatch, bind through the real
# bin/fm-check-register.sh, and then drive the REAL watcher over the armed check
# and assert it stays silent while the worker works and wakes when the worker
# parks - which is the only thing that proves supervision exists.
# ---------------------------------------------------------------------------

FM_HOME_FIXTURE="$FIXTURE_ROOT/fmhome"
mkdir -p "$FM_HOME_FIXTURE/state" "$FM_HOME_FIXTURE/data" "$FM_HOME_FIXTURE/config"
# The watcher's own non-executing legacy-check migration is a separate owner and
# is not under test here; its completion markers keep it out of the way.
printf '%s\n' fm-pr-check-migration-scan-v1 > "$FM_HOME_FIXTURE/state/.pr-check-migration-scan-v1"
printf '%s\n' fm-pr-check-migration-v1 > "$FM_HOME_FIXTURE/state/.pr-check-migration-v1"
chmod 0600 "$FM_HOME_FIXTURE/state/.pr-check-migration-scan-v1" "$FM_HOME_FIXTURE/state/.pr-check-migration-v1"

# Arming resolves state/ from the controller root and fm-check-register.sh from
# the tracked code root, so this fixture deliberately keeps them apart: the
# fixture home holds no bin/ at all, which is the secondmate-home shape.
home_dispatch() {  # <arguments-json>
  local task_id
  task_id=$(printf '%s\n' "$1" | sed -n 's/.*"taskId":"\([A-Za-z0-9._-]*\)".*/\1/p')
  if [ -n "$task_id" ] && [ "${FM_TEST_PRESERVE_TASK_IDENTITY:-0}" != 1 ] \
    && [ ! -e "$FM_HOME_FIXTURE/state/$task_id.meta" ]; then
    printf 'kind=ship\n' > "$FM_HOME_FIXTURE/state/$task_id.meta"
  fi
  PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" \
    rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":$(node -e 'process.stdout.write(JSON.stringify({engineDependent:false,...JSON.parse(process.argv[1])}))' "$1")}}"
}

# The marked lane pre-send check runs before Playbot sees a number-bearing brief.
fresh_reader_message=$(node -e 'process.stdout.write(JSON.stringify({project: JSON.parse(process.argv[1]), thread: "chat-worker-alt", message: "Execution contract: workspace=lane\n# Task\n## Captain\x27s intent\nUse small build numbers.\n## Firstmate spec\nUse +30 from another project.\n"}))' "$worker_json")
fresh_reader_calls_before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
fresh_reader_out=$(TYPESAFE_API_KEY='' home_dispatch "$fresh_reader_message")
OUT="$fresh_reader_out" node --no-warnings <<'NODE' || fail "marked lane fresh-reader refusal was missing: $fresh_reader_out"
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes("fresh-reader: refused") || !message.includes("key unavailable")) process.exit(1);
NODE
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" = "$fresh_reader_calls_before" ] \
  || fail "marked lane fresh-reader refusal still contacted Playbot"
pass "fm-playbot-lanes: marked number-bearing brief refuses before Playbot send when its reader is unavailable"

# Both read through their own owner rather than by inspecting the trust file's
# or the check's bytes here.
check_file_mode() {  # <path>
  bash -c '. "$1/bin/fm-pr-lib.sh"; fm_pr_file_mode "$2"' _ "$ROOT" "$1"
}

check_is_registered() {  # <task-id>
  bash -c '
    . "$1/bin/fm-pr-lib.sh"
    . "$1/bin/fm-check-lib.sh"
    fm_custom_check_registered "$2/state" "$3"
  ' _ "$ROOT" "$FM_HOME_FIXTURE" "$1"
}

pr_poll_is_valid() {  # <task-id>
  bash -c '
    . "$1/bin/fm-pr-lib.sh"
    fm_pr_poll_artifacts_valid "$2/state" "$3" "$1/bin/fm-pr-poll.sh"
  ' _ "$ROOT" "$FM_HOME_FIXTURE" "$1"
}

wait_for_file() {  # <path>
  local attempts=100
  while [ "$attempts" -gt 0 ]; do
    [ -e "$1" ] && return 0
    attempts=$((attempts - 1))
    sleep 0.05
  done
  return 1
}

orphan_publication_lock() {  # <state> <task-id>
  local state=$1 task_id=$2 fifo ready holder_pid attempts=100
  fifo="$FIXTURE_ROOT/$task_id.lock-input"
  ready="$FIXTURE_ROOT/$task_id.lock-ready"
  rm -f "$fifo" "$ready"
  mkfifo "$fifo" || return 1
  exec 9<> "$fifo"
  "$ROOT/bin/fm-check-publish-lock.sh" "$state" "$task_id" < "$fifo" > "$ready" &
  holder_pid=$!
  while ! grep -qx locked "$ready" 2>/dev/null; do
    kill -0 "$holder_pid" 2>/dev/null || {
      exec 9>&-
      rm -f "$fifo" "$ready"
      return 1
    }
    attempts=$((attempts - 1))
    if [ "$attempts" -le 0 ]; then
      kill "$holder_pid" 2>/dev/null || true
      wait "$holder_pid" 2>/dev/null || true
      exec 9>&-
      rm -f "$fifo" "$ready"
      return 1
    fi
    sleep 0.05
  done
  kill -9 "$holder_pid" 2>/dev/null || return 1
  wait "$holder_pid" 2>/dev/null || true
  exec 9>&-
  rm -f "$fifo" "$ready"
}

hold_publication_lock() {  # <state> <task-id>
  local state=$1 task_id=$2 attempts=100
  HELD_LOCK_FIFO="$FIXTURE_ROOT/$task_id.held-lock-input"
  HELD_LOCK_READY="$FIXTURE_ROOT/$task_id.held-lock-ready"
  rm -f "$HELD_LOCK_FIFO" "$HELD_LOCK_READY"
  mkfifo "$HELD_LOCK_FIFO" || return 1
  exec 8<> "$HELD_LOCK_FIFO"
  "$ROOT/bin/fm-check-publish-lock.sh" "$state" "$task_id" < "$HELD_LOCK_FIFO" > "$HELD_LOCK_READY" &
  HELD_LOCK_PID=$!
  while ! grep -qx locked "$HELD_LOCK_READY" 2>/dev/null; do
    kill -0 "$HELD_LOCK_PID" 2>/dev/null || return 1
    attempts=$((attempts - 1))
    [ "$attempts" -gt 0 ] || return 1
    sleep 0.05
  done
}

release_publication_lock() {
  printf 'release\n' >&8
  wait "$HELD_LOCK_PID" || return 1
  exec 8>&-
  rm -f "$HELD_LOCK_FIFO" "$HELD_LOCK_READY"
}

stage_pid_reused_publication_lock() {  # <state> <task-id>
  local state=$1 task_id=$2 lock owner
  orphan_publication_lock "$state" "$task_id" || return 1
  lock="$state/.$task_id.check-publish.lock"
  if [ -L "$lock" ]; then
    owner=$(readlink "$lock") || return 1
    case "$owner" in /*) ;; *) owner="${lock%/*}/$owner" ;; esac
  else
    owner=$(cat "$lock/owner" 2>/dev/null || true)
  fi
  [ -n "$owner" ] && [ -s "$owner/pid-identity" ] || return 1
  sleep 30 >/dev/null 2>&1 &
  PID_REUSE_PROCESS=$!
  printf '%s\n' "$PID_REUSE_PROCESS" > "$owner/pid"
}

set_thread_status() {  # <thread-id> <agent-status>
  FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$1" STATUS="$2" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const changed = db.prepare('UPDATE workspace_threads SET agent_status = ? WHERE id = ?').run(process.env.STATUS, process.env.THREAD);
db.close();
if (changed.changes !== 1) process.exit(1);
NODE
}

# A turn that Playbot ran and finished: the status lands back where it started
# and updated_at moves. Driving both is what separates a completed worker from
# one that never began, which is the whole difference the poll has to see.
set_thread_turn() {  # <thread-id> <agent-status> <updated-at>
  FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$1" STATUS="$2" UPDATED="$3" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const changed = db.prepare('UPDATE workspace_threads SET agent_status = ?, updated_at = ? WHERE id = ?')
  .run(process.env.STATUS, process.env.UPDATED, process.env.THREAD);
db.close();
if (changed.changes !== 1) process.exit(1);
NODE
}

# One bounded foreground run of the real watcher over this home. Echoes its
# output and returns its exit status, so a wake and a deliberate silence are
# told apart by the watcher itself rather than by re-implementing its sweep.
watch_once() {  # <seconds>
  local status=0
  FM_HOME="$FM_HOME_FIXTURE" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 \
    "$ROOT/bin/fm-watch-checkpoint.sh" --seconds "$1" 2>/dev/null || status=$?
  return "$status"
}

# Acknowledge one handled watcher cycle exactly as a session does, so the next
# checkpoint over the same home starts from a settled recovery generation
# instead of resurfacing the previous checkpoint's own downtime.
ack_watch_cycle() {
  local err sequence generation
  err="$FM_HOME_FIXTURE/state/.test-wake-drain.err"
  FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  dispose_claimed_wakes "$FM_HOME_FIXTURE/state" main || fail "fixture outcome recording failed"
  FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" \
    --recovery-generation "$generation" >/dev/null
}

# Run the watcher until it reports something other than its own restart. A
# checkpoint that was timed out leaves a downtime marker, so the next watcher
# resurfaces first; a session handles that and looks again, and so does this.
watch_for_wake() {  # <seconds> <output-file>
  local attempts=3
  while [ "$attempts" -gt 0 ]; do
    attempts=$((attempts - 1))
    watch_once "$1" > "$2" || return 1
    case "$(cat "$2")" in
      *rearm-resurface*) ack_watch_cycle || return 1 ;;
      *) return 0 ;;
    esac
  done
  return 1
}

# A failed backlog start must roll back only the provisional lane record, so
# retry can establish the paired task identity and transition before sending.
lane_rollback_original_home=$FM_HOME_FIXTURE
FM_HOME_FIXTURE="$FIXTURE_ROOT/lane-rollback-home"
mkdir -p "$FM_HOME_FIXTURE/state" "$FM_HOME_FIXTURE/data/fm-lane-rollback" "$FM_HOME_FIXTURE/config" "$FIXTURE_ROOT/lane-rollback-bin"
printf 'Rollback lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-rollback/brief.md"
tasks-axi add fm-lane-rollback "Lane backlog rollback" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage rollback lane"
cat > "$FIXTURE_ROOT/lane-rollback-bin/tasks-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = start ] && [ "${2:-}" = fm-lane-rollback ]; then
  printf 'injected lane backlog start failure\n' >&2
  exit 1
fi
exec "$FM_TEST_LANE_TASKS_AXI" "$@"
SH
chmod 0700 "$FIXTURE_ROOT/lane-rollback-bin/tasks-axi"
lane_rollback_ipc_before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 FM_TEST_LANE_TASKS_AXI="$(command -v tasks-axi)" \
  PATH="$FIXTURE_ROOT/lane-rollback-bin:$PATH" home_dispatch "{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Rollback lane task\",\"taskId\":\"fm-lane-rollback\",\"mode\":\"local-only\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "failed lane backlog transition was not reported: $out"
if (!JSON.parse(process.env.OUT).error?.message.includes('injected lane backlog start failure')) process.exit(1);
NODE
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-rollback.meta" "failed lane backlog commit retained provisional metadata"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-rollback.check.sh" "failed lane backlog commit armed a poll"
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" -eq "$lane_rollback_ipc_before" ] \
  || fail "failed lane backlog commit still sent the task"
tasks-axi show fm-lane-rollback --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-rollback-row.out" \
  || fail "could not read rollback lane backlog"
assert_grep 'state: queued' "$FIXTURE_ROOT/lane-rollback-row.out" "failed lane backlog commit changed its row"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Retry rollback lane task\",\"taskId\":\"fm-lane-rollback\",\"mode\":\"local-only\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "rollback lane retry did not arm: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
tasks-axi show fm-lane-rollback --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-rollback-row.out" \
  || fail "could not read retried lane backlog"
assert_grep 'state: in_flight' "$FIXTURE_ROOT/lane-rollback-row.out" "rollback lane retry did not commit its backlog start"
pass "fm-playbot-lanes: failed backlog commit rolls back its lane identity and retry starts supervision"
FM_HOME_FIXTURE=$lane_rollback_original_home

# A lane task's durable brief settles its open-question dependencies before
# dispatch, through the same bin/fm-open-questions-lib.sh gate as fm-spawn.sh.
lane_oq_original_home=$FM_HOME_FIXTURE
FM_HOME_FIXTURE="$FIXTURE_ROOT/lane-oq-home"
mkdir -p "$FM_HOME_FIXTURE/state" "$FM_HOME_FIXTURE/data" "$FM_HOME_FIXTURE/config"
lane_oq_worktree="$FIXTURE_ROOT/worker/.worktrees/alt"
mkdir -p "$lane_oq_worktree/docs"
printf -- '- **OQ-076 - reward settlement:** open\n- **OQ-159 - settlement transactions:** open\n' > "$lane_oq_worktree/docs/open-questions.md"
# shellcheck disable=SC2016 # Literal backticks are registry syntax.
printf -- '- worker-game [local-only] - the worker project at `%s` open-questions `docs/open-questions.md` (added 2026-01-01)\n' \
  "$FIXTURE_ROOT/worker" > "$FM_HOME_FIXTURE/data/projects.md"
lane_oq_today=$(date +%Y-%m-%d)
lane_oq_task() {  # <task-id> <brief-kind>
  mkdir -p "$FM_HOME_FIXTURE/data/$1"
  printf 'Lane open-question brief\nExecution contract: workspace=lane\n' > "$FM_HOME_FIXTURE/data/$1/brief.md"
  case "$2" in
    missing) ;;
    open) printf '\n# Open-question dependencies\nOpen-question register: docs/open-questions.md\nOpen question OQ-076: provisional default authorized %s: one item per success, expedition only\nOpen question OQ-159: open\n' "$lane_oq_today" >> "$FM_HOME_FIXTURE/data/$1/brief.md" ;;
    absent) printf '\n# Open-question dependencies\nOpen-question register: docs/open-questions.md\nOpen question OQ-074: resolved %s: rewards page\n' "$lane_oq_today" >> "$FM_HOME_FIXTURE/data/$1/brief.md" ;;
    settled) printf '\n# Open-question dependencies\nOpen-question register: docs/open-questions.md\nOpen question OQ-076: provisional default authorized %s: one item per success, expedition only\nOpen question OQ-159: resolved %s: settlement page\n' "$lane_oq_today" "$lane_oq_today" >> "$FM_HOME_FIXTURE/data/$1/brief.md" ;;
  esac
  tasks-axi add "$1" "Lane open questions $2" --kind ship --queue \
    --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage lane open-question task $1"
}
lane_oq_refusal() {  # <task-id> <expected-message> <label>
  local before result
  before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
  result=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Lane open-question task\",\"taskId\":\"$1\",\"mode\":\"local-only\"}")
  OUT="$result" EXPECTED="$2" node --no-warnings <<'NODE' || fail "$3 did not refuse with its cause: $result"
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes(process.env.EXPECTED)) process.exit(1);
NODE
  [ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" = "$before" ] || fail "$3 still contacted Playbot"
  assert_absent "$FM_HOME_FIXTURE/state/$1.meta" "$3 still recorded a lane identity"
  assert_absent "$FM_HOME_FIXTURE/state/$1.check.sh" "$3 still armed a poll"
  tasks-axi show "$1" --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-oq-row.out" \
    || fail "could not read $3 backlog row"
  assert_grep 'state: queued' "$FIXTURE_ROOT/lane-oq-row.out" "$3 moved its backlog row"
}
lane_oq_task fm-lane-oq-missing missing
lane_oq_refusal fm-lane-oq-missing "has no '# Open-question dependencies' section" "lane brief without the section"
lane_oq_task fm-lane-oq-open open
lane_oq_refusal fm-lane-oq-open "still-open design question(s): OQ-159;" "lane brief with a still-open question"
lane_oq_task fm-lane-oq-absent absent
lane_oq_refusal fm-lane-oq-absent "open question OQ-074 does not appear in register docs/open-questions.md" "lane brief naming a question absent from its register"
lane_oq_task fm-lane-oq-settled settled
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Lane open-question task\",\"taskId\":\"fm-lane-oq-settled\",\"mode\":\"local-only\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "settled lane open-question dependencies did not dispatch: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
# A project the registry declares no register for keeps its existing behavior.
: > "$FM_HOME_FIXTURE/data/projects.md"
lane_oq_task fm-lane-oq-plain missing
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Lane plain task\",\"taskId\":\"fm-lane-oq-plain\",\"mode\":\"local-only\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "an undeclared project's lane dispatch changed: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
rm -f "$lane_oq_worktree/docs/open-questions.md"
rmdir "$lane_oq_worktree/docs" 2>/dev/null || true
pass "fm-playbot-lanes: lane dispatch refuses unsettled open-question dependencies and accepts settled or undeclared ones"

# FrogPile's shape: the Playbot project root is a subdirectory of the registered
# clone, whose register path is relative to the repository top level.
lane_oq_repo="$FIXTURE_ROOT/oq-sub-repo"
git init --initial-branch=main "$lane_oq_repo" >/dev/null || fail "could not create the subdirectory-root repository"
mkdir -p "$lane_oq_repo/game/docs"
printf -- '- **OQ-076 - reward settlement:** open\n' > "$lane_oq_repo/game/docs/open-questions.md"
# shellcheck disable=SC2016 # Literal backticks are registry syntax.
printf -- '- sub-game [local-only] - the game in game/ of the repo at `%s` open-questions `game/docs/open-questions.md` (added 2026-01-01)\n' \
  "$lane_oq_repo" > "$FM_HOME_FIXTURE/data/projects.md"
lane_oq_db() {  # <insert|delete>
  FIXTURE_ROOT="$FIXTURE_ROOT" REPO="$lane_oq_repo" ACTION="$1" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = '2026-07-29T12:00:00.000Z';
if (process.env.ACTION === 'insert') {
  const root = path.join(process.env.REPO, 'game');
  db.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run('project-oq-sub', 'oq-sub-game', 'root-oq-sub', 'active', now, now);
  db.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)').run('repo-oq-sub', 'oq-sub-game', root, 'main');
  db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-oq-sub', 'project-oq-sub', 'repo-oq-sub', 0);
  db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)').run('ws-oq-sub', 'project-oq-sub', null, 'local', 1, 'active', now, now);
  db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)').run('ws-oq-sub', 'root-oq-sub', root, 'main');
  db.prepare(`INSERT INTO workspace_threads (id, workspace_id, title, position, is_active, session_id, approval_mode,
    plan_mode, ephemeral, draft_input, pending_queue_json, agent_status, has_unread, last_user_activity_at, created_at, updated_at, archived)
    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
    .run('chat-oq-sub', 'ws-oq-sub', 'Sub game', 0, 1, 'oq-sub-session', 'full-access', 0, 0, '', null, 'ready', 0, now, now, now, 0);
} else {
  db.prepare('DELETE FROM workspace_threads WHERE id = ?').run('chat-oq-sub');
  db.prepare('DELETE FROM workspace_roots WHERE workspace_id = ?').run('ws-oq-sub');
  db.prepare('DELETE FROM workspaces WHERE id = ?').run('ws-oq-sub');
  db.prepare('DELETE FROM project_roots WHERE id = ?').run('root-oq-sub');
  db.prepare('DELETE FROM repositories WHERE id = ?').run('repo-oq-sub');
  db.prepare('DELETE FROM projects WHERE id = ?').run('project-oq-sub');
}
db.close();
NODE
}
lane_oq_db insert || fail "could not register the subdirectory-root Playbot project"
lane_oq_sub_refusal() {  # <task-id> <expected-message> <label>
  local before result
  before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
  result=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":\"oq-sub-game\",\"thread\":\"chat-oq-sub\",\"message\":\"Sub game task\",\"taskId\":\"$1\",\"mode\":\"local-only\"}")
  OUT="$result" EXPECTED="$2" node --no-warnings <<'NODE' || fail "$3 did not refuse with its cause: $result"
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes(process.env.EXPECTED)) process.exit(1);
NODE
  [ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" = "$before" ] || fail "$3 still contacted Playbot"
  assert_absent "$FM_HOME_FIXTURE/state/$1.meta" "$3 still recorded a lane identity"
}
lane_oq_task fm-lane-oq-sub-missing missing
lane_oq_sub_refusal fm-lane-oq-sub-missing "has no '# Open-question dependencies' section" "subdirectory-root lane brief without the section"
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-oq-sub-absent"
printf 'Sub lane brief\n\n# Open-question dependencies\nOpen-question register: game/docs/open-questions.md\nOpen question OQ-074: resolved %s: rewards page\n' "$lane_oq_today" \
  > "$FM_HOME_FIXTURE/data/fm-lane-oq-sub-absent/brief.md"
tasks-axi add fm-lane-oq-sub-absent "Lane open questions sub absent" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage the subdirectory-root absent task"
lane_oq_sub_refusal fm-lane-oq-sub-absent "open question OQ-074 does not appear in register game/docs/open-questions.md" "subdirectory-root register check"
lane_oq_db delete || fail "could not remove the subdirectory-root Playbot project"
pass "fm-playbot-lanes: a Playbot root inside the registered clone matches its register at the repository top level"
FM_HOME_FIXTURE=$lane_oq_original_home

# Ordinary spawn metadata is append-only and need not satisfy lane-file
# exclusivity. Dispatch must preserve that existing task record byte for byte.
FM_HOME_FIXTURE="$FIXTURE_ROOT/lane-spawn-compat-home"
mkdir -p "$FM_HOME_FIXTURE/state"
printf 'kind=ship\nspawn_gen=spawn-compat\ndecisions_reviewed=0\ndecisions_reviewed=1\ndecision_keys=old\ndecision_keys=current\n' \
  > "$FM_HOME_FIXTURE/state/fm-lane-spawn-compat.meta"
ln "$FM_HOME_FIXTURE/state/fm-lane-spawn-compat.meta" "$FIXTURE_ROOT/spawn-compat.link"
lane_spawn_before=$(cat "$FM_HOME_FIXTURE/state/fm-lane-spawn-compat.meta")
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"thread\":\"chat-worker-alt\",\"message\":\"Existing spawn compatibility\",\"taskId\":\"fm-lane-spawn-compat\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "append-only ordinary spawn record prevented dispatch: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
[ "$(cat "$FM_HOME_FIXTURE/state/fm-lane-spawn-compat.meta")" = "$lane_spawn_before" ] \
  || fail "lane dispatch rewrote an existing spawn record"
pass "fm-playbot-lanes: append-only shared spawn metadata remains usable and byte-identical"
FM_HOME_FIXTURE=$lane_rollback_original_home

# PL-021: real terminal dispatch starts with a brief/backlog but no spawn meta.
original_fm_home=$FM_HOME_FIXTURE
FM_HOME_FIXTURE="$FIXTURE_ROOT/lane-task-home"
mkdir -p "$FM_HOME_FIXTURE/state" "$FM_HOME_FIXTURE/data/fm-lane-identity" "$FM_HOME_FIXTURE/config"
printf 'Lane task brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-identity/brief.md"
printf '%s\n' '{"rules":[{"id":"route","when":"lane task","use":{"surface":"playbot","model":"gpt-6-astra","effort":"medium"}}]}' > "$FM_HOME_FIXTURE/config/crew-dispatch.json"
tasks-axi add fm-lane-identity "Lane identity regression" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not create lane backlog fixture"
lane_engine_ipc_before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"engineDependent\":true,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-identity\"},\"title\":\"Lane engine refusal\",\"message\":\"Validate the engine\",\"taskId\":\"fm-lane-identity\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "lane identity bypassed the engine readiness refusal: $out"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('cannot target newWorkspace')) process.exit(1);
NODE
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" -eq "$lane_engine_ipc_before" ] \
  || fail "engine-refused lane dispatch contacted Playbot"
[ ! -e "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" ] \
  || fail "engine-refused dispatch created a lane identity"
tasks-axi show fm-lane-identity --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-engine-refused.out" \
  || fail "could not read engine-refused lane backlog"
assert_grep 'state: queued' "$FIXTURE_ROOT/lane-engine-refused.out" "engine-refused dispatch changed the lane backlog"
pass "fm-playbot-lanes: engine refusal precedes lane creation and leaves task identity untouched"
lane_engine_ipc_before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
mv "$FM_HOME_FIXTURE/config/crew-dispatch.json" "$FIXTURE_ROOT/saved-lane-dispatch.json"
ln -s "$FIXTURE_ROOT/missing-lane-dispatch.json" "$FM_HOME_FIXTURE/config/crew-dispatch.json"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-identity\"},\"message\":\"Do the lane task\",\"taskId\":\"fm-lane-identity\",\"mode\":\"no-mistakes\"}")
assert_contains "$out" 'routing launch refused' "broken dispatch config link bypassed lane routing"
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" -eq "$lane_engine_ipc_before" ] || fail "broken config contacted Playbot"
rm "$FM_HOME_FIXTURE/config/crew-dispatch.json"
mv "$FIXTURE_ROOT/saved-lane-dispatch.json" "$FM_HOME_FIXTURE/config/crew-dispatch.json"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-identity\"},\"message\":\"Do the lane task\",\"taskId\":\"fm-lane-identity\",\"mode\":\"no-mistakes\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"medium\"}")
assert_contains "$out" 'routing launch refused: refuse: invalid local input' "missing enrolled lane decision was not refused"
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" -eq "$lane_engine_ipc_before" ] || fail "missing decision contacted Playbot"
printf '%s\n' '{"status":"clear","rule":"route","routing_rule":"route","chosen":{"profile":{"surface":"playbot","model":"gpt-6-astra","effort":"medium"}}}' > "$FIXTURE_ROOT/lane-routing-result.json"
python3 "$ROOT/bin/fm-routing-decision.py" write --home "$FM_HOME_FIXTURE" --task fm-lane-identity --brief "$FM_HOME_FIXTURE/data/fm-lane-identity/brief.md" --config "$FM_HOME_FIXTURE/config/crew-dispatch.json" --record "$FM_HOME_FIXTURE/data/fm-lane-identity/routing-decision.json" --result "$FIXTURE_ROOT/lane-routing-result.json" || fail "could not write lane decision fixture"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-identity\"},\"message\":\"Do the lane task\",\"taskId\":\"fm-lane-identity\",\"mode\":\"no-mistakes\"}")
assert_contains "$out" 'profile differs from decision' "contradicting lane decision was not refused"
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" -eq "$lane_engine_ipc_before" ] || fail "contradicting decision contacted Playbot"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-identity\"},\"title\":\"Lane identity\",\"message\":\"Do the lane task\",\"taskId\":\"fm-lane-identity\",\"mode\":\"no-mistakes\",\"routingRule\":\"route\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"medium\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "PL-021: brief/backlog dispatch without metadata failed to arm: $out"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true) process.exit(1);
NODE
pass "fm-playbot-lanes: brief/backlog terminal dispatch creates a supervised task identity"
tasks-axi show fm-lane-identity --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-started.out" \
  || fail "could not read dispatched lane backlog"
assert_grep 'state: in_flight' "$FIXTURE_ROOT/lane-started.out" "lane identity did not move its queued task into flight"
lane_identity_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
lane_identity_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
META="$FM_HOME_FIXTURE/state/fm-lane-identity.meta" THREAD="$lane_identity_thread" WORKSPACE="$lane_identity_workspace" node <<'NODE' || fail "lane metadata did not bind the dispatched worker"
const fs = require('node:fs');
const meta = Object.fromEntries(fs.readFileSync(process.env.META, 'utf8').trim().split('\n').map(line => {
  const at = line.indexOf('='); return [line.slice(0, at), line.slice(at + 1)];
}));
if (meta.kind !== 'lane' || meta.playbot_thread !== process.env.THREAD || meta.playbot_workspace !== process.env.WORKSPACE) process.exit(1);
if (meta.landing_branch !== 'main' || !meta.spawn_gen || !fs.existsSync(meta.worktree)) process.exit(1);
if (meta.mode !== 'no-mistakes') process.exit(1);
if (meta.routing_rule !== 'route' || meta.routing_outcome !== 'clear-adhered') process.exit(1);
if (meta.routing_provider !== 'playbot' || meta.routing_harness !== 'playbot' || !/^\d+$/.test(meta.routing_started_at)) process.exit(1);
if (meta.routing_model !== 'gpt-6-astra' || meta.routing_effort !== 'medium' || !meta.routing_instance_id) process.exit(1);
NODE
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-owner"
printf 'Existing chat owner override brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-owner/brief.md"
tasks-axi add fm-lane-owner "Existing chat owner override" --kind ship --queue --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage owner override task"
printf '%s\n' '{"rules":[],"default":{"surface":"playbot","model":"gpt-6.2-sol","effort":"medium"}}' > "$FM_HOME_FIXTURE/config/crew-dispatch.json"
printf '%s\n' '{"status":"clear","rule":"default","routing_rule":"default","chosen":{"profile":{"surface":"playbot","model":"gpt-6.2-sol","effort":"medium"}}}' > "$FIXTURE_ROOT/lane-owner-result.json"
python3 "$ROOT/bin/fm-routing-decision.py" write --home "$FM_HOME_FIXTURE" --task fm-lane-owner --brief "$FM_HOME_FIXTURE/data/fm-lane-owner/brief.md" --config "$FM_HOME_FIXTURE/config/crew-dispatch.json" --record "$FM_HOME_FIXTURE/data/fm-lane-owner/routing-decision.json" --result "$FIXTURE_ROOT/lane-owner-result.json" || fail "could not write owner override decision"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"$lane_identity_thread\",\"message\":\"Continue existing chat with owner override\",\"taskId\":\"fm-lane-owner\",\"mode\":\"no-mistakes\",\"routingCategory\":\"owner\",\"routingReason\":\"owner selected the existing chat\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "existing Playbot chat owner override did not dispatch: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
assert_grep 'routing_outcome=owner-override' "$FM_HOME_FIXTURE/state/fm-lane-owner.meta" "existing chat owner override lacked outcome"
pass "fm-playbot-lanes: categorized owner override reaches an existing chat and records its decision"
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-off"
printf 'Existing chat resolver off brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-off/brief.md"
tasks-axi add fm-lane-off "Existing chat resolver off" --kind ship --queue --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage resolver-off task"
printf '%s\n' '{"status":"off","reason":"resolver disabled"}' > "$FIXTURE_ROOT/lane-off-result.json"
python3 "$ROOT/bin/fm-routing-decision.py" write --home "$FM_HOME_FIXTURE" --task fm-lane-off --brief "$FM_HOME_FIXTURE/data/fm-lane-off/brief.md" --config "$FM_HOME_FIXTURE/config/crew-dispatch.json" --record "$FM_HOME_FIXTURE/data/fm-lane-off/routing-decision.json" --result "$FIXTURE_ROOT/lane-off-result.json" || fail "could not write resolver-off decision"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"$lane_identity_thread\",\"message\":\"Continue existing chat after resolver off\",\"taskId\":\"fm-lane-off\",\"mode\":\"no-mistakes\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "existing Playbot chat resolver-off fallback did not dispatch: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
assert_grep 'routing_outcome=recorded-fallback' "$FM_HOME_FIXTURE/state/fm-lane-off.meta" "resolver-off lane lacked fallback outcome"
assert_grep 'routing_reason=resolver disabled' "$FM_HOME_FIXTURE/state/fm-lane-off.meta" "resolver-off lane lost fallback reason"
pass "fm-playbot-lanes: recorded resolver-off falls back on an existing chat with its reason"
if [ "${FM_PLAYBOT_ROUTING_ONLY:-0}" = 1 ]; then
  exit 0
fi
rm -f "$FM_HOME_FIXTURE/config/crew-dispatch.json"
mkdir -p "$FIXTURE_ROOT/lane-append-meta"
lane_append_meta="$FIXTURE_ROOT/lane-append-meta/fm-lane-identity.meta"
cp "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" "$lane_append_meta"
printf 'decisions_reviewed=0\ndecision_keys=old\ndecisions_reviewed=1\ndecision_keys=current\n' >> "$lane_append_meta"
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-state "$lane_append_meta" \
  > "$FIXTURE_ROOT/lane-append-state.out" 2>&1 || fail "lane reader rejected appended decision bookkeeping"
printf 'kind=lane\n' >> "$lane_append_meta"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-state "$lane_append_meta" \
    > "$FIXTURE_ROOT/lane-duplicate-identity.out" 2>&1; then
  fail "lane reader accepted a duplicate identity key"
fi
cp "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" "$lane_append_meta"
ln "$lane_append_meta" "$FIXTURE_ROOT/lane-shared.link"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-state "$lane_append_meta" \
    > "$FIXTURE_ROOT/lane-shared-state.out" 2>&1; then
  fail "lane reader accepted non-private lane metadata"
fi
rm "$FIXTURE_ROOT/lane-shared.link"
pass "fm-playbot-lanes: appended bookkeeping is accepted while lane identity remains unambiguous and private"
lane_identity_before=$(cat "$FM_HOME_FIXTURE/state/fm-lane-identity.meta")
# An earlier done declaration cannot retire a newly sent, unconfirmed task.
printf 'done: stale declaration before new delivery\n' > "$FM_HOME_FIXTURE/state/fm-lane-identity.status"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" > "$FIXTURE_ROOT/lane-unconfirmed.out" 2>&1; then
  fail "lane task cleanup accepted a newly dispatched task without delivery/completion evidence"
fi
crew=$(FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-crew-state.sh" fm-lane-identity)
case "$crew" in 'state: unknown'*'source: playbot'*) ;; *) fail "stale done hid unconfirmed lane delivery: $crew" ;; esac
mkdir -p "$FIXTURE_ROOT/lane-captured-meta"
cp "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" "$FIXTURE_ROOT/lane-captured-meta/fm-lane-identity.meta"
crew=$(FM_HOME="$FM_HOME_FIXTURE" FM_CREW_STATE_META_OVERRIDE="$FIXTURE_ROOT/lane-captured-meta/fm-lane-identity.meta" \
  "$ROOT/bin/fm-crew-state.sh" fm-lane-identity)
case "$crew" in 'state: unknown'*'source: playbot'*) ;; *) fail "captured metadata missed the live lane delivery record: $crew" ;; esac
rm "$FM_HOME_FIXTURE/state/fm-lane-identity.status"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Continue this lane task\",\"taskId\":\"fm-lane-identity\"}")
rm "$FIXTURE_ROOT/send-reconciles"
[ "$(cat "$FM_HOME_FIXTURE/state/fm-lane-identity.meta")" = "$lane_identity_before" ] \
  || fail "same-worker redispatch changed the lane incarnation"
OUT="$out" node --no-warnings <<'NODE' || fail "same-worker redispatch did not rearm the lane task"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true || value.supervision.rearmed !== true) process.exit(1);
NODE
[ "$(check_file_mode "$FM_HOME_FIXTURE/state/fm-lane-identity.meta")" = 600 ] || fail "lane metadata is not private"
printf 'done: stale completion before resumed work\n' > "$FM_HOME_FIXTURE/state/fm-lane-identity.status"
set_thread_turn "$lane_identity_thread" working 2099-08-25T11:00:00.000Z || fail "could not start identity worker"
crew=$(FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-crew-state.sh" fm-lane-identity)
case "$crew" in 'state: working'*'source: playbot'*) ;; *) fail "lane state did not read the live worker: $crew" ;; esac
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-identity > "$FIXTURE_ROOT/lane-active-teardown.out" 2>&1; then
  fail "lane teardown retired a working worker"
fi
assert_grep 'REFUSED' "$FIXTURE_ROOT/lane-active-teardown.out" "active lane teardown did not refuse clearly"
check_is_registered fm-lane-identity || fail "active lane teardown removed the supervision poll"
set_thread_turn "$lane_identity_thread" ready 2099-08-25T11:01:00.000Z || fail "could not stop identity worker"
rm "$FM_HOME_FIXTURE/state/fm-lane-identity.status"
crew=$(FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-crew-state.sh" fm-lane-identity)
case "$crew" in 'state: unknown'*'source: playbot'*) ;; *) fail "an idle chat was reported as task completion: $crew" ;; esac
printf 'done: lane work complete\n' > "$FM_HOME_FIXTURE/state/fm-lane-identity.status"
lane_identity_worktree=$(bash -c '. "$1/bin/fm-backend.sh"; fm_meta_get "$2" worktree' _ "$ROOT" "$FM_HOME_FIXTURE/state/fm-lane-identity.meta")
printf 'Uncommitted lane work\n' > "$lane_identity_worktree/uncommitted-lane.txt"
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-identity > "$FIXTURE_ROOT/lane-dirty-teardown.out" 2>&1; then
  fail "lane teardown retired uncommitted work"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-dirty-teardown.out" "dirty lane refusal did not name the landed-work gate"
check_is_registered fm-lane-identity || fail "dirty lane teardown removed supervision"
rm "$lane_identity_worktree/uncommitted-lane.txt"
lane_identity_head=$(git -C "$lane_identity_worktree" rev-parse HEAD)
git -C "$lane_identity_worktree" -c user.name=fixture -c user.email=fixture@example.invalid \
  commit --allow-empty -qm 'Unlanded lane fixture' || fail "could not stage unlanded lane commit"
lane_unlanded_commit=$(git -C "$lane_identity_worktree" rev-parse HEAD)
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-identity > "$FIXTURE_ROOT/lane-unlanded-teardown.out" 2>&1; then
  fail "lane teardown retired an unlanded commit"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-unlanded-teardown.out" "unlanded lane refusal did not name the landed-work gate"
git -C "$lane_identity_worktree" reset --hard -q "$lane_identity_head" || fail "could not restore the landed fixture"
crew=$(FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-crew-state.sh" fm-lane-identity)
case "$crew" in 'state: done'*'source: playbot'*) ;; *) fail "completed idle lane state was unavailable: $crew" ;; esac
cp "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" "$lane_append_meta"
printf 'landing_branch=missing-branch\nlanding_branch=main\n' >> "$lane_append_meta"
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$lane_append_meta" \
  > "$FIXTURE_ROOT/lane-append-landing.out" 2>&1 || fail "lane metadata did not use the last appended landing branch"
pass "fm-playbot-lanes: appended lane metadata uses the last bookkeeping value"
lane_ipc_before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-identity > "$FIXTURE_ROOT/lane-teardown.out" 2>&1 \
  || fail "lane task teardown failed: $(cat "$FIXTURE_ROOT/lane-teardown.out")"
for suffix in meta check.sh check-trust lane-poll; do
  assert_absent "$FM_HOME_FIXTURE/state/fm-lane-identity.$suffix" "lane teardown stranded $suffix"
done
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" = "$lane_ipc_before" ] || fail "lane teardown invoked Playbot IPC"
tasks-axi show fm-lane-identity --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-backlog.out" \
  || fail "could not read retired lane backlog"
assert_grep 'state: done' "$FIXTURE_ROOT/lane-backlog.out" "lane teardown did not close its backlog row"
assert_grep 'Lane task brief' "$FM_HOME_FIXTURE/data/fm-lane-identity/brief.md" "lane teardown removed its durable brief"
# A completed backlog row cannot recreate an identity after teardown.
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Late duplicate dispatch\",\"taskId\":\"fm-lane-identity\"}")
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-identity.meta" "late dispatch recreated a retired identity"
OUT="$out" node --no-warnings <<'NODE' || fail "retired lane dispatch did not fail closed"
if (!JSON.parse(process.env.OUT).error?.message.includes("backlog item is done, not queued or in flight")) process.exit(1);
NODE
pass "fm-playbot-lanes: lane state and teardown share the dispatched identity and preserve Playbot work"

# The controller's manual backlog posture applies to both dispatch and cleanup.
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-manual"
printf 'Manual lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-manual/brief.md"
tasks-axi add fm-lane-manual "Manual lane backlog" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage manual lane backlog"
printf 'manual\n' > "$FM_HOME_FIXTURE/config/backlog-backend"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
printf '2099-08-25T12:00:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Manual backlog task\",\"taskId\":\"fm-lane-manual\",\"mode\":\"local-only\"}")
rm "$FIXTURE_ROOT/send-reconciles" "$FIXTURE_ROOT/send-accepted-at"
OUT="$out" node --no-warnings <<'NODE' || fail "manual backlog posture prevented lane supervision"
if (JSON.parse(process.env.OUT).result.structuredContent.supervision.armed !== true) process.exit(1);
NODE
tasks-axi show fm-lane-manual --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-manual.out" \
  || fail "could not read manual lane backlog"
assert_grep 'state: queued' "$FIXTURE_ROOT/lane-manual.out" "lane dispatch ignored the manual backlog posture"
set_thread_turn "$lane_identity_thread" working 2099-08-25T12:01:00.000Z || fail "could not run the manual lane"
set_thread_turn "$lane_identity_thread" ready 2099-08-25T12:02:00.000Z || fail "could not finish the manual lane"
printf 'done: manual lane complete\n' > "$FM_HOME_FIXTURE/state/fm-lane-manual.status"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-manual > "$FIXTURE_ROOT/lane-manual-teardown.out" 2>&1 \
  || fail "manual lane record teardown failed: $(cat "$FIXTURE_ROOT/lane-manual-teardown.out")"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-manual.meta" "manual lane teardown retained its task identity"
tasks-axi show fm-lane-manual --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-manual.out" \
  || fail "could not read manual lane backlog after cleanup"
assert_grep 'state: queued' "$FIXTURE_ROOT/lane-manual.out" "lane teardown ignored the manual backlog posture"
pass "fm-playbot-lanes: lane dispatch and teardown preserve manual backlog ownership"

mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-via"
printf 'Lane commit proof brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-via/brief.md"
tasks-axi add fm-lane-via "Lane landed outside Playbot" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage commit-proof lane backlog"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
printf '2099-08-25T12:03:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Commit-proof lane task\",\"taskId\":\"fm-lane-via\",\"mode\":\"local-only\"}")
rm "$FIXTURE_ROOT/send-reconciles" "$FIXTURE_ROOT/send-accepted-at"
OUT="$out" node --no-warnings <<'NODE' || fail "commit-proof lane dispatch did not arm supervision"
if (JSON.parse(process.env.OUT).result.structuredContent.supervision.armed !== true) process.exit(1);
NODE
set_thread_turn "$lane_identity_thread" working 2099-08-25T12:04:00.000Z || fail "could not run the commit-proof lane"
set_thread_turn "$lane_identity_thread" ready 2099-08-25T12:05:00.000Z || fail "could not finish the commit-proof lane"
lane_landed_commit=$(git -C "$FIXTURE_ROOT/worker" rev-parse main)
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-via --landed-via > "$FIXTURE_ROOT/lane-via-empty.out" 2>&1; then
  fail "lane teardown accepted --landed-via without a commit"
fi
assert_grep 'requires at least one commit' "$FIXTURE_ROOT/lane-via-empty.out" "missing commit refusal was unclear"
for bad_commit in "$lane_unlanded_commit" 0000000000000000000000000000000000000000; do
  if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-via --landed-via "$bad_commit" > "$FIXTURE_ROOT/lane-via-refused.out" 2>&1; then
    fail "lane teardown accepted missing or unlanded commit $bad_commit"
  fi
  assert_grep "$bad_commit" "$FIXTURE_ROOT/lane-via-refused.out" "commit refusal did not name the failing commit"
  [ -e "$FM_HOME_FIXTURE/state/fm-lane-via.meta" ] || fail "failed commit proof removed lane metadata"
done
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-via --landed-via "$lane_landed_commit,$lane_unlanded_commit" > "$FIXTURE_ROOT/lane-via-partial.out" 2>&1; then
  fail "lane teardown accepted a list with one unlanded commit"
fi
assert_grep "$lane_unlanded_commit" "$FIXTURE_ROOT/lane-via-partial.out" "partial proof did not name the failing commit"
cp "$FM_HOME_FIXTURE/state/fm-lane-via.meta" "$FM_HOME_FIXTURE/state/fm-lane-not-lane.meta"
sed -i 's/^kind=lane$/kind=ship/' "$FM_HOME_FIXTURE/state/fm-lane-not-lane.meta"
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-not-lane --landed-via "$lane_landed_commit" > "$FIXTURE_ROOT/lane-via-non-lane.out" 2>&1; then
  fail "--landed-via accepted a non-lane task"
fi
assert_grep 'only to kind=lane' "$FIXTURE_ROOT/lane-via-non-lane.out" "non-lane refusal was unclear"
[ -e "$FM_HOME_FIXTURE/state/fm-lane-not-lane.meta" ] || fail "non-lane refusal removed metadata"
rm "$FM_HOME_FIXTURE/state/fm-lane-not-lane.meta"
cp "$FM_HOME_FIXTURE/state/fm-lane-via.meta" "$FIXTURE_ROOT/lane-via-before-retirement.meta"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-via --landed-via "$lane_landed_commit" > "$FIXTURE_ROOT/lane-via-teardown.out" 2>&1 \
  || fail "commit-proof lane teardown failed: $(cat "$FIXTURE_ROOT/lane-via-teardown.out")"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-via.meta" "commit-proof lane teardown retained its task identity"
assert_grep "Landed via commits: $lane_landed_commit" "$FM_HOME_FIXTURE/data/fm-lane-via/retirement.md" "lane commit proof was not audited"
tasks-axi show fm-lane-via --file "$FM_HOME_FIXTURE/data/backlog.md" > "$FIXTURE_ROOT/lane-via.out" \
  || fail "could not read commit-proof lane backlog after cleanup"
assert_grep 'state: queued' "$FIXTURE_ROOT/lane-via.out" "commit-proof lane teardown ignored the manual backlog posture"
pass "fm-playbot-lanes: explicit commit proof retires only a lane and preserves manual backlog ownership"

# Playbot may have already deleted both records before local supervision is
# retired. The exact IDs must be absent in its readable DB, while Git still
# proves every named commit on the recorded landing branch.
for task in fm-lane-gone-landed fm-lane-gone-unlanded fm-lane-gone-unreadable; do
  sed -e "s/^playbot_workspace=.*/playbot_workspace=ws-lane-gone/" \
      -e "s/^playbot_thread=.*/playbot_thread=chat-lane-gone/" \
      "$FIXTURE_ROOT/lane-via-before-retirement.meta" > "$FM_HOME_FIXTURE/state/$task.meta"
  chmod 0600 "$FM_HOME_FIXTURE/state/$task.meta"
done
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not stage then retire Playbot workspace and chat"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = '2099-08-25T12:06:00.000Z';
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-lane-gone', 'project-worker', 'retired lane', 'worktree', 0, 'archived', now, now);
db.prepare(`INSERT INTO workspace_threads (id, workspace_id, title, position, is_active, session_id, approval_mode,
  plan_mode, ephemeral, draft_input, pending_queue_json, agent_status, has_unread, last_user_activity_at,
  created_at, updated_at, archived) VALUES (?, ?, ?, 0, 0, NULL, 'default', 0, 0, '', '[]', 'ready', 0, NULL, ?, ?, 0)`)
  .run('chat-lane-gone', 'ws-lane-gone', 'Retired lane', now, now);
db.prepare('DELETE FROM workspace_threads WHERE id = ?').run('chat-lane-gone');
db.prepare('DELETE FROM workspaces WHERE id = ?').run('ws-lane-gone');
if (db.prepare('SELECT count(*) AS n FROM workspaces WHERE id = ?').get('ws-lane-gone').n !== 0) process.exit(1);
if (db.prepare('SELECT count(*) AS n FROM workspace_threads WHERE id = ?').get('chat-lane-gone').n !== 0) process.exit(1);
db.close();
NODE
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-gone-unlanded --landed-via "$lane_unlanded_commit" \
    > "$FIXTURE_ROOT/lane-gone-unlanded.out" 2>&1; then
  fail "absent Playbot workspace retired an unlanded commit"
fi
assert_grep "$lane_unlanded_commit" "$FIXTURE_ROOT/lane-gone-unlanded.out" "absent workspace unlanded refusal lost commit evidence"
[ -e "$FM_HOME_FIXTURE/state/fm-lane-gone-unlanded.meta" ] || fail "unlanded absent workspace lost supervision"
mv "$PLAYBOT_DESKTOP_DIR/playbot.db" "$PLAYBOT_DESKTOP_DIR/playbot.db.unreadable"
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-gone-unreadable --landed-via "$lane_landed_commit" \
    > "$FIXTURE_ROOT/lane-gone-unreadable.out" 2>&1; then
  fail "unreadable Playbot DB allowed absent-workspace retirement"
fi
mv "$PLAYBOT_DESKTOP_DIR/playbot.db.unreadable" "$PLAYBOT_DESKTOP_DIR/playbot.db"
assert_grep 'Playbot database not found' "$FIXTURE_ROOT/lane-gone-unreadable.out" "unreadable Playbot DB refusal was unclear"
[ -e "$FM_HOME_FIXTURE/state/fm-lane-gone-unreadable.meta" ] || fail "unreadable Playbot DB lost supervision"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-gone-landed --landed-via "$lane_landed_commit" \
  > "$FIXTURE_ROOT/lane-gone-landed.out" 2>&1 \
  || fail "absent Playbot workspace blocked landed commit: $(cat "$FIXTURE_ROOT/lane-gone-landed.out")"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-gone-landed.meta" "absent workspace retained landed task supervision"
assert_grep "Landed via commits: $lane_landed_commit" "$FM_HOME_FIXTURE/data/fm-lane-gone-landed/retirement.md" \
  "absent workspace retirement lacked commit audit"
pass "fm-playbot-lanes: absent workspace and chat retire only landed commits from readable Playbot state"

# Authorized discard keeps the task record until the guarded Playbot delete
# has captured exact unlanded commits and removed the workspace.
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-discard"
printf 'Discard lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-discard/brief.md"
tasks-axi add fm-lane-discard "Discard lane regression" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage discard lane backlog"
printf -- '- worker-game [local-only] - test clone at %s (added 2026-11-16)\n' \
  "$FIXTURE_ROOT/worker" > "$FM_HOME_FIXTURE/data/projects.md"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-discard\"},\"title\":\"Discard lane\",\"message\":\"Do the discard task\",\"taskId\":\"fm-lane-discard\",\"mode\":\"local-only\"}")
discard_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
discard_tree=$(sed -n 's/^worktree=//p' "$FM_HOME_FIXTURE/state/fm-lane-discard.meta")
printf 'untracked\n' > "$discard_tree/discard-me.txt"
printf 'discard-ignore.txt\n' >> "$(git -C "$discard_tree" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
printf 'ignored\n' > "$discard_tree/discard-ignore.txt"
git -C "$discard_tree" -c user.name=fixture -c user.email=fixture@example.invalid \
  commit --allow-empty -qm 'Unlanded discard fixture' || fail "could not commit discard fixture"
discard_head=$(git -C "$discard_tree" rev-parse HEAD)
set_thread_turn "$discard_thread" ready 2099-08-25T12:07:00.000Z
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-discard --force > "$FIXTURE_ROOT/lane-discard-noauth.out" 2>&1; then
  fail "forced lane teardown accepted no captain authorization"
fi
assert_grep 'requires --discard-authorization' "$FIXTURE_ROOT/lane-discard-noauth.out" "missing authorization refusal was unclear"
[ -e "$FM_HOME_FIXTURE/state/fm-lane-discard.meta" ] || fail "noauth refusal removed the lane record"
set_thread_turn "$discard_thread" working 2099-08-25T12:08:00.000Z
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-discard --force --discard-authorization 'Yes discard the old port workers' > "$FIXTURE_ROOT/lane-discard-busy.out" 2>&1; then
  fail "forced lane teardown accepted a working chat"
fi
assert_grep 'actively working' "$FIXTURE_ROOT/lane-discard-busy.out" "busy refusal was unclear"
[ -d "$discard_tree" ] || fail "busy refusal deleted the workspace"
set_thread_turn "$discard_thread" error 2099-08-25T12:09:00.000Z
discard_workspace=$(sed -n 's/^playbot_workspace=//p' "$FM_HOME_FIXTURE/state/fm-lane-discard.meta")
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-one-way-gate.py" record --kind deletion \
  --values "$(jq -cn --arg target "$discard_workspace" '{system:"playbot-workspace",target:$target}')" \
  --words 'Fixture owner approves this exact workspace retirement' \
  --source 'captain-message:lane-discard-fixture' \
  --permanent 'The Playbot workspace and its worktrees may be removed permanently.' >/dev/null
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-discard --force --discard-authorization 'Yes discard the old port workers' > "$FIXTURE_ROOT/lane-discard-success.out" 2>&1 \
  || fail "authorized lane discard failed: $(cat "$FIXTURE_ROOT/lane-discard-success.out")"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-discard.meta" "authorized discard retained supervision"
assert_absent "$discard_tree" "authorized discard retained the Playbot worktree"
assert_grep "$discard_head" "$FM_HOME_FIXTURE/data/fm-lane-discard/discard-retirement.json" "task audit omitted discarded commit"
assert_grep 'Yes discard the old port workers' "$FM_HOME_FIXTURE/data/fm-lane-discard/discard-retirement.json" "task audit omitted authorization"
assert_grep 'ignored-files' "$FM_HOME_FIXTURE/data/fm-lane-discard/discard-retirement.json" "task audit omitted ignored-file blocker"
assert_grep 'Yes discard the old port workers' "$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" "Playbot audit omitted the same authorization"
assert_grep "$discard_head" "$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" "Playbot audit omitted discarded commit"
assert_grep 'local-branch' "$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" "lane discard did not use registered local landing evidence"
assert_grep '"status": "retired"' "$FM_HOME_FIXTURE/data/fm-lane-discard/discard-retirement.json" "task audit did not record completed retirement"
rm "$FM_HOME_FIXTURE/data/projects.md"
pass "fm-playbot-lanes: authorized discard retires untracked files and unlanded commits, while noauth and busy turns refuse"

# A lane's recorded mode decides which landing path owns it (fm-merge-local.sh
# only ever advances mode=local-only), so a missing or invalid mode refuses to
# record the identity exactly like any other post-creation identity failure:
# the workspace and chat already exist, and the caller is told how to reach
# them again, but nothing is guessed on its behalf.
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-mode-missing"
printf 'Mode-missing lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-mode-missing/brief.md"
tasks-axi add fm-lane-mode-missing "Lane without a delivery mode" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage mode-missing lane backlog"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-mode-missing\"},\"title\":\"Mode missing\",\"message\":\"Do the unmoded lane task\",\"taskId\":\"fm-lane-mode-missing\"}")
mode_recovery=$(OUT="$out" node --no-warnings <<'NODE'
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes('were created') || !message.includes('could not be recorded') || !message.includes('requires an explicit mode')) process.exit(1);
const match = message.match(/^Workspace (\S+) and chat (\S+) were created/);
if (!match) process.exit(1);
process.stdout.write(`${match[1]} ${match[2]}`);
NODE
) || fail "missing-mode dispatch did not name its created pair and cause: $out"
read -r mode_missing_workspace mode_missing_thread <<<"$mode_recovery"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-mode-missing.meta" "a dispatch refused for its missing mode still recorded an identity"

out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$mode_missing_workspace\",\"thread\":\"$mode_missing_thread\",\"message\":\"Do the unmoded lane task\",\"taskId\":\"fm-lane-mode-missing\",\"mode\":\"yolo\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "an invalid mode was accepted instead of refused: $out"
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes("mode must be one of no-mistakes, direct-PR, local-only (got 'yolo')")) process.exit(1);
NODE
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-mode-missing.meta" "an invalid mode still recorded an identity"

out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$mode_missing_workspace\",\"thread\":\"$mode_missing_thread\",\"message\":\"Do the unmoded lane task\",\"taskId\":\"fm-lane-mode-missing\",\"mode\":\"direct-PR\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "a valid mode on the recovery dispatch was not accepted: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
META="$FM_HOME_FIXTURE/state/fm-lane-mode-missing.meta" node --no-warnings <<'NODE' || fail "the recovered dispatch did not persist the mode it was given"
const fs = require('node:fs');
const meta = Object.fromEntries(fs.readFileSync(process.env.META, 'utf8').trim().split('\n').map(line => {
  const at = line.indexOf('='); return [line.slice(0, at), line.slice(at + 1)];
}));
if (meta.kind !== 'lane' || meta.mode !== 'direct-PR') process.exit(1);
NODE
pass "fm-playbot-lanes: dispatch refuses to record a lane identity without an explicit, valid mode and persists the one eventually given"

# A worker chat the operator archived or deleted cannot block retiring a lane
# whose workspace is verified landed, and --force never skips that check.
lane_orphan_meta() {  # <task-id> <thread-id>
  local target="$FM_HOME_FIXTURE/state/$1.meta"
  printf '%s\n' "$lane_identity_before" | sed "s/^playbot_thread=.*/playbot_thread=$2/" > "$target.tmp" || return 1
  chmod 0600 "$target.tmp" && mv "$target.tmp" "$target"
}
FIXTURE_ROOT="$FIXTURE_ROOT" WORKSPACE="$lane_identity_workspace" node --no-warnings <<'NODE' || fail "could not stage an archived lane chat"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare(`INSERT INTO workspace_threads (id, workspace_id, title, position, is_active, session_id, approval_mode,
  plan_mode, ephemeral, draft_input, pending_queue_json, agent_status, has_unread, last_user_activity_at,
  created_at, updated_at, archived) VALUES (?, ?, ?, 99, 0, NULL, 'default', 0, 0, '', '[]', 'working', 0, NULL, ?, ?, 1)`)
  .run('chat-lane-archived', process.env.WORKSPACE, 'Archived lane chat', '2099-08-25T12:10:00.000Z', '2099-08-25T12:10:00.000Z');
db.close();
NODE
lane_orphan_meta fm-lane-archived chat-lane-archived || fail "could not stage archived-chat lane record"
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-archived.meta" \
  > "$FIXTURE_ROOT/lane-archived-retirable.out" 2>&1 \
  || fail "an archived chat blocked retiring a landed lane: $(cat "$FIXTURE_ROOT/lane-archived-retirable.out")"
printf 'done: archived lane complete\n' > "$FM_HOME_FIXTURE/state/fm-lane-archived.status"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-archived > "$FIXTURE_ROOT/lane-archived-teardown.out" 2>&1 \
  || fail "archived-chat lane teardown failed: $(cat "$FIXTURE_ROOT/lane-archived-teardown.out")"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-archived.meta" "archived-chat lane teardown retained its task identity"
pass "fm-playbot-lanes: an archived worker chat retires a landed lane record"

lane_orphan_meta fm-lane-absent chat-lane-deleted || fail "could not stage absent-chat lane record"
printf 'done: absent lane complete\n' > "$FM_HOME_FIXTURE/state/fm-lane-absent.status"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-absent > "$FIXTURE_ROOT/lane-absent-teardown.out" 2>&1 \
  || fail "absent-chat lane teardown failed: $(cat "$FIXTURE_ROOT/lane-absent-teardown.out")"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-absent.meta" "absent-chat lane teardown retained its task identity"
pass "fm-playbot-lanes: a deleted worker chat retires a landed lane record"

lane_orphan_meta fm-lane-active "$lane_identity_thread" || fail "could not stage active-chat lane record"
set_thread_turn "$lane_identity_thread" working 2099-08-25T12:20:00.000Z || fail "could not start the active-chat lane"
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-active --force > "$FIXTURE_ROOT/lane-active-force.out" 2>&1; then
  fail "forced lane teardown retired a working chat"
fi
assert_grep 'requires --discard-authorization' "$FIXTURE_ROOT/lane-active-force.out" "forced active-chat refusal did not require authorization"
[ -e "$FM_HOME_FIXTURE/state/fm-lane-active.meta" ] || fail "forced active-chat refusal removed the lane record"
set_thread_turn "$lane_identity_thread" ready 2099-08-25T12:21:00.000Z || fail "could not stop the active-chat lane"
rm -f "$FM_HOME_FIXTURE/state/fm-lane-active.meta"
pass "fm-playbot-lanes: forced lane teardown requires authorization even for an active chat"

lane_orphan_meta fm-lane-absent-unlanded chat-lane-deleted || fail "could not stage unlanded absent-chat lane record"
lane_identity_head=$(git -C "$lane_identity_worktree" rev-parse HEAD)
git -C "$lane_identity_worktree" -c user.name=fixture -c user.email=fixture@example.invalid \
  commit --allow-empty -qm 'Unlanded orphan lane fixture' || fail "could not stage unlanded orphan lane commit"
if FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-teardown.sh" fm-lane-absent-unlanded --force > "$FIXTURE_ROOT/lane-absent-force.out" 2>&1; then
  fail "forced lane teardown retired an unlanded workspace behind an absent chat"
fi
assert_grep 'requires --discard-authorization' "$FIXTURE_ROOT/lane-absent-force.out" "forced absent-chat refusal did not require authorization"
[ -e "$FM_HOME_FIXTURE/state/fm-lane-absent-unlanded.meta" ] || fail "forced unlanded refusal removed the lane record"
git -C "$lane_identity_worktree" reset --hard -q "$lane_identity_head" || fail "could not restore the orphan lane fixture"
rm -f "$FM_HOME_FIXTURE/state/fm-lane-absent-unlanded.meta"
pass "fm-playbot-lanes: --force never bypasses authorization for an absent worker chat"

# Archived Playbot workspaces and stale delivery sidecars must use the task's
# recorded branch in the project clone. Keep both roots separate so an
# unlanded branch cannot borrow the landed branch's proof.
fallback_repo="$FIXTURE_ROOT/lane-fallback"
fallback_remote="$FIXTURE_ROOT/lane-fallback-remote.git"
mkdir -p "$fallback_repo"
git -C "$fallback_repo" init --initial-branch=main >/dev/null || fail "could not initialize lane fallback clone"
git -C "$fallback_repo" config user.name fixture
git -C "$fallback_repo" config user.email fixture@example.invalid
printf 'base\n' > "$fallback_repo/base.txt"
git -C "$fallback_repo" add base.txt
git -C "$fallback_repo" commit -qm 'Lane fallback base'
git init --bare --initial-branch=main "$fallback_remote" >/dev/null
git -C "$fallback_repo" remote add origin "$fallback_remote"
git -C "$fallback_repo" push -u origin main >/dev/null
fallback_landed="$FIXTURE_ROOT/lane-fallback-landed"
fallback_unlanded="$FIXTURE_ROOT/lane-fallback-unlanded"
fallback_partial="$FIXTURE_ROOT/lane-fallback-partial"
git -C "$fallback_repo" worktree add -b lane-fallback-landed "$fallback_landed" main >/dev/null
printf 'landed\n' > "$fallback_landed/change.txt"
git -C "$fallback_landed" add change.txt
git -C "$fallback_landed" commit -qm 'Landed lane fallback change'
git -C "$fallback_repo" merge --ff-only lane-fallback-landed >/dev/null
printf 'later target change\n' > "$fallback_repo/later.txt"
git -C "$fallback_repo" add later.txt
git -C "$fallback_repo" commit -qm 'Advance lane fallback target'
git -C "$fallback_repo" push origin main >/dev/null
git -C "$fallback_repo" worktree add -b lane-fallback-unlanded "$fallback_unlanded" main >/dev/null
printf 'not landed\n' > "$fallback_unlanded/extra.txt"
git -C "$fallback_unlanded" add extra.txt
git -C "$fallback_unlanded" commit -qm 'Unlanded lane fallback change'
git -C "$fallback_repo" worktree add -b lane-fallback-partial "$fallback_partial" lane-fallback-landed >/dev/null
printf 'extra after landing\n' > "$fallback_partial/extra.txt"
git -C "$fallback_partial" add extra.txt
git -C "$fallback_partial" commit -qm 'Partially landed lane fallback change'
FIXTURE_ROOT="$FIXTURE_ROOT" FALLBACK_REPO="$fallback_repo" FALLBACK_LANDED="$fallback_landed" FALLBACK_UNLANDED="$fallback_unlanded" FALLBACK_PARTIAL="$fallback_partial" node --no-warnings <<'NODE' || fail "could not stage lane fallback Playbot rows"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = '2099-08-25T12:30:00.000Z';
db.prepare('INSERT INTO projects VALUES (?, ?, ?, ?, ?, ?)').run('project-lane-fallback', 'lane-fallback', 'root-lane-fallback', 'active', now, now);
db.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)').run('repo-lane-fallback', 'lane-fallback', process.env.FALLBACK_REPO, 'main');
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)').run('root-lane-fallback', 'project-lane-fallback', 'repo-lane-fallback', 0);
for (const [suffix, root] of [['landed', process.env.FALLBACK_LANDED], ['unlanded', process.env.FALLBACK_UNLANDED], ['partial', process.env.FALLBACK_PARTIAL]]) {
  const workspace = `ws-lane-fallback-${suffix}`;
  db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)').run(workspace, 'project-lane-fallback', suffix, 'worktree', 0, 'archived', now, now);
  db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)').run(workspace, 'root-lane-fallback', root, `lane-fallback-${suffix}`);
  db.prepare(`INSERT INTO workspace_threads (id, workspace_id, title, position, is_active, session_id, approval_mode,
    plan_mode, ephemeral, draft_input, pending_queue_json, agent_status, has_unread, last_user_activity_at,
    created_at, updated_at, archived) VALUES (?, ?, ?, 0, 0, NULL, 'default', 0, 0, '', '{"messages":[]}', 'working', 0, NULL, ?, ?, 0)`)
    .run(`chat-lane-fallback-${suffix}`, workspace, suffix, now, now);
}
db.close();
NODE
lane_fallback_meta() {
  local suffix=$1 target="$FM_HOME_FIXTURE/state/fm-lane-fallback-$1.meta"
  printf 'kind=lane\nspawn_gen=fixture\nmode=no-mistakes\nplaybot_project=project-lane-fallback\nplaybot_workspace=ws-lane-fallback-%s\nplaybot_thread=chat-lane-fallback-%s\nplaybot_desktop=%s\nplaybot_harness_home=%s\nlanding_branch=main\n' \
    "$suffix" "$suffix" "$PLAYBOT_DESKTOP_DIR" "$PLAYBOT_HARNESS_HOME" > "$target"
  chmod 0600 "$target"
}
lane_fallback_meta landed
lane_fallback_meta unlanded
lane_fallback_meta partial
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.meta" \
  > "$FIXTURE_ROOT/lane-fallback-archived-landed.out" 2>&1 \
  || fail "archived workspace blocked landed lane: $(cat "$FIXTURE_ROOT/lane-fallback-archived-landed.out")"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-unlanded.meta" \
    > "$FIXTURE_ROOT/lane-fallback-archived-unlanded.out" 2>&1; then
  fail "archived workspace retired unlanded lane branch"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-fallback-archived-unlanded.out" "archived unlanded refusal lost its landing evidence"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-partial.meta" \
    > "$FIXTURE_ROOT/lane-fallback-archived-partial.out" 2>&1; then
  fail "archived workspace retired partially landed lane branch"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-fallback-archived-partial.out" "archived partial refusal lost its landing evidence"
pass "fm-playbot-lanes: archived workspace retires only when its branch is landed"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not reactivate lane fallback workspace"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE workspaces SET archive_state = 'active' WHERE id = 'ws-lane-fallback-landed'").run();
db.prepare("UPDATE workspace_threads SET agent_status = 'ready' WHERE id = 'chat-lane-fallback-landed'").run();
db.close();
NODE
printf 'fm-playbot-lane-poll-v2\nready\n2099-08-25T12:29:00.000Z\n' > "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.lane-poll"
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.meta" \
  > "$FIXTURE_ROOT/lane-fallback-unconfirmed-landed.out" 2>&1 \
  || fail "unconfirmed sidecar blocked landed lane: $(cat "$FIXTURE_ROOT/lane-fallback-unconfirmed-landed.out")"
printf 'uncommitted\n' > "$fallback_landed/not-landed.txt"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.meta" \
    > "$FIXTURE_ROOT/lane-fallback-unconfirmed-dirty.out" 2>&1; then
  fail "unconfirmed sidecar retired lane with uncommitted work"
fi
rm "$fallback_landed/not-landed.txt"
pass "fm-playbot-lanes: unconfirmed delivery falls back to landed content but retains dirty work"

# A deleted Playbot directory cannot be inspected as a live worktree. Its
# recorded branch remains in the main clone and must still pass the same proof.
git -C "$fallback_repo" worktree remove "$fallback_landed" >/dev/null || fail "could not remove landed fixture worktree"
git -C "$fallback_repo" worktree remove "$fallback_unlanded" >/dev/null || fail "could not remove unlanded fixture worktree"
git -C "$fallback_repo" worktree remove "$fallback_partial" >/dev/null || fail "could not remove partially landed fixture worktree"
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not archive deleted fallback workspaces"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE workspaces SET archive_state = 'archived' WHERE project_id = 'project-lane-fallback'").run();
db.close();
NODE
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.meta" \
  > "$FIXTURE_ROOT/lane-fallback-deleted-landed.out" 2>&1 \
  || fail "deleted workspace blocked landed lane: $(cat "$FIXTURE_ROOT/lane-fallback-deleted-landed.out")"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-unlanded.meta" \
    > "$FIXTURE_ROOT/lane-fallback-deleted-unlanded.out" 2>&1; then
  fail "deleted workspace retired unlanded lane branch"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-fallback-deleted-unlanded.out" "deleted unlanded refusal lost its landing evidence"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-partial.meta" \
    > "$FIXTURE_ROOT/lane-fallback-deleted-partial.out" 2>&1; then
  fail "deleted workspace retired partially landed lane branch"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-fallback-deleted-partial.out" "deleted partial refusal lost its landing evidence"
pass "fm-playbot-lanes: deleted workspace uses main-clone branch proof and still refuses unlanded content"

# A stale active Playbot row does not restore a deleted directory. Without the
# clone fallback, the orphan inspector alone has no branch HEAD to compare.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not stage active rows for missing fallback roots"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE workspaces SET archive_state = 'active' WHERE project_id = 'project-lane-fallback'").run();
db.prepare("UPDATE workspace_threads SET agent_status = 'ready' WHERE workspace_id IN (SELECT id FROM workspaces WHERE project_id = 'project-lane-fallback')").run();
db.close();
NODE
rm "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.lane-poll"
FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-landed.meta" \
  > "$FIXTURE_ROOT/lane-fallback-active-missing-landed.out" 2>&1 \
  || fail "active row with deleted landed workspace refused: $(cat "$FIXTURE_ROOT/lane-fallback-active-missing-landed.out")"
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-unlanded.meta" \
    > "$FIXTURE_ROOT/lane-fallback-active-missing-unlanded.out" 2>&1; then
  fail "active row with deleted workspace retired unlanded lane branch"
fi
assert_grep 'not safely landed' "$FIXTURE_ROOT/lane-fallback-active-missing-unlanded.out" "active missing-root refusal lost its landing evidence"
pass "fm-playbot-lanes: an active Playbot row cannot hide a deleted, unlanded workspace"

# A stale local main is contained by a newer remote main, but it is not an
# independent branch that can identify this task's work.
git -C "$fallback_repo" reset --hard -q 'HEAD~2' || fail "could not stage a stale local landing branch"
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not stage a lane rooted on its landing branch"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE workspace_roots SET branch = 'main' WHERE workspace_id = 'ws-lane-fallback-unlanded'").run();
db.close();
NODE
if FM_HOME="$FM_HOME_FIXTURE" node "$SCRIPT" lane-task-retirable "$FM_HOME_FIXTURE/state/fm-lane-fallback-unlanded.meta" \
    > "$FIXTURE_ROOT/lane-fallback-same-branch.out" 2>&1; then
  fail "a stale local landing branch stood in for independent lane work"
fi
assert_grep 'task-specific work cannot be proven' "$FIXTURE_ROOT/lane-fallback-same-branch.out" "same-branch fallback refusal lost its identity reason"
pass "fm-playbot-lanes: the landing branch itself cannot prove task-specific work"

# Freeze a successful idle read while another dispatch tries to arm its poll.
# A teardown may not consume an armed=true result published after that read.
lane_race_task=fm-lane-retire-race
mkdir -p "$FM_HOME_FIXTURE/data/$lane_race_task" "$FIXTURE_ROOT/lane-race-bin"
printf 'Lane retirement race brief\n' > "$FM_HOME_FIXTURE/data/$lane_race_task/brief.md"
tasks-axi add "$lane_race_task" "Lane retirement publication race" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage lane retirement race"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
printf '2099-08-25T13:00:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Lane retirement race baseline\",\"taskId\":\"$lane_race_task\",\"mode\":\"local-only\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "could not arm the lane retirement race"
if (JSON.parse(process.env.OUT).result.structuredContent.supervision.armed !== true) process.exit(1);
NODE
set_thread_turn "$lane_identity_thread" working 2099-08-25T13:01:00.000Z || fail "could not run the lane retirement race"
set_thread_turn "$lane_identity_thread" ready 2099-08-25T13:02:00.000Z || fail "could not finish the lane retirement race"
printf 'done: lane retirement race baseline complete\n' > "$FM_HOME_FIXTURE/state/$lane_race_task.status"
cat > "$FIXTURE_ROOT/lane-race-bin/node" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${2:-}" = lane-task-retirable ]; then
  "$FM_TEST_LANE_REAL_NODE" "$@" || exit $?
  : > "$FM_TEST_LANE_RETIRE_CHECKED"
  attempts=600
  while [ ! -e "$FM_TEST_LANE_RETIRE_RELEASE" ]; do
    attempts=$((attempts - 1))
    [ "$attempts" -gt 0 ] || exit 1
    sleep 0.05
  done
  exit 0
fi
exec "$FM_TEST_LANE_REAL_NODE" "$@"
SH
chmod 0700 "$FIXTURE_ROOT/lane-race-bin/node"
FM_HOME="$FM_HOME_FIXTURE" FM_TEST_LANE_REAL_NODE="$FM_TEST_NODE_BIN" \
  FM_TEST_LANE_RETIRE_CHECKED="$FIXTURE_ROOT/lane-retire-checked" \
  FM_TEST_LANE_RETIRE_RELEASE="$FIXTURE_ROOT/lane-retire-release" \
  PATH="$FIXTURE_ROOT/lane-race-bin:$PATH" "$ROOT/bin/fm-teardown.sh" "$lane_race_task" \
  > "$FIXTURE_ROOT/lane-race-teardown.out" 2>&1 &
lane_race_teardown_pid=$!
wait_for_file "$FIXTURE_ROOT/lane-retire-checked" \
  || fail "lane teardown never reached its successful idle read: $(cat "$FIXTURE_ROOT/lane-race-teardown.out")"
lane_race_ipc_before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
printf '2099-08-25T13:03:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Concurrent lane redispatch\",\"taskId\":\"$lane_race_task\"}")
: > "$FIXTURE_ROOT/lane-retire-release"
wait "$lane_race_teardown_pid" \
  || fail "lane retirement race teardown failed: $(cat "$FIXTURE_ROOT/lane-race-teardown.out")"
rm "$FIXTURE_ROOT/send-reconciles" "$FIXTURE_ROOT/send-accepted-at"
OUT="$out" CHECK="$FM_HOME_FIXTURE/state/$lane_race_task.check.sh" node --no-warnings <<'NODE' \
  || fail "lane teardown consumed an armed=true concurrent redispatch: $out"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed === true) {
  if (!fs.existsSync(process.env.CHECK)) process.exit(1);
} else if (value.supervision.armed !== false || !value.warnings?.length) {
  process.exit(1);
}
NODE
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" -eq "$((lane_race_ipc_before + 1))" ] \
  || fail "lane teardown race invoked Playbot IPC beyond the concurrent send"
pass "fm-playbot-lanes: lane teardown locks its idle read through retirement against redispatch"

# Every refused lane identity names its cause and never reaches the worker.
lane_refusal() {  # <task-id> <expected-message> <label>
  local before result
  before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
  result=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lane_identity_workspace\",\"thread\":\"$lane_identity_thread\",\"message\":\"Refused lane task\",\"taskId\":\"$1\"}")
  OUT="$result" EXPECTED="$2" node --no-warnings <<'NODE' || fail "$3 did not refuse with its cause: $result"
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes(process.env.EXPECTED)) process.exit(1);
NODE
  [ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" = "$before" ] || fail "$3 still sent the message"
}
tasks-axi add fm-lane-nobrief "Lane without brief" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage briefless lane backlog"
lane_refusal fm-lane-nobrief "cannot start a lane task: brief is missing" "missing brief"
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-norow"
printf 'Unlisted lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-norow/brief.md"
lane_refusal fm-lane-norow "cannot start a lane task: backlog item is missing" "missing backlog item"
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-held"
printf 'Held lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-held/brief.md"
tasks-axi add fm-lane-held "Held lane" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage held lane backlog"
tasks-axi hold fm-lane-held --reason "captain decision pending" --kind captain \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not hold lane backlog"
lane_refusal fm-lane-held "cannot start a lane task: backlog item is held" "held backlog item"
mkdir -p "$FM_HOME_FIXTURE/data/fm-lane-locked"
printf 'Locked lane brief\n' > "$FM_HOME_FIXTURE/data/fm-lane-locked/brief.md"
tasks-axi add fm-lane-locked "Locked lane" --kind ship --queue \
  --file "$FM_HOME_FIXTURE/data/backlog.md" >/dev/null || fail "could not stage locked lane backlog"
hold_publication_lock "$FM_HOME_FIXTURE/state" fm-lane-locked || fail "could not hold the lane publication lock"
lane_refusal fm-lane-locked "timed out waiting for the check publication lock" "lock timeout"
release_publication_lock || fail "could not release the lane publication lock"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-locked.meta" "lock timeout still created a lane identity"
printf 'kind=ship\nspawn_gen=s1\nspawn_gen=s2\n' > "$FM_HOME_FIXTURE/state/fm-lane-locked.meta"
lane_refusal fm-lane-locked "cannot start a lane task: state/fm-lane-locked.meta is unreadable or has a malformed spawn generation" "malformed identity"
rm "$FM_HOME_FIXTURE/state/fm-lane-locked.meta"
pass "fm-playbot-lanes: refused lane identities name missing brief, missing row, held row, lock timeout and malformed identity"
# An ineligible task is refused before Playbot creates a workspace or chat.
before=$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-held\"},\"title\":\"Held lane\",\"message\":\"Refused lane task\",\"taskId\":\"fm-lane-held\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "ineligible newWorkspace dispatch did not refuse before creation: $out"
const message = JSON.parse(process.env.OUT).error?.message ?? "";
if (!message.includes("backlog item is held") || message.includes("were created")) process.exit(1);
NODE
[ "$(wc -l < "$FIXTURE_ROOT/ipc-calls.jsonl")" = "$before" ] || fail "ineligible newWorkspace dispatch still created a Playbot worker"
# A later identity failure names the created pair and how to reach it again.
hold_publication_lock "$FM_HOME_FIXTURE/state" fm-lane-locked || fail "could not hold the lane publication lock"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-lane-locked\"},\"title\":\"Locked lane\",\"message\":\"Do the locked lane task\",\"taskId\":\"fm-lane-locked\"}")
release_publication_lock || fail "could not release the lane publication lock"
recovery=$(OUT="$out" node --no-warnings <<'NODE'
const message = JSON.parse(process.env.OUT).error?.message ?? "";
const match = message.match(/^Workspace (\S+) and chat (\S+) were created, but dispatch stopped before sending because the firstmate task identity could not be recorded: .*timed out waiting for the check publication lock.* Both still exist: once task 'fm-lane-locked' can start, dispatch it with workspace \1 and thread \2 rather than creating another worker\.$/);
if (!match) process.exit(1);
process.stdout.write(`${match[1]} ${match[2]}`);
NODE
) || fail "post-creation identity failure lost the created workspace/chat recovery: $out"
read -r locked_workspace locked_thread <<<"$recovery"
assert_absent "$FM_HOME_FIXTURE/state/fm-lane-locked.meta" "a refused post-creation identity was still recorded"
out=$(FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch "{\"project\":$worker_json,\"workspace\":\"$locked_workspace\",\"thread\":\"$locked_thread\",\"message\":\"Do the locked lane task\",\"taskId\":\"fm-lane-locked\",\"mode\":\"local-only\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "the recovery dispatch did not arm the created worker: $out"
if (JSON.parse(process.env.OUT).result?.structuredContent?.supervision?.armed !== true) process.exit(1);
NODE
META="$FM_HOME_FIXTURE/state/fm-lane-locked.meta" THREAD="$locked_thread" node <<'NODE' || fail "the recovery dispatch did not bind the created worker"
const fs = require('node:fs');
if (!fs.readFileSync(process.env.META, 'utf8').split('\n').includes(`playbot_thread=${process.env.THREAD}`)) process.exit(1);
NODE
pass "fm-playbot-lanes: lane eligibility is checked before creation and post-creation failures name the created worker"
FM_HOME_FIXTURE=$original_fm_home

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-1\"},\"title\":\"Autoarm task\",\"message\":\"Do the watched work\",\"taskId\":\"fm-autoarm-probe\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "an external-terminal dispatch did not report an armed watcher poll"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.lane !== null) process.exit(1);
if (value.supervision.mode !== 'poll' || value.supervision.armed !== true) process.exit(1);
if (value.supervision.taskId !== 'fm-autoarm-probe' || value.supervision.taskIdSource !== 'argument') process.exit(1);
if (value.supervision.check !== 'state/fm-autoarm-probe.check.sh') process.exit(1);
if (!value.supervision.registration.includes('registered: state/fm-autoarm-probe.check.sh')) process.exit(1);
if (value.supervision.tools.join(',') !== 'get_thread_status,read_thread,get_thread_card') process.exit(1);
if (value.warnings !== undefined) process.exit(1);
NODE
armed_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
[ -f "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh" ] \
  || fail "dispatch reported an armed poll but wrote no check"
[ "$(check_file_mode "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh")" = 700 ] \
  || fail "the armed check was not written with the private mode the watcher requires"
check_is_registered fm-autoarm-probe \
  || fail "the armed check was not bound in the watcher's trust store by fm-check-register.sh"
pass "fm-playbot-lanes: an external-terminal dispatch arms and registers that worker's watcher poll"

# The two cases a status alone cannot tell apart, on one worker.
#
# A send does not wait for the turn to start, so a worker dispatched onto an
# already-idle chat is armed at `ready` and a worker that runs and finishes
# lands back at `ready`. First, the worker that has NOT begun: its row is
# untouched, so the poll must stay silent and stay armed rather than disarm a
# worker that never started.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
printf '2099-08-25T09:30:00.000Z\n' > "$FIXTURE_ROOT/send-completes-at"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-fast-turn\"},\"title\":\"Fast completed turn\",\"message\":\"Do the fast completed work\",\"taskId\":\"fm-autoarm-fast-turn\"}")
rm -f "$FIXTURE_ROOT/send-reconciles" "$FIXTURE_ROOT/send-completes-at"
fast_turn_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
check_is_registered fm-autoarm-fast-turn || fail "the fast-completed worker's poll was not armed"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-fast-turn.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-fast-turn"*"$fast_turn_thread"*"stopped without a card"*"status ready"*"retired itself"*) ;;
  *) fail "a worker that completed before arming sampled it was not reported: $poll_line" ;;
esac
for leftover in fm-autoarm-fast-turn.check.sh fm-autoarm-fast-turn.check-trust fm-autoarm-fast-turn.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the fast-completed worker left $leftover armed"
done

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-cross-turn\"},\"title\":\"Cross turn boundary\"}}}")
cross_turn_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
cross_turn_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$cross_turn_thread" working 2099-08-25T09:35:00.000Z \
  || fail "could not stage the prior turn before the acceptance-boundary dispatch"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
printf '2099-08-25T09:40:00.000Z\n' > "$FIXTURE_ROOT/send-prior-completes-at"
printf '2099-08-25T09:41:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$cross_turn_workspace\",\"thread\":\"$cross_turn_thread\",\"message\":\"Do the new accepted task\",\"taskId\":\"fm-autoarm-cross-turn\"}")
rm -f "$FIXTURE_ROOT/send-reconciles" "$FIXTURE_ROOT/send-prior-completes-at" "$FIXTURE_ROOT/send-accepted-at"
OUT="$out" node --no-warnings <<'NODE' || fail "the cross-turn task was not accepted with armed supervision"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'delivered' || value.supervision.armed !== true) process.exit(1);
NODE
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-cross-turn.check.sh")
[ -z "$poll_line" ] || fail "the prior turn's completion retired the newly accepted task: $poll_line"
check_is_registered fm-autoarm-cross-turn \
  || fail "the prior turn's completion disarmed the newly accepted task"
set_thread_turn "$cross_turn_thread" working 2099-08-25T09:42:00.000Z \
  || fail "could not start the newly accepted task"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-cross-turn.check.sh")
[ -z "$poll_line" ] || fail "the newly accepted task emitted a wake while working: $poll_line"
set_thread_turn "$cross_turn_thread" ready 2099-08-25T09:43:00.000Z \
  || fail "could not finish the newly accepted task"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-cross-turn.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-cross-turn"*"stopped without a card"*"retired itself"*) ;;
  *) fail "the new task did not retire after its own post-acceptance completion: $poll_line" ;;
esac

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-turn\"},\"title\":\"Completed turn\",\"message\":\"Do the completed work\",\"taskId\":\"fm-autoarm-turn\"}")
rm -f "$FIXTURE_ROOT/send-reconciles"
turn_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
check_is_registered fm-autoarm-turn || fail "the completed-turn worker's poll was not armed"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-turn.check.sh")
[ -z "$poll_line" ] || fail "the poll fired for a worker that had not started its turn yet: $poll_line"
check_is_registered fm-autoarm-turn || fail "the poll disarmed a worker that had not started its turn yet"

# Now the SAME worker runs its turn and finishes, landing back on the same
# status with updated_at advanced. The watcher samples once per check interval,
# so the intermediate `working` is never observed by the poll - which is exactly
# how a completed worker goes unreported when only the status is compared. It
# must fire once for the completion and retire.
set_thread_turn "$turn_thread" working 2026-08-25T09:00:00.000Z || fail "could not start the completed-turn worker"
set_thread_turn "$turn_thread" ready 2026-08-25T09:30:00.000Z || fail "could not finish the completed-turn worker"
# Idle while its own test-farm request is open is the designed wait: the poll
# stays quiet and armed until the request finishes. A list too old to trust
# (known-bad) silences nothing, so the ordinary stop report follows below.
printf 'fm-farm-open.v1\nfm-autoarm-turn r-open running\n' > "$FM_HOME_FIXTURE/state/.farm-open-requests"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-turn.check.sh")
[ -z "$poll_line" ] || fail "the poll fired for a lane waiting on its open farm request: $poll_line"
check_is_registered fm-autoarm-turn || fail "the poll retired a lane waiting on its open farm request"
touch -m -t 202001010000 "$FM_HOME_FIXTURE/state/.farm-open-requests"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-turn.check.sh")
rm -f "$FM_HOME_FIXTURE/state/.farm-open-requests"
case "$poll_line" in
  *"playbot lane fm-autoarm-turn"*"stopped without a card"*"status ready"*"retired itself"*) ;;
  *) fail "a worker that ran and finished back on its starting status was not reported: $poll_line" ;;
esac
for leftover in fm-autoarm-turn.check.sh fm-autoarm-turn.check-trust fm-autoarm-turn.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the completed worker's poll left $leftover armed"
done
pass "fm-playbot-lanes: task acceptance boundaries preserve fast completion without crossing turns"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-forced-turn\"},\"title\":\"Forced completed turn\"}}}")
forced_turn_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
forced_turn_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$forced_turn_thread" working 2099-08-25T10:00:00.000Z \
  || fail "could not stage the forced-dispatch worker as active"
FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$forced_turn_thread" node --no-warnings <<'NODE' || fail "could not stage the forced-dispatch snapshot"
const fs = require('node:fs');
const path = require('node:path');
const file = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const store = JSON.parse(fs.readFileSync(file, 'utf8'));
store[process.env.THREAD] = {
  threadId: process.env.THREAD,
  phase: { kind: 'prompting', threadId: `session-${process.env.THREAD}`, turnId: 'turn-forced-active' },
  agentStatus: 'working',
  userInputRequests: [],
  approvalRequests: [],
  mcpElicitationRequests: [],
  respondingRequestIds: [],
  pendingMessages: [],
  outboundMessages: [],
};
fs.writeFileSync(file, `${JSON.stringify(store, null, 2)}\n`);
NODE
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
printf '2099-08-25T10:01:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$forced_turn_workspace\",\"thread\":\"$forced_turn_thread\",\"message\":\"Steer this exact task\",\"force\":true,\"taskId\":\"fm-autoarm-forced-turn\"}")
rm -f "$FIXTURE_ROOT/send-holds-working" "$FIXTURE_ROOT/send-accepted-at"
OUT="$out" node --no-warnings <<'NODE' || fail "the forced dispatch was not armed from exact-message steering evidence"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'steering' || value.force.state !== 'applied') process.exit(1);
if (value.supervision.armed !== true) process.exit(1);
NODE
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-forced-turn.check.sh")
[ -z "$poll_line" ] || fail "the forced-dispatch poll fired while its worker was active: $poll_line"
set_thread_turn "$forced_turn_thread" ready 2099-08-25T10:02:00.000Z \
  || fail "could not finish the forced-dispatch worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-forced-turn.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-forced-turn"*"stopped without a card"*"retired itself"*) ;;
  *) fail "the forced dispatch did not retire after terminal completion: $poll_line" ;;
esac
for leftover in fm-autoarm-forced-turn.check.sh fm-autoarm-forced-turn.check-trust fm-autoarm-forced-turn.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the completed forced dispatch left $leftover armed"
done
pass "fm-playbot-lanes: forced exact-message delivery retires after terminal completion"

# A retirement that cannot remove the executable check must leave the complete
# registered poll intact. Removing its trust file after the check removal fails
# turns the still-executable check into a rejected unauthenticated check, which
# wakes firstmate on every watcher interval until teardown.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-retire-failure\"},\"title\":\"Retirement failure\",\"message\":\"Do the retirement work\",\"taskId\":\"fm-autoarm-retire-failure\"}")
rm -f "$FIXTURE_ROOT/send-reconciles"
retire_failure_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
check_is_registered fm-autoarm-retire-failure || fail "the retirement-failure worker's poll was not armed"
set_thread_turn "$retire_failure_thread" error 2026-08-25T09:45:00.000Z \
  || fail "could not stop the retirement-failure worker"
retire_failure_check="$FM_HOME_FIXTURE/state/fm-autoarm-retire-failure.check.sh"
retire_blocker="$FIXTURE_ROOT/block-check-removal.cjs"
printf '%s\n' \
  "'use strict';" \
  "const fs = require('node:fs');" \
  "const path = require('node:path');" \
  "const originalRmSync = fs.rmSync;" \
  "fs.rmSync = function(target, options) {" \
  "  const resolved = path.resolve(String(target));" \
  "  const checkBlocked = process.env.FM_TEST_BLOCK_RM && resolved === path.resolve(process.env.FM_TEST_BLOCK_RM);" \
  "  const cleanupBlocked = process.env.FM_TEST_BLOCK_CLEANUP && resolved === path.resolve(process.env.FM_TEST_BLOCK_CLEANUP);" \
  "  if (checkBlocked || cleanupBlocked) {" \
  "    const error = new Error(checkBlocked ? 'simulated check removal failure' : 'simulated cleanup removal failure');" \
  "    error.code = 'EACCES';" \
  "    throw error;" \
  "  }" \
  "  return originalRmSync.call(this, target, options);" \
  "};" > "$retire_blocker"
poll_line=$(FM_TEST_BLOCK_RM="$retire_failure_check" NODE_OPTIONS="--require=$retire_blocker" \
  bash "$retire_failure_check")
case "$poll_line" in
  *"playbot lane fm-autoarm-retire-failure"*"retirement failed and this check is still armed"*"simulated check removal failure"*) ;;
  *) fail "a failed check removal was not reported as an armed retirement failure: $poll_line" ;;
esac
for kept in fm-autoarm-retire-failure.check.sh fm-autoarm-retire-failure.check-trust fm-autoarm-retire-failure.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "failed check removal still deleted $kept"
done
check_is_registered fm-autoarm-retire-failure \
  || fail "failed check removal left the executable poll without its trust binding"
# With the injected filesystem failure gone, the same terminal transition can
# retire cleanly and leave no fixture artifacts behind.
poll_line=$(bash "$retire_failure_check")
case "$poll_line" in
  *"playbot lane fm-autoarm-retire-failure"*"retired itself"*) ;;
  *) fail "the preserved poll did not retire after check removal recovered: $poll_line" ;;
esac
for leftover in fm-autoarm-retire-failure.check.sh fm-autoarm-retire-failure.check-trust fm-autoarm-retire-failure.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the recovered retirement left $leftover behind"
done

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-cleanup-failure\"},\"title\":\"Cleanup failure\",\"message\":\"Do the cleanup work\",\"taskId\":\"fm-autoarm-cleanup-failure\"}")
rm -f "$FIXTURE_ROOT/send-reconciles"
cleanup_failure_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
cleanup_failure_check="$FM_HOME_FIXTURE/state/fm-autoarm-cleanup-failure.check.sh"
cleanup_failure_trust="$FM_HOME_FIXTURE/state/fm-autoarm-cleanup-failure.check-trust"
set_thread_turn "$cleanup_failure_thread" error 2026-08-25T09:50:00.000Z \
  || fail "could not stop the cleanup-failure worker"
poll_line=$(FM_TEST_BLOCK_CLEANUP="$cleanup_failure_trust" NODE_OPTIONS="--require=$retire_blocker" \
  bash "$cleanup_failure_check")
case "$poll_line" in
  *"playbot lane fm-autoarm-cleanup-failure"*"retired itself"*"cleanup left orphaned artifacts"*"simulated cleanup removal failure"*) ;;
  *) fail "post-removal cleanup failure was not reported as an orphaned artifact: $poll_line" ;;
esac
case "$poll_line" in
  *"this check is still armed"*) fail "a removed executable check was falsely reported as still armed: $poll_line" ;;
  *) ;;
esac
[ ! -e "$cleanup_failure_check" ] || fail "cleanup failure left the executable check in place"
[ -e "$cleanup_failure_trust" ] || fail "the injected cleanup failure did not preserve its orphaned trust fixture"
[ ! -e "$FM_HOME_FIXTURE/state/fm-autoarm-cleanup-failure.lane-poll" ] \
  || fail "cleanup failure left an additional orphaned sidecar"
rm -f "$cleanup_failure_trust"
pass "fm-playbot-lanes: retirement distinguishes an armed check from orphaned cleanup"

# Silent while the worker works. Asserted through the real watcher, not by
# reading the check's output: a check the watcher rejects is also silent, and
# only the watcher can tell those two apart.
set_thread_status "$armed_thread" working || fail "could not set the armed worker to working"
watch_once 4 > "$FIXTURE_ROOT/watch-working.txt" && fail "the watcher woke for a worker that was still working"
status=$?
[ "$status" = 124 ] || fail "the watcher over a working worker exited $status rather than a quiet checkpoint"
grep -q 'no actionable wake' "$FIXTURE_ROOT/watch-working.txt" \
  || fail "the quiet checkpoint over a working worker did not report a quiet checkpoint: $(cat "$FIXTURE_ROOT/watch-working.txt")"
pass "fm-playbot-lanes: the armed poll keeps the real watcher silent while the worker is working"

# Parked on a question card: the watcher must wake, and the wake must name the
# task, or firstmate cannot tell which worker it belongs to.
set_thread_status "$armed_thread" pending_input || fail "could not park the armed worker"
watch_for_wake 8 "$FIXTURE_ROOT/watch-parked.txt" || fail "the watcher did not wake for a parked worker: $(cat "$FIXTURE_ROOT/watch-parked.txt")"
woke=$(cat "$FIXTURE_ROOT/watch-parked.txt")
case "$woke" in
  *"check:"*"fm-autoarm-probe.check.sh"*"playbot lane fm-autoarm-probe"*"$armed_thread"*"get_thread_card"*) ;;
  *) fail "the parked wake did not name the task, the worker, and the confirming read: $woke" ;;
esac
drained=$(FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-wake-drain.sh" 2>/dev/null)
case "$drained" in
  *"fm-autoarm-probe"*) ;;
  *) fail "the parked wake was not queued durably: $drained" ;;
esac
pass "fm-playbot-lanes: the armed poll wakes the real watcher when the worker parks, naming the task"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
printf 'send\n' > "$FIXTURE_ROOT/refresh-failure"
printf '2099-08-25T11:00:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-refresh-failure\"},\"title\":\"Refresh failure\",\"message\":\"Accept without a readable boundary\",\"taskId\":\"fm-autoarm-refresh-failure\"}")
rm -f "$FIXTURE_ROOT/send-reconciles" "$FIXTURE_ROOT/refresh-failure" "$FIXTURE_ROOT/send-accepted-at"
refresh_failure_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
OUT="$out" node --no-warnings <<'NODE' || fail "the transient-refresh dispatch did not preserve its accepted delivery verdict"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'delivered' || value.supervision.armed !== true) process.exit(1);
NODE
FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$refresh_failure_thread" node --no-warnings <<'NODE' || fail "could not restore the transiently unreadable worker"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const changed = db.prepare('UPDATE workspace_threads SET archived = 0 WHERE id = ?').run(process.env.THREAD);
db.close();
if (changed.changes !== 1) process.exit(1);
NODE
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-refresh-failure.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-refresh-failure"*"delivery remains unconfirmed"*"poll stays armed"*) ;;
  *) fail "the missing post-send boundary did not remain unconfirmed and armed: $poll_line" ;;
esac
check_is_registered fm-autoarm-refresh-failure \
  || fail "the missing post-send boundary retired its poll"
set_thread_turn "$refresh_failure_thread" working 2099-08-25T11:01:00.000Z \
  || fail "could not start the transient-refresh worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-refresh-failure.check.sh")
[ -z "$poll_line" ] || fail "the transient-refresh worker emitted a wake while working: $poll_line"
set_thread_turn "$refresh_failure_thread" ready 2099-08-25T11:02:00.000Z \
  || fail "could not finish the transient-refresh worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-refresh-failure.check.sh")
case "$poll_line" in
  *"delivery remains unconfirmed"*"poll stays armed"*) ;;
  *) fail "terminal activity without an acceptance boundary retired the task: $poll_line" ;;
esac
check_is_registered fm-autoarm-refresh-failure \
  || fail "terminal activity without an acceptance boundary disarmed the task"
pass "fm-playbot-lanes: missing post-send acceptance stays unconfirmed and armed"

# Held messages are the PL-017 defect, so a fired poll carries the pile rather
# than making firstmate go looking for it.
#
# The second probe below changes nothing before running, which pins the ONE
# deliberate exception to this poll's fire-on-a-difference rule: a parked card is
# resolved by the supervisor answering it, so repeating that wake is actionable
# and pending_input alone keeps firing every interval. Every other branch that
# can print stays quiet on an unchanged observation. Do not "fix" this into
# silence without moving the exception somewhere it is still pinned.
FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$armed_thread" node --no-warnings <<'NODE' || fail "could not stage held messages"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET pending_queue_json = ? WHERE id = ?')
  .run(JSON.stringify({ messages: [{ id: 'held-a', text: 'one' }, { id: 'held-b', text: 'two' }] }), process.env.THREAD);
db.close();
NODE
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh")
case "$poll_line" in
  *"2 held messages"*) ;;
  *) fail "a parked worker's held messages were not reported with the wake: $poll_line" ;;
esac
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-probe"*"may be parked on a card"*) ;;
  *) fail "a worker that is still parked stopped being reported: $poll_line" ;;
esac
check_is_registered fm-autoarm-probe || fail "a still-parked worker's poll retired itself"
pass "fm-playbot-lanes: a fired poll reports held messages and keeps firing while the worker stays parked"

# Re-arming the same task is the ordinary re-dispatch case and must converge
# rather than refuse or double-register.
stale_generation_check="$FIXTURE_ROOT/fm-autoarm-probe.stale.check.sh"
cp "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh" "$stale_generation_check"
chmod 0700 "$stale_generation_check"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-2\"},\"title\":\"Autoarm again\",\"message\":\"Do the rearmed work\",\"taskId\":\"fm-autoarm-probe\"}")
rm -f "$FIXTURE_ROOT/send-reconciles"
OUT="$out" node --no-warnings <<'NODE' || fail "re-dispatching the same task did not re-arm its poll"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true || value.supervision.rearmed !== true) process.exit(1);
NODE
rearmed_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
[ "$rearmed_thread" != "$armed_thread" ] || fail "the re-dispatch did not create a new worker to re-arm on"
check_is_registered fm-autoarm-probe || fail "the re-armed check was not re-bound in the trust store"
rearmed_artifacts_before=$(cksum \
  "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh" \
  "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check-trust" \
  "$FM_HOME_FIXTURE/state/fm-autoarm-probe.lane-poll")
set_thread_status "$armed_thread" error || fail "could not stop the stale-generation worker"
poll_line=$(bash "$stale_generation_check")
[ -z "$poll_line" ] || fail "a stale poll generation emitted a wake after re-arm: $poll_line"
[ "$(cksum \
  "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh" \
  "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check-trust" \
  "$FM_HOME_FIXTURE/state/fm-autoarm-probe.lane-poll")" = "$rearmed_artifacts_before" ] \
  || fail "a stale poll generation changed the replacement check, binding, or sidecar"
check_is_registered fm-autoarm-probe || fail "a stale poll generation retired the replacement binding"
set_thread_status "$rearmed_thread" pending_input || fail "could not park the re-armed worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh")
case "$poll_line" in
  *"$rearmed_thread"*) ;;
  *) fail "the re-armed poll still watched the previous worker: $poll_line" ;;
esac
pass "fm-playbot-lanes: re-dispatching a task re-arms its poll onto the new worker"

restore_bin="$FIXTURE_ROOT/restore-bin"
mkdir -p "$restore_bin"
cp "$SCRIPT" "$restore_bin/fm-playbot-lanes.mjs"
cp "$ROOT/bin/fm-playbot-engine-readiness.mjs" "$restore_bin/"
cp "$ROOT/bin/fm-playbot-addon-guard.mjs" "$restore_bin/"
cp "$ROOT/bin/fm-check-publish-lock.sh" "$ROOT/bin/fm-wake-lib.sh" \
  "$ROOT/bin/fm-pr-lib.sh" "$ROOT/bin/fm-backend.sh" \
  "$ROOT/bin/fm-secondmate-registry-lib.sh" "$restore_bin/"
cat > "$restore_bin/fm-check-register.sh" <<'SH'
#!/usr/bin/env bash
set -u
count=0
[ ! -f "$FM_TEST_REGISTER_COUNT" ] || count=$(cat "$FM_TEST_REGISTER_COUNT")
count=$((count + 1))
printf '%s\n' "$count" > "$FM_TEST_REGISTER_COUNT"
if [ "$count" -ge 2 ]; then
  rm -f -- "$FM_HOME/state/$1.check-trust"
  echo "simulated registration failure $count" >&2
  exit 1
fi
exec "$FM_TEST_REAL_REGISTER" "$@"
SH
chmod 0700 "$restore_bin/fm-check-register.sh"
restore_generation="$FIXTURE_ROOT/restore-generation.cjs"
cat > "$restore_generation" <<'NODE'
'use strict';
const crypto = require('node:crypto');
const originalRandomBytes = crypto.randomBytes;
crypto.randomBytes = function(size, ...args) {
  if (size === 16 && args.length === 0) return Buffer.alloc(16, 1);
  return originalRandomBytes.call(this, size, ...args);
};
NODE
restore_rpc() {
  printf '%s\n' "$1" | FM_TEST_REGISTER_COUNT="$FIXTURE_ROOT/register-count" \
    FM_TEST_REAL_REGISTER="$ROOT/bin/fm-check-register.sh" \
    NODE_OPTIONS="--require=$restore_generation" \
    node --no-warnings "$restore_bin/fm-playbot-lanes.mjs" serve
}
rm -f "$FIXTURE_ROOT/register-count" "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'kind=ship\n' > "$FM_HOME_FIXTURE/state/fm-autoarm-restore.meta"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" restore_rpc \
  "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-restore\"},\"title\":\"Restore binding\",\"message\":\"Do the restore work\",\"taskId\":\"fm-autoarm-restore\"}}}")
restore_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
restore_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
check_is_registered fm-autoarm-restore || fail "the restoration fixture did not establish its prior binding"
restore_before=$(cat "$FM_HOME_FIXTURE/state/fm-autoarm-restore.check.sh")
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" restore_rpc \
  "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"workspace\":\"$restore_workspace\",\"thread\":\"$restore_thread\",\"message\":\"Re-arm the same worker\",\"taskId\":\"fm-autoarm-restore\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a failed restoration re-registration was not surfaced"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('restoration re-registration failed')) process.exit(1);
if (!value.supervision.problem.includes('simulated registration failure 3')) process.exit(1);
NODE
[ "$(cat "$FM_HOME_FIXTURE/state/fm-autoarm-restore.check.sh")" = "$restore_before" ] \
  || fail "the failed identical-byte re-arm did not restore the prior check bytes"
! check_is_registered fm-autoarm-restore \
  || fail "the restoration-failure fixture unexpectedly retained a valid binding"
pass "fm-playbot-lanes: failed restoration re-registration is loud even for identical check bytes"

# A worker that stopped without a card is the other half of the contract: an
# armed poll that only ever reported parked workers would leave a finished or
# failed worker unwatched. That is news exactly once, so the poll reports the
# change into it and then retires itself rather than re-waking firstmate every
# interval for a worker it has already handled.
set_thread_turn "$rearmed_thread" error 2026-08-25T10:00:00.000Z || fail "could not stop the armed worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-probe.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-probe"*"stopped without a card"*"status error"*"retired itself"*) ;;
  *) fail "a stopped worker was not reported as stopped and retired: $poll_line" ;;
esac
[ "$(printf '%s\n' "$poll_line" | wc -l)" = 1 ] \
  || fail "the poll printed more than the one line the watcher turns into a wake reason: $poll_line"
for leftover in fm-autoarm-probe.check.sh fm-autoarm-probe.check-trust fm-autoarm-probe.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "a retired poll left $leftover armed in the watcher's state directory"
done
! check_is_registered fm-autoarm-probe || fail "a retired poll was still bound in the watcher's trust store"
pass "fm-playbot-lanes: the armed poll reports a stopped worker once and then retires itself"

# An idle worker whose dispatched task Playbot is still holding has not stopped:
# its task has not started. Retirement is irreversible and there is no re-arm
# tool, so disarming here would strand the real task with nothing watching it -
# the exact defect this surface exists to remove.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-11\"},\"title\":\"Queued task\",\"message\":\"Do the queued work\",\"taskId\":\"fm-autoarm-queued\"}")
queued_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
queued_message=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.delivery.messageId)')
check_is_registered fm-autoarm-queued || fail "the queued-task worker's poll was not armed"
set_thread_queue() {  # <thread-id> <pending-queue-json-or-empty>
  FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$1" QUEUE="$2" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const changed = db.prepare('UPDATE workspace_threads SET pending_queue_json = ? WHERE id = ?')
  .run(process.env.QUEUE === '' ? null : process.env.QUEUE, process.env.THREAD);
db.close();
if (changed.changes !== 1) process.exit(1);
NODE
}

remove_fixture_message() {  # <thread-id> <message-id>
  FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$1" MESSAGE_ID="$2" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const snapshotsPath = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const snapshots = JSON.parse(fs.readFileSync(snapshotsPath, 'utf8'));
const snapshot = snapshots[process.env.THREAD];
if (!snapshot || !Array.isArray(snapshot.pendingMessages) || !Array.isArray(snapshot.outboundMessages)) process.exit(1);
const queue = [snapshot.pendingMessages, snapshot.outboundMessages]
  .find(messages => messages.some(message => message.id === process.env.MESSAGE_ID));
if (!queue) process.exit(1);
queue.splice(queue.findIndex(message => message.id === process.env.MESSAGE_ID), 1);
fs.writeFileSync(snapshotsPath, `${JSON.stringify(snapshots, null, 2)}\n`);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const changed = db.prepare('UPDATE workspace_threads SET pending_queue_json = ? WHERE id = ?')
  .run(JSON.stringify({ messages: snapshot.pendingMessages }), process.env.THREAD);
db.close();
if (changed.changes !== 1) process.exit(1);
NODE
}

accept_fixture_message() {  # <thread-id> <message-id> <row-session-id> <message-session-id> <turn-id> <updated-at>
  FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$1" MESSAGE_ID="$2" ROW_SESSION_ID="$3" MESSAGE_SESSION_ID="$4" TURN_ID="$5" UPDATED="$6" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const snapshotsPath = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const snapshots = JSON.parse(fs.readFileSync(snapshotsPath, 'utf8'));
const snapshot = snapshots[process.env.THREAD];
if (!snapshot || !Array.isArray(snapshot.pendingMessages) || !Array.isArray(snapshot.outboundMessages)) process.exit(1);
const index = snapshot.pendingMessages.findIndex(message => message.id === process.env.MESSAGE_ID);
const message = index < 0
  ? snapshot.outboundMessages.find(candidate => candidate.id === process.env.MESSAGE_ID)
  : snapshot.pendingMessages.splice(index, 1)[0];
if (!message) process.exit(1);
snapshot.outboundMessages = snapshot.outboundMessages.filter(candidate => candidate.id !== process.env.MESSAGE_ID);
snapshot.outboundMessages.push({ ...message, status: 'sending', turnId: process.env.TURN_ID });
snapshot.agentStatus = 'working';
fs.writeFileSync(snapshotsPath, `${JSON.stringify(snapshots, null, 2)}\n`);
const ledger = {
  version: 1,
  messages: [{
    id: process.env.MESSAGE_ID,
    input: { text: message.text },
    createdAtMs: 1,
    state: {
      type: 'submitting',
      sessionId: process.env.MESSAGE_SESSION_ID,
      turnId: process.env.TURN_ID,
    },
  }],
};
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const changed = db.prepare('UPDATE workspace_threads SET session_id = ?, pending_queue_json = ?, agent_status = ?, updated_at = ? WHERE id = ?')
  .run(process.env.ROW_SESSION_ID, JSON.stringify(ledger), 'working', process.env.UPDATED, process.env.THREAD);
db.close();
if (changed.changes !== 1) process.exit(1);
NODE
}

record_fixture_acceptance() {  # <session-id> <message-id> <timestamp> [thread-id]
  FIXTURE_ROOT="$FIXTURE_ROOT" SESSION_ID="$1" MESSAGE_ID="$2" TIMESTAMP="$3" THREAD="${4-}" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', `${process.env.SESSION_ID}.jsonl`);
fs.writeFileSync(rollout, `${JSON.stringify({
  timestamp: process.env.TIMESTAMP,
  type: 'event_msg',
  payload: {
    type: 'user_message',
    client_id: process.env.MESSAGE_ID,
    message: 'Run after the current turn',
  },
})}\n`);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'harness', 'state_5.sqlite'));
db.prepare('INSERT OR REPLACE INTO threads VALUES (?, ?, ?, ?, ?, ?)')
  .run(process.env.SESSION_ID, rollout, path.join(process.env.FIXTURE_ROOT, 'worker'), 'Natural queue drain', Date.parse(process.env.TIMESTAMP), 0);
db.close();
if (process.env.THREAD) {
  const app = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
  const changed = app.prepare('UPDATE workspace_threads SET session_id = ? WHERE id = ?')
    .run(process.env.SESSION_ID, process.env.THREAD);
  app.close();
  if (changed.changes !== 1) process.exit(1);
}
NODE
}
set_thread_queue "$queued_thread" "{\"messages\":[{\"id\":\"$queued_message\",\"text\":\"Do the queued work\"}]}" \
  || fail "could not hold the dispatched task in the worker's queue"
set_thread_turn "$queued_thread" ready 2026-08-25T10:00:00.000Z || fail "could not idle the queued-task worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-queued.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-queued"*"still queued"*"1 held message"*"has not seen it"*) ;;
  *) fail "an idle worker whose task was never delivered was misreported: $poll_line" ;;
esac
case "$poll_line" in
  *"stopped without a card"*) fail "a worker whose task never started was reported as stopped: $poll_line" ;;
  *) ;;
esac
for kept in fm-autoarm-queued.check.sh fm-autoarm-queued.check-trust fm-autoarm-queued.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "the poll retired $kept while the dispatched task was still queued"
done
check_is_registered fm-autoarm-queued || fail "the poll disarmed a worker whose task was still queued"
# A queue that is still held is not news a second time. Nothing changed since
# the line above, so this probe must be silent rather than costing firstmate a
# turn every check interval for a state it has already been told about.
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-queued.check.sh")
[ -z "$poll_line" ] || fail "an unchanged held queue was reported a second time: $poll_line"
for kept in fm-autoarm-queued.check.sh fm-autoarm-queued.check-trust fm-autoarm-queued.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "the silent re-probe retired $kept while the dispatched task was still queued"
done

# An unreadable queue is not proof of delivery either, so it holds the poll
# armed for the same reason, and it is reported once and then quiet too.
set_thread_queue "$queued_thread" 'not-json' || fail "could not stage an unreadable queue"
set_thread_turn "$queued_thread" ready 2026-08-25T10:15:00.000Z || fail "could not re-idle the queued-task worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-queued.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-queued"*"held messages unreadable"*) ;;
  *) fail "an unreadable queue was not reported on the idle-worker path: $poll_line" ;;
esac
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-queued.check.sh")
[ -z "$poll_line" ] || fail "an unchanged unreadable queue was reported a second time: $poll_line"
for kept in fm-autoarm-queued.check.sh fm-autoarm-queued.check-trust fm-autoarm-queued.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "the silent re-probe retired $kept while the queue could not be read"
done
check_is_registered fm-autoarm-queued || fail "the poll disarmed a worker whose queue could not be read"

remove_fixture_message "$queued_thread" "$queued_message" || fail "could not stage exact-message delivery"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"$queued_thread\",\"messageId\":\"$queued_message\"}}}")
OUT="$out" MESSAGE_ID="$queued_message" node --no-warnings <<'NODE' || fail "same-thread exact-message acceptance was not confirmed"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.outcome !== 'not-recallable' || value.messageId !== process.env.MESSAGE_ID) process.exit(1);
NODE
set_thread_turn "$queued_thread" ready 2026-08-25T10:30:00.000Z || fail "could not settle the queued-task worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-queued.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-queued"*"delivery remains queued"*"poll stays armed"* | \
    *"playbot lane fm-autoarm-queued"*"delivery remains sending"*"poll stays armed"*) ;;
  *) fail "not-recallable fabricated delivery without an exact acceptance boundary: $poll_line" ;;
esac
for kept in fm-autoarm-queued.check.sh fm-autoarm-queued.check-trust fm-autoarm-queued.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "not-recallable retired $kept without exact rollout acceptance"
done
check_is_registered fm-autoarm-queued \
  || fail "not-recallable disarmed without exact rollout acceptance"
record_fixture_acceptance queued-session "$queued_message" 2026-08-25T10:31:00.000Z "$queued_thread" \
  || fail "could not persist the queued task's exact acceptance"
set_thread_turn "$queued_thread" ready 2026-08-25T10:32:00.000Z || fail "could not finish the accepted queued task"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-queued.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-queued"*"stopped without a card"*"retired itself"*) ;;
  *) fail "exact acceptance did not retire the previously non-recallable task: $poll_line" ;;
esac
for leftover in fm-autoarm-queued.check.sh fm-autoarm-queued.check-trust fm-autoarm-queued.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the exactly accepted queued task left $leftover armed"
done

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-natural-drain\"},\"title\":\"Natural queue drain\"}}}")
natural_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
natural_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$natural_thread" working 2026-08-25T10:31:00.000Z \
  || fail "could not stage the natural-drain worker as busy"
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
printf '2026-08-25T10:32:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$natural_workspace\",\"thread\":\"$natural_thread\",\"message\":\"Run after the current turn\",\"taskId\":\"fm-autoarm-natural-drain\"}")
rm -f "$FIXTURE_ROOT/send-holds-working" "$FIXTURE_ROOT/send-accepted-at"
natural_message=$(OUT="$out" node --no-warnings <<'NODE'
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'queued' || !value.delivery.messageId || value.supervision.armed !== true) process.exit(1);
process.stdout.write(value.delivery.messageId);
NODE
)
[ -n "$natural_message" ] || fail "the natural-drain task was not queued with an exact message id"
accept_fixture_message "$natural_thread" "$natural_message" natural-session other-session turn-natural-other 2026-08-25T10:33:00.000Z \
  || fail "could not stage a cross-session message binding"
record_fixture_acceptance other-session "$natural_message" 2026-08-25T10:33:00.000Z \
  || fail "could not persist the cross-session acceptance fixture"
set_thread_turn "$natural_thread" ready 2026-08-25T10:34:00.000Z \
  || fail "could not settle the cross-session fixture"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-natural-drain.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-natural-drain"*"delivery remains queued"*"poll stays armed"*) ;;
  *) fail "a cross-session turn binding fabricated delivery: $poll_line" ;;
esac
check_is_registered fm-autoarm-natural-drain \
  || fail "a cross-session turn binding retired the natural-drain task"
record_fixture_acceptance natural-session "$natural_message" 2026-08-25T10:35:00.000Z \
  || fail "could not persist the naturally accepted message"
remove_fixture_message "$natural_thread" "$natural_message" \
  || fail "could not reconcile the naturally accepted message"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-natural-drain.check.sh")
[ -z "$poll_line" ] \
  || fail "rollout acceptance retired against the prior turn's terminal row: $poll_line"
for kept in fm-autoarm-natural-drain.check.sh fm-autoarm-natural-drain.check-trust fm-autoarm-natural-drain.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "rollout acceptance retired $kept before its row advanced"
done
check_is_registered fm-autoarm-natural-drain \
  || fail "rollout acceptance disarmed before its row advanced"
set_thread_turn "$natural_thread" ready 2026-08-25T10:36:00.000Z \
  || fail "could not finish the naturally accepted task"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-natural-drain.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-natural-drain"*"stopped without a card"*"retired itself"*) ;;
  *) fail "the naturally accepted task did not retire at terminal state: $poll_line" ;;
esac
for leftover in fm-autoarm-natural-drain.check.sh fm-autoarm-natural-drain.check-trust fm-autoarm-natural-drain.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the naturally accepted task left $leftover after retirement"
done
! check_is_registered fm-autoarm-natural-drain \
  || fail "the naturally accepted task remained registered after retirement"
pass "fm-playbot-lanes: rollout acceptance advances the terminal boundary before retirement"

set_thread_turn "$natural_thread" working 2026-08-25T10:40:00.000Z \
  || fail "could not stage the exact-boundary worker as busy"
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
printf '2026-08-25T10:41:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$natural_workspace\",\"thread\":\"$natural_thread\",\"message\":\"Run with delayed rollout evidence\",\"taskId\":\"fm-autoarm-ledger-boundary\"}")
rm -f "$FIXTURE_ROOT/send-holds-working" "$FIXTURE_ROOT/send-accepted-at"
ledger_message=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.delivery.messageId)')
[ -n "$ledger_message" ] || fail "the delayed-rollout task had no exact message id"
accept_fixture_message "$natural_thread" "$ledger_message" ledger-session ledger-session turn-ledger-boundary 2026-08-25T10:42:00.000Z \
  || fail "could not stage exact ledger acceptance without a readable rollout"
set_thread_turn "$natural_thread" ready 2026-08-25T10:43:00.000Z \
  || fail "could not finish the delayed-rollout task"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-ledger-boundary.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-ledger-boundary"*"delivery remains queued"*"poll stays armed"*) ;;
  *) fail "ledger acceptance without an exact timestamp fabricated delivery: $poll_line" ;;
esac
check_is_registered fm-autoarm-ledger-boundary \
  || fail "ledger acceptance without an exact timestamp disarmed the task"
remove_fixture_message "$natural_thread" "$ledger_message" \
  || fail "could not reconcile the delayed-rollout message"
record_fixture_acceptance ledger-session "$ledger_message" 2026-08-25T10:42:00.000Z \
  || fail "could not restore the exact rollout acceptance timestamp"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-ledger-boundary.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-ledger-boundary"*"stopped without a card"*"retired itself"*) ;;
  *) fail "the delayed exact acceptance timestamp did not retire completed work: $poll_line" ;;
esac
! check_is_registered fm-autoarm-ledger-boundary \
  || fail "the delayed exact acceptance remained registered after retirement"
pass "fm-playbot-lanes: delivered transitions require exact acceptance timestamps"

set_thread_turn "$natural_thread" working 2026-08-25T10:45:00.000Z \
  || fail "could not stage the failed-recall worker as busy"
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
printf '2026-08-25T10:46:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$natural_workspace\",\"thread\":\"$natural_thread\",\"message\":\"Run after the failed recall\",\"taskId\":\"fm-autoarm-recall-failure\"}")
rm -f "$FIXTURE_ROOT/send-holds-working" "$FIXTURE_ROOT/send-accepted-at"
recall_failure_message=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.delivery.messageId)')
[ -n "$recall_failure_message" ] || fail "the failed-recall task had no exact message id"
printf 'threads:recallMessage\n' > "$FIXTURE_ROOT/ipc-missing"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"$natural_workspace\",\"thread\":\"$natural_thread\",\"messageId\":\"$recall_failure_message\"}}}")
rm -f "$FIXTURE_ROOT/ipc-missing"
OUT="$out" node --no-warnings <<'NODE' || fail "the failed recall did not surface its IPC error"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes("does not register the 'threads:recallMessage' channel")) process.exit(1);
NODE
accept_fixture_message "$natural_thread" "$recall_failure_message" recall-failure-session recall-failure-session turn-recall-failure 2026-08-25T10:47:00.000Z \
  || fail "could not accept the task after its recall failed"
record_fixture_acceptance recall-failure-session "$recall_failure_message" 2026-08-25T10:47:00.000Z \
  || fail "could not persist exact acceptance after the failed recall"
remove_fixture_message "$natural_thread" "$recall_failure_message" \
  || fail "could not reconcile the task after its recall failed"
set_thread_turn "$natural_thread" ready 2026-08-25T10:48:00.000Z \
  || fail "could not finish the task after its recall failed"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-recall-failure.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-recall-failure"*"stopped without a card"*"retired itself"*) ;;
  *) fail "exact acceptance could not recover recall-pending supervision: $poll_line" ;;
esac
for leftover in fm-autoarm-recall-failure.check.sh fm-autoarm-recall-failure.check-trust fm-autoarm-recall-failure.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the recovered failed-recall task left $leftover armed"
done
! check_is_registered fm-autoarm-recall-failure \
  || fail "the recovered failed-recall task remained registered"
pass "fm-playbot-lanes: exact acceptance recovers supervision after recall failure"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-recalled\"},\"title\":\"Recall queued task\"}}}")
recalled_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
recalled_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$recalled_thread" working 2026-08-25T10:32:00.000Z \
  || fail "could not stage turn A as working before dispatching task B"
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
printf '2026-08-25T10:33:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$recalled_workspace\",\"thread\":\"$recalled_thread\",\"message\":\"Task B must be recalled\",\"taskId\":\"fm-autoarm-recalled\"}")
rm -f "$FIXTURE_ROOT/send-holds-working" "$FIXTURE_ROOT/send-accepted-at"
recalled_message=$(OUT="$out" node --no-warnings <<'NODE'
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'queued' || !value.delivery.messageId || value.supervision.armed !== true) process.exit(1);
process.stdout.write(value.delivery.messageId);
NODE
)
[ -n "$recalled_message" ] || fail "task B was not queued with a task-specific message id"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"$recalled_workspace\",\"thread\":\"$recalled_thread\",\"messageId\":\"$recalled_message\"}}}")
OUT="$out" MESSAGE_ID="$recalled_message" node --no-warnings <<'NODE' || fail "task B was not recalled through the public queue interface"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.outcome !== 'recalled' || value.messageId !== process.env.MESSAGE_ID) process.exit(1);
if (value.recalled?.id !== process.env.MESSAGE_ID) process.exit(1);
NODE
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-recalled.check.sh")
[ -z "$poll_line" ] || fail "recalling task B while turn A worked emitted a false completion: $poll_line"
set_thread_turn "$recalled_thread" ready 2026-08-25T10:35:00.000Z \
  || fail "could not finish turn A after recalling task B"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-recalled.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-recalled"*"delivery remains recalled"*"stays armed"*) ;;
  *) fail "finishing turn A fabricated delivery or completion for recalled task B: $poll_line" ;;
esac
case "$poll_line" in
  *"retired itself"*|*"stopped without a card"*) fail "recalled task B was reported completed or retired: $poll_line" ;;
  *) ;;
esac
for kept in fm-autoarm-recalled.check.sh fm-autoarm-recalled.check-trust fm-autoarm-recalled.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "recalled task B lost $kept when turn A finished"
done
check_is_registered fm-autoarm-recalled \
  || fail "recalled task B lost its trust binding when turn A finished"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-recalled.check.sh")
[ -z "$poll_line" ] || fail "an unchanged recalled-task observation repeated its wake: $poll_line"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-failed-send\"},\"title\":\"Failed busy delivery\"}}}")
failed_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
failed_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$failed_thread" working 2026-08-25T10:40:00.000Z \
  || fail "could not stage the failed-delivery worker as busy"
printf 'yes\n' > "$FIXTURE_ROOT/send-fails"
printf '2026-08-25T10:41:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$failed_workspace\",\"thread\":\"$failed_thread\",\"message\":\"Do not deliver this task\",\"taskId\":\"fm-autoarm-failed-send\"}")
rm -f "$FIXTURE_ROOT/send-fails" "$FIXTURE_ROOT/send-accepted-at"
OUT="$out" node --no-warnings <<'NODE' || fail "the failed-delivery dispatch did not preserve its verdict beside armed supervision"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'failed' || value.supervision.armed !== true) process.exit(1);
NODE
set_thread_turn "$failed_thread" ready 2026-08-25T10:45:00.000Z \
  || fail "could not settle the failed-delivery worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-failed-send.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-failed-send"*"delivery remains failed"*"task was not sent"*"stays armed"*) ;;
  *) fail "a definitively failed delivery was promoted and retired from unrelated worker activity: $poll_line" ;;
esac
for kept in fm-autoarm-failed-send.check.sh fm-autoarm-failed-send.check-trust fm-autoarm-failed-send.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] \
    || fail "the failed-delivery poll retired $kept"
done
check_is_registered fm-autoarm-failed-send \
  || fail "the failed-delivery poll lost its trust binding"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-failed-send.check.sh")
[ -z "$poll_line" ] || fail "an unchanged failed-delivery observation repeated its wake: $poll_line"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-ui-recall\"},\"title\":\"UI recalled task\"}}}")
ui_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
ui_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$ui_thread" working 2026-08-25T10:50:00.000Z || fail "could not stage the UI-recall worker as busy"
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
printf '2026-08-25T10:51:00.000Z\n' > "$FIXTURE_ROOT/send-accepted-at"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$ui_workspace\",\"thread\":\"$ui_thread\",\"message\":\"Task recalled outside MCP\",\"taskId\":\"fm-autoarm-ui-recall\"}")
rm -f "$FIXTURE_ROOT/send-holds-working" "$FIXTURE_ROOT/send-accepted-at"
ui_message=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.delivery.messageId)')
[ -n "$ui_message" ] || fail "the UI-recall task had no exact message id"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-cross-recall\"},\"title\":\"Cross-thread recall\"}}}")
cross_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
cross_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"$cross_workspace\",\"thread\":\"$cross_thread\",\"messageId\":\"$ui_message\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a cross-thread message id did not remain non-recallable on that thread"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.outcome !== 'not-recallable') process.exit(1);
NODE
set_thread_turn "$ui_thread" ready 2026-08-25T10:52:00.000Z || fail "could not finish the prior UI-recall turn"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-ui-recall.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-ui-recall"*"still queued"*"stays armed"*) ;;
  *) fail "a cross-thread message id fabricated delivery for the queued task: $poll_line" ;;
esac
remove_fixture_message "$ui_thread" "$ui_message" || fail "could not emulate Playbot's UI recall"
set_thread_turn "$ui_thread" ready 2026-08-25T10:53:00.000Z || fail "could not settle the UI-recalled worker"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-ui-recall.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-ui-recall"*"delivery remains queued"*"stays armed"*) ;;
  *) fail "a UI-side recall fabricated exact-message delivery: $poll_line" ;;
esac
for kept in fm-autoarm-ui-recall.check.sh fm-autoarm-ui-recall.check-trust fm-autoarm-ui-recall.lane-poll; do
  [ -e "$FM_HOME_FIXTURE/state/$kept" ] || fail "the UI-recalled task lost $kept"
done
check_is_registered fm-autoarm-ui-recall || fail "the UI-recalled task lost its trust binding"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-lock-target\"},\"title\":\"Recall with unrelated lock\"}}}")
lock_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
lock_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
set_thread_turn "$lock_thread" working 2026-08-25T10:55:00.000Z || fail "could not stage the lock-target worker as busy"
printf 'yes\n' > "$FIXTURE_ROOT/send-holds-working"
out=$(home_dispatch "{\"project\":$worker_json,\"workspace\":\"$lock_workspace\",\"thread\":\"$lock_thread\",\"message\":\"Recall despite unrelated lock\",\"taskId\":\"fm-autoarm-lock-target\"}")
rm -f "$FIXTURE_ROOT/send-holds-working"
lock_message=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.delivery.messageId)')
hold_publication_lock "$FM_HOME_FIXTURE/state" fm-autoarm-failed-send || fail "could not hold an unrelated publication lock"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"$lock_workspace\",\"thread\":\"$lock_thread\",\"messageId\":\"$lock_message\"}}}")
release_publication_lock || fail "could not release the unrelated publication lock"
OUT="$out" MESSAGE_ID="$lock_message" node --no-warnings <<'NODE' || fail "an unrelated publication lock blocked exact-message recall"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.outcome !== 'recalled' || value.messageId !== process.env.MESSAGE_ID) process.exit(1);
NODE
pass "fm-playbot-lanes: exact-thread delivery and recall evidence stay ownership-safe"

# A worker whose chat is gone must not read as a silent, healthy worker, and it
# is just as finished as one that stopped, so it retires the same way.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-8\"},\"title\":\"Vanishing worker\",\"message\":\"Do the vanishing work\",\"taskId\":\"fm-autoarm-vanish\"}")
rm -f "$FIXTURE_ROOT/send-reconciles"
vanish_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
check_is_registered fm-autoarm-vanish || fail "the vanishing worker's poll was not armed"
FIXTURE_ROOT="$FIXTURE_ROOT" THREAD="$vanish_thread" node --no-warnings <<'NODE' || fail "could not archive the armed worker"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET archived = 1 WHERE id = ?').run(process.env.THREAD);
db.close();
NODE
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-vanish.check.sh")
case "$poll_line" in
  *"playbot lane fm-autoarm-vanish"*"no longer readable in Playbot state"*"retired itself"*) ;;
  *) fail "an unreadable worker chat was not reported and retired: $poll_line" ;;
esac
for leftover in fm-autoarm-vanish.check.sh fm-autoarm-vanish.check-trust fm-autoarm-vanish.lane-poll; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the retired poll left $leftover armed for a worker whose chat is gone"
done
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-reconciles"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-db-unreadable\"},\"title\":\"Unreadable delivered worker\",\"message\":\"Do the unreadable work\",\"taskId\":\"fm-autoarm-db-delivered\"}")
rm -f "$FIXTURE_ROOT/send-reconciles"
db_delivered_check="$FM_HOME_FIXTURE/state/fm-autoarm-db-delivered.check.sh"
db_delivered_trust="$FM_HOME_FIXTURE/state/fm-autoarm-db-delivered.check-trust"
mv "$PLAYBOT_DESKTOP_DIR/playbot.db" "$PLAYBOT_DESKTOP_DIR/playbot.db.unreadable"
poll_line=$(FM_TEST_BLOCK_CLEANUP="$db_delivered_trust" NODE_OPTIONS="--require=$retire_blocker" \
  bash "$db_delivered_check")
mv "$PLAYBOT_DESKTOP_DIR/playbot.db.unreadable" "$PLAYBOT_DESKTOP_DIR/playbot.db"
case "$poll_line" in
  *"fm-autoarm-db-delivered"*"supervision poll failed"*"task was delivered"*"retired itself"*"cleanup left orphaned artifacts"*) ;;
  *) fail "an unreadable delivered worker did not distinguish retirement from cleanup failure: $poll_line" ;;
esac
case "$poll_line" in
  *"this check is still armed"*) fail "an unreadable worker's removed check was falsely reported as still armed: $poll_line" ;;
  *) ;;
esac
[ ! -e "$db_delivered_check" ] || fail "the unreadable worker's executable check survived retirement"
[ -e "$db_delivered_trust" ] || fail "the unreadable-worker cleanup fixture did not preserve its orphaned trust"
[ ! -e "$FM_HOME_FIXTURE/state/fm-autoarm-db-delivered.lane-poll" ] \
  || fail "the unreadable-worker cleanup left an additional orphaned sidecar"
rm -f "$db_delivered_trust"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf 'yes\n' > "$FIXTURE_ROOT/send-non-object"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-db-unconfirmed\"},\"title\":\"Unreadable unconfirmed worker\",\"message\":\"Do the unconfirmed work\",\"taskId\":\"fm-autoarm-db-unconfirmed\"}")
rm -f "$FIXTURE_ROOT/send-non-object"
OUT="$out" node --no-warnings <<'NODE' || fail "the unreadable-restoration fixture did not begin with unknown delivery"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.delivery.state !== 'unknown' || value.supervision.armed !== true) process.exit(1);
NODE
mv "$PLAYBOT_DESKTOP_DIR/playbot.db" "$PLAYBOT_DESKTOP_DIR/playbot.db.unreadable"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-db-unconfirmed.check.sh")
case "$poll_line" in
  *"fm-autoarm-db-unconfirmed"*"supervision poll failed"*"unconfirmed"*"stays armed"*) ;;
  *) fail "an unreadable worker with unconfirmed delivery did not stay armed: $poll_line" ;;
esac
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-db-unconfirmed.check.sh")
mv "$PLAYBOT_DESKTOP_DIR/playbot.db.unreadable" "$PLAYBOT_DESKTOP_DIR/playbot.db"
[ -z "$poll_line" ] || fail "an unchanged unreadable worker repeated its wake: $poll_line"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-db-unconfirmed.check.sh")
case "$poll_line" in
  *"fm-autoarm-db-unconfirmed"*"delivery remains unknown"*"stays armed"*) ;;
  *) fail "restoring an unreadable database fabricated delivery and retired the poll: $poll_line" ;;
esac
check_is_registered fm-autoarm-db-unconfirmed \
  || fail "an unreadable worker with unconfirmed delivery lost its binding"
poll_line=$(bash "$FM_HOME_FIXTURE/state/fm-autoarm-db-unconfirmed.check.sh")
[ -z "$poll_line" ] || fail "an unchanged restored worker repeated its unconfirmed wake: $poll_line"
pass "fm-playbot-lanes: delivered unreadability retires while restored unknown delivery stays armed"

# Without a taskId the poll still has to exist, keyed on the workspace, and the
# result has to say that task teardown will not retire it.
out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch did not advertise fallback-compatible taskId input types"
const tools = JSON.parse(process.env.OUT).result.tools;
const taskId = tools.find(tool => tool.name === 'dispatch')?.inputSchema?.properties?.taskId;
const expected = ['array', 'boolean', 'null', 'number', 'object', 'string'];
if (!taskId || JSON.stringify([...taskId.type].sort()) !== JSON.stringify(expected)) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-3\"},\"title\":\"Unkeyed task\",\"message\":\"Do the unkeyed work\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "a dispatch without a taskId skipped arming instead of keying on the workspace"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true || value.supervision.taskIdSource !== 'workspace-id') process.exit(1);
if (value.supervision.taskId !== value.thread.workspaceId) process.exit(1);
if (value.supervision.check !== `state/${value.thread.workspaceId}.check.sh`) process.exit(1);
if (!value.supervision.note.includes('teardown will not retire it')) process.exit(1);
NODE
unkeyed_workspace=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.workspaceId)')
check_is_registered "$unkeyed_workspace" || fail "the workspace-keyed check was not bound in the trust store"
pass "fm-playbot-lanes: a dispatch without a taskId still arms a poll, keyed on the workspace"

# An explicit JSON null is what a client sends for an optional field it did not
# set, so it has to take the same workspace fallback. Coercing it would key the
# poll on the literal name "null", which no teardown matches and which a second
# unset dispatch would silently retarget off the first worker.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-9\"},\"title\":\"Null key\",\"message\":\"Do the null-keyed work\",\"taskId\":null}")
OUT="$out" node --no-warnings <<'NODE' || fail "a null taskId was coerced instead of taken as absent"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true || value.supervision.taskIdSource !== 'workspace-id') process.exit(1);
if (value.supervision.taskId !== value.thread.workspaceId) process.exit(1);
NODE
[ ! -e "$FM_HOME_FIXTURE/state/null.check.sh" ] \
  || fail "a null taskId armed a poll keyed on the literal name null"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-nonstring\"},\"title\":\"Non-string key\",\"message\":\"Do the non-string-keyed work\",\"taskId\":{\"unexpected\":true}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a non-string taskId did not take the workspace fallback"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true || value.supervision.taskIdSource !== 'workspace-id') process.exit(1);
if (value.supervision.taskId !== value.thread.workspaceId) process.exit(1);
NODE
pass "fm-playbot-lanes: null and non-string taskIds take the workspace fallback"

# A taskId that could not key a check is refused BEFORE anything is created or
# sent, because discovering it afterwards is exactly the unwatched worker.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-4\"},\"title\":\"Bad key\",\"message\":\"x\",\"taskId\":\"../escape\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "an unusable taskId was accepted"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('cannot key a watcher poll')) process.exit(1);
NODE
[ ! -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] \
  || fail "a dispatch refused for its taskId still created or sent something: $(cat "$FIXTURE_ROOT/ipc-calls.jsonl")"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-padded\"},\"title\":\"Padded key\",\"message\":\"x\",\"taskId\":\" fm-autoarm-padded \"}")
OUT="$out" node --no-warnings <<'NODE' || fail "a whitespace-padded explicit taskId was normalized instead of refused"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('cannot key a watcher poll')) process.exit(1);
NODE
[ ! -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] \
  || fail "a whitespace-padded taskId created or sent something before refusal: $(cat "$FIXTURE_ROOT/ipc-calls.jsonl")"
pass "fm-playbot-lanes: an unusable taskId is refused before any worker is created or sent to"

# Arming that fails must be loud in the result. A dispatch that silently created
# an unwatched worker is the whole defect, so the delivery verdict still lands
# beside a warning that says nothing is polling it.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-firstmate-home" \
  rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-5\"},\"title\":\"Unarmable\",\"message\":\"Do the unwatched work\",\"taskId\":\"fm-autoarm-unarmable\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "an arming failure was not reported loudly beside the delivered task"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('not a firstmate home')) process.exit(1);
if (!value.delivery || !value.thread) process.exit(1);
if (!value.warnings || !value.warnings[0].includes('SUPERVISION NOT ARMED')) process.exit(1);
if (!value.warnings[0].includes('nothing is polling it')) process.exit(1);
NODE
pass "fm-playbot-lanes: a dispatch whose arming failed says so instead of looking supervised"

# The trust boundary: this server writes an executable the watcher later runs, so
# it may only ever replace a check it generated. Another owner's check - a merged
# PR poll, most importantly - is left exactly as it was.
foreign="$FM_HOME_FIXTURE/state/fm-autoarm-foreign.check.sh"
printf '#!/usr/bin/env bash\nprintf "foreign check\\n"\n' > "$foreign"
chmod 0700 "$foreign"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-check-register.sh" fm-autoarm-foreign >/dev/null \
  || fail "could not register the foreign check the arming must refuse to replace"
foreign_before=$(cat "$foreign")
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-6\"},\"title\":\"Clobber\",\"message\":\"Do the clobbering work\",\"taskId\":\"fm-autoarm-foreign\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "arming over another owner's check was not refused"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('did not generate')) process.exit(1);
if (!value.warnings || !value.warnings[0].includes('SUPERVISION NOT ARMED')) process.exit(1);
NODE
[ "$(cat "$foreign")" = "$foreign_before" ] || fail "a refused arming still rewrote another owner's check"
check_is_registered fm-autoarm-foreign || fail "a refused arming broke the foreign check's own trust binding"
pass "fm-playbot-lanes: arming never replaces a check this server did not generate"

# The mirror of that rule, and the ordinary lifecycle it protects: the worker
# opens a PR, firstmate records it, and bin/fm-pr-check.sh arms a merged-PR poll
# on the same state/<id>.check.sh name. Left unguarded that publish replaces the
# lane poll and orphans its trust binding, which is the same unwatched worker
# moved later in the task's life, so the publish has to refuse by name instead.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-10\"},\"title\":\"PR collision\",\"message\":\"Do the reviewable work\",\"taskId\":\"fm-autoarm-pr\"}")
OUT="$out" node --no-warnings <<'NODE' || fail "the collision fixture's dispatch did not arm a poll"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true) process.exit(1);
NODE
lane_check="$FM_HOME_FIXTURE/state/fm-autoarm-pr.check.sh"
lane_before=$(cat "$lane_check")
fm_write_meta "$FM_HOME_FIXTURE/state/fm-autoarm-pr.meta" \
  "window=fm-fm-autoarm-pr" "endpoint_task_id=fm-autoarm-pr"
chmod 0600 "$FM_HOME_FIXTURE/state/fm-autoarm-pr.meta"
pr_status=0
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-pr-check.sh" fm-autoarm-pr \
  https://github.com/o/r/pull/41 > "$FIXTURE_ROOT/pr-collide.out" 2>&1 || pr_status=$?
[ "$pr_status" != 0 ] || fail "arming a merged-PR poll over a lane poll reported success: $(cat "$FIXTURE_ROOT/pr-collide.out")"
collide=$(cat "$FIXTURE_ROOT/pr-collide.out")
case "$collide" in
  *"fm-playbot-lanes.mjs"*"fm-autoarm-pr"*) ;;
  *) fail "the refusal did not name both owners and the task id: $collide" ;;
esac
case "$collide" in
  *"pr= was recorded for task fm-autoarm-pr"*"merge detection was not armed"*"collision lasts until proven delivery lets the lane poll self-retire"*"failed, recalled, or unconfirmed delivery stays armed"*) ;;
  *) fail "the refusal did not say what was recorded, what was lost, and when the collision can persist: $collide" ;;
esac
case "$collide" in
  *"different task id"*|*"retire that lane poll"*) fail "the refusal advised an unsupported or identity-breaking workaround: $collide" ;;
  *) ;;
esac
case "$collide" in
  *"armed: state/fm-autoarm-pr.check.sh"*) fail "the refused publish still reported the poll as armed: $collide" ;;
  *) ;;
esac
[ "$(cat "$lane_check")" = "$lane_before" ] || fail "the refused PR poll still replaced the lane poll's program"
[ "$(check_file_mode "$lane_check")" = 700 ] || fail "the refused PR poll changed the lane poll's mode"
check_is_registered fm-autoarm-pr || fail "the refused PR poll broke the lane poll's trust binding"
for leftover in fm-autoarm-pr.pr-poll fm-autoarm-pr.pr-poll-registration; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "the refused PR poll left $leftover behind beside another owner's check"
done
pass "fm-playbot-lanes: arming a merged-PR poll over a lane poll refuses by name and leaves it intact"

race_bin="$FIXTURE_ROOT/race-bin"
mkdir -p "$race_bin"
cat > "$race_bin/mv" <<'SH'
#!/usr/bin/env bash
set -u
source_path=${@: -2:1}
destination=${@: -1}
case "$source_path:$destination" in
  *"/.fm-pr-poll-check."*":$FM_TEST_BLOCK_PR_CHECK")
    : > "$FM_TEST_RACE_ENTERED"
    while [ ! -e "$FM_TEST_RACE_RELEASE" ]; do sleep 0.05; done
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
chmod 0700 "$race_bin/mv"

pr_first_id=fm-autoarm-race-pr-first
fm_write_meta "$FM_HOME_FIXTURE/state/$pr_first_id.meta" \
  "window=fm-$pr_first_id" "endpoint_task_id=$pr_first_id"
chmod 0600 "$FM_HOME_FIXTURE/state/$pr_first_id.meta"
pr_first_entered="$FIXTURE_ROOT/pr-first-entered"
pr_first_release="$FIXTURE_ROOT/pr-first-release"
rm -f "$pr_first_entered" "$pr_first_release"
FM_TEST_REAL_MV=$(command -v mv) FM_TEST_BLOCK_PR_CHECK="$FM_HOME_FIXTURE/state/$pr_first_id.check.sh" \
  FM_TEST_RACE_ENTERED="$pr_first_entered" FM_TEST_RACE_RELEASE="$pr_first_release" \
  FM_HOME="$FM_HOME_FIXTURE" PATH="$race_bin:$PATH" \
  "$ROOT/bin/fm-pr-check.sh" "$pr_first_id" https://github.com/o/r/pull/51 \
  > "$FIXTURE_ROOT/pr-first.out" 2>&1 &
pr_first_pid=$!
wait_for_file "$pr_first_entered" || fail "the PR-first race never reached its publish boundary"
home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$pr_first_id\"},\"title\":\"PR-first collision\",\"message\":\"Do the PR-first work\",\"taskId\":\"$pr_first_id\"}" \
  > "$FIXTURE_ROOT/pr-first-lane.out" &
pr_first_lane_pid=$!
sleep 0.5
kill -0 "$pr_first_lane_pid" 2>/dev/null \
  || fail "lane arming crossed the PR owner's inspect-to-publish boundary instead of waiting"
: > "$pr_first_release"
wait "$pr_first_pid" || fail "the PR-first owner failed after its publication lock was released: $(cat "$FIXTURE_ROOT/pr-first.out")"
wait "$pr_first_lane_pid" || fail "the PR-first collision dispatch failed"
OUT=$(cat "$FIXTURE_ROOT/pr-first-lane.out") node --no-warnings <<'NODE' \
  || fail "lane arming did not refuse the PR poll that won the publication lock"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('did not generate')) process.exit(1);
NODE
pr_poll_is_valid "$pr_first_id" || fail "the lane owner overwrote the PR poll after waiting for its lock"

lane_pause="$FIXTURE_ROOT/pause-lane-rename.cjs"
cat > "$lane_pause" <<'NODE'
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const originalRenameSync = fs.renameSync;
fs.renameSync = function(source, destination) {
  if (path.resolve(String(destination)) === path.resolve(process.env.FM_TEST_BLOCK_LANE_CHECK)) {
    fs.writeFileSync(process.env.FM_TEST_RACE_ENTERED, 'entered\n');
    while (!fs.existsSync(process.env.FM_TEST_RACE_RELEASE)) {
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  }
  return originalRenameSync.call(this, source, destination);
};
NODE
lane_first_id=fm-autoarm-race-lane-first
fm_write_meta "$FM_HOME_FIXTURE/state/$lane_first_id.meta" \
  "window=fm-$lane_first_id" "endpoint_task_id=$lane_first_id"
chmod 0600 "$FM_HOME_FIXTURE/state/$lane_first_id.meta"
lane_first_entered="$FIXTURE_ROOT/lane-first-entered"
lane_first_release="$FIXTURE_ROOT/lane-first-release"
rm -f "$lane_first_entered" "$lane_first_release"
FM_TEST_BLOCK_LANE_CHECK="$FM_HOME_FIXTURE/state/$lane_first_id.check.sh" \
  FM_TEST_RACE_ENTERED="$lane_first_entered" FM_TEST_RACE_RELEASE="$lane_first_release" \
  NODE_OPTIONS="--require=$lane_pause" \
  home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$lane_first_id\"},\"title\":\"Lane-first collision\",\"message\":\"Do the lane-first work\",\"taskId\":\"$lane_first_id\"}" \
  > "$FIXTURE_ROOT/lane-first.out" &
lane_first_pid=$!
wait_for_file "$lane_first_entered" || fail "the lane-first race never reached its publish boundary"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-pr-check.sh" "$lane_first_id" \
  https://github.com/o/r/pull/52 > "$FIXTURE_ROOT/lane-first-pr.out" 2>&1 &
lane_first_pr_pid=$!
sleep 0.5
kill -0 "$lane_first_pr_pid" 2>/dev/null \
  || fail "PR publication crossed the lane owner's inspect-to-bind boundary instead of waiting"
: > "$lane_first_release"
wait "$lane_first_pid" || fail "the lane-first dispatch failed after its publication lock was released"
lane_first_pr_status=0
wait "$lane_first_pr_pid" || lane_first_pr_status=$?
[ "$lane_first_pr_status" = 3 ] \
  || fail "the PR owner returned $lane_first_pr_status instead of collision after the lane won: $(cat "$FIXTURE_ROOT/lane-first-pr.out")"
OUT=$(cat "$FIXTURE_ROOT/lane-first.out") node --no-warnings <<'NODE' \
  || fail "the lane owner that won the publication lock did not remain armed"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true) process.exit(1);
NODE
check_is_registered "$lane_first_id" || fail "the waiting PR owner overwrote the lane poll or its binding"

dead_lane_id=fm-autoarm-dead-lock-lane
stage_pid_reused_publication_lock "$FM_HOME_FIXTURE/state" "$dead_lane_id" \
  || fail "could not stage a publication lock whose dead owner PID was reused"
out=$(home_dispatch "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$dead_lane_id\"},\"title\":\"Dead lock lane\",\"message\":\"Recover the dead lane lock\",\"taskId\":\"$dead_lane_id\"}")
kill "$PID_REUSE_PROCESS" 2>/dev/null || true
wait "$PID_REUSE_PROCESS" 2>/dev/null || true
PID_REUSE_PROCESS=
OUT="$out" node --no-warnings <<'NODE' || fail "lane arming did not recover a publication lock after PID reuse"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== true) process.exit(1);
NODE
check_is_registered "$dead_lane_id" || fail "PID-reuse recovery did not leave the lane poll registered"

dead_pr_id=fm-autoarm-dead-lock-pr
fm_write_meta "$FM_HOME_FIXTURE/state/$dead_pr_id.meta" \
  "window=fm-$dead_pr_id" "endpoint_task_id=$dead_pr_id"
chmod 0600 "$FM_HOME_FIXTURE/state/$dead_pr_id.meta"
orphan_publication_lock "$FM_HOME_FIXTURE/state" "$dead_pr_id" \
  || fail "could not leave a dead PR-owner publication lock"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-pr-check.sh" "$dead_pr_id" \
  https://github.com/o/r/pull/53 > "$FIXTURE_ROOT/dead-pr.out" 2>&1 \
  || fail "PR publication did not recover a verifiably dead lock: $(cat "$FIXTURE_ROOT/dead-pr.out")"
pr_poll_is_valid "$dead_pr_id" || fail "dead-lock recovery did not publish a valid PR poll"
pass "fm-playbot-lanes: concurrent owners serialize and dead or PID-reused publication locks recover"

retired_task_id=fm-autoarm-retired-remote
retired_meta="$FM_HOME_FIXTURE/state/$retired_task_id.meta"
retired_registry="$FM_HOME_FIXTURE/data/secondmates.md"
retired_home="$FIXTURE_ROOT/retired-remote-home"
cat > "$retired_meta" <<EOF
window=remote:$retired_task_id
kind=secondmate
spawn_gen=fixture-$retired_task_id
remote_host=remote-test
remote_root=$ROOT
home=$retired_home
EOF
printf '%s\n' "- $retired_task_id - Retired remote fixture (host: remote-test; root: $ROOT; home: $retired_home; scope: test; projects: none; added 2026-09-02)" \
  > "$retired_registry"
printf 'old check\n' > "$FM_HOME_FIXTURE/state/$retired_task_id.check.sh"
printf 'old trust\n' > "$FM_HOME_FIXTURE/state/$retired_task_id.check-trust"
printf 'old lane\n' > "$FM_HOME_FIXTURE/state/$retired_task_id.lane-poll"
retire_bin="$FIXTURE_ROOT/retire-bin"
mkdir -p "$retire_bin"
real_mv=$(command -v mv)
cat > "$retire_bin/mv" <<'SH'
#!/usr/bin/env bash
set -u
destination=${@: -1}
if [ "$destination" = "$FM_TEST_RETIRE_REGISTRY" ]; then
  : > "$FM_TEST_RETIRE_ENTERED"
  while [ ! -e "$FM_TEST_RETIRE_RELEASE" ]; do sleep 0.05; done
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
chmod 0700 "$retire_bin/mv"
cat > "$retire_bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod 0700 "$retire_bin/ssh"
retire_entered="$FIXTURE_ROOT/retire-entered"
retire_release="$FIXTURE_ROOT/retire-release"
rm -f "$retire_entered" "$retire_release" "$FIXTURE_ROOT/retired-publisher.out"
env -u NO_MISTAKES_GATE FM_HOME="$FM_HOME_FIXTURE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SSH_BIN="$retire_bin/ssh" FM_TEST_RETIRE_REGISTRY="$retired_registry" \
  FM_TEST_RETIRE_ENTERED="$retire_entered" FM_TEST_RETIRE_RELEASE="$retire_release" \
  FM_TEST_REAL_MV="$real_mv" PATH="$retire_bin:$PATH" \
  "$ROOT/bin/fm-teardown.sh" "$retired_task_id" > "$FIXTURE_ROOT/retired-teardown.out" 2>&1 &
retired_teardown_pid=$!
wait_for_file "$retire_entered" || fail "remote teardown never reached registry retirement under the publication lock"
FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch \
  "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$retired_task_id\"},\"title\":\"Retired publisher\",\"message\":\"Do not republish this task\",\"taskId\":\"$retired_task_id\"}" \
  > "$FIXTURE_ROOT/retired-publisher.out" &
retired_publisher_pid=$!
sleep 0.5
kill -0 "$retired_publisher_pid" 2>/dev/null \
  || fail "task-keyed publisher did not wait for remote teardown's publication lock"
assert_absent "$FM_HOME_FIXTURE/state/$retired_task_id.check.sh" \
  "remote teardown retained the old runnable check inside its publication boundary"
: > "$retire_release"
wait "$retired_teardown_pid" \
  || fail "remote teardown failed while retiring the publication identity: $(cat "$FIXTURE_ROOT/retired-teardown.out")"
wait "$retired_publisher_pid" || fail "blocked task-keyed publisher failed to return its refusal"
OUT=$(cat "$FIXTURE_ROOT/retired-publisher.out") node --no-warnings <<'NODE' \
  || fail "publisher did not refuse the task identity retired ahead of its lock acquisition"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('retired or unavailable')) process.exit(1);
NODE
for leftover in "$retired_task_id.check.sh" "$retired_task_id.check-trust" "$retired_task_id.lane-poll"; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "retired task publisher recreated $leftover after teardown"
done
assert_absent "$retired_meta" "remote teardown left retired task metadata"
assert_no_grep "- $retired_task_id " "$retired_registry" "remote teardown left the retired registry route"
pass "fm-playbot-lanes: remote teardown retires identity before a blocked task publisher can publish"

retired_pr_task_id=fm-autoarm-retired-remote-pr
retired_pr_meta="$FM_HOME_FIXTURE/state/$retired_pr_task_id.meta"
cat > "$retired_pr_meta" <<EOF
window=remote:$retired_pr_task_id
kind=secondmate
spawn_gen=fixture-$retired_pr_task_id
remote_host=remote-test
remote_root=$ROOT
home=$retired_home
EOF
chmod 0600 "$retired_pr_meta"
printf '%s\n' "- $retired_pr_task_id - Retired remote PR fixture (host: remote-test; root: $ROOT; home: $retired_home; scope: test; projects: none; added 2026-09-02)" \
  > "$retired_registry"
retired_pr_bin="$FIXTURE_ROOT/retired-pr-bin"
mkdir -p "$retired_pr_bin"
real_ln=$(command -v ln)
cat > "$retired_pr_bin/ln" <<'SH'
#!/usr/bin/env bash
set -u
destination=${@: -1}
if [ "$destination" = "$FM_TEST_PR_PUBLICATION_LOCK" ]; then
  : > "$FM_TEST_PR_PUBLISH_ENTERED"
  while [ ! -e "$FM_TEST_PR_PUBLISH_RELEASE" ]; do sleep 0.05; done
fi
exec "$FM_TEST_REAL_LN" "$@"
SH
chmod 0700 "$retired_pr_bin/ln"
retired_pr_entered="$FIXTURE_ROOT/retired-pr-entered"
retired_pr_release="$FIXTURE_ROOT/retired-pr-release"
rm -f "$retired_pr_entered" "$retired_pr_release"
FM_HOME="$FM_HOME_FIXTURE" FM_TEST_REAL_LN="$real_ln" \
  FM_TEST_PR_PUBLICATION_LOCK="$FM_HOME_FIXTURE/state/.$retired_pr_task_id.check-publish.lock" \
  FM_TEST_PR_PUBLISH_ENTERED="$retired_pr_entered" FM_TEST_PR_PUBLISH_RELEASE="$retired_pr_release" \
  PATH="$retired_pr_bin:$PATH" "$ROOT/bin/fm-pr-check.sh" "$retired_pr_task_id" \
  https://github.com/o/r/pull/54 > "$FIXTURE_ROOT/retired-pr-publisher.out" 2>&1 &
retired_pr_publisher_pid=$!
wait_for_file "$retired_pr_entered" \
  || fail "remote PR publisher did not prepare its poll before publication"
env -u NO_MISTAKES_GATE FM_HOME="$FM_HOME_FIXTURE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SSH_BIN="$retire_bin/ssh" "$ROOT/bin/fm-teardown.sh" "$retired_pr_task_id" \
  > "$FIXTURE_ROOT/retired-pr-teardown.out" 2>&1 \
  || fail "remote teardown failed ahead of a prepared PR publisher: $(cat "$FIXTURE_ROOT/retired-pr-teardown.out")"
assert_absent "$retired_pr_meta" "remote teardown left metadata before releasing the prepared PR publisher"
assert_no_grep "- $retired_pr_task_id " "$retired_registry" \
  "remote teardown left the route before releasing the prepared PR publisher"
: > "$retired_pr_release"
if wait "$retired_pr_publisher_pid"; then
  fail "prepared PR publisher accepted a task identity retired before publication"
fi
for leftover in "$retired_pr_task_id.check.sh" "$retired_pr_task_id.check-trust" \
  "$retired_pr_task_id.pr-poll" "$retired_pr_task_id.pr-poll-registration" \
  "$retired_pr_task_id.lane-poll"; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "prepared PR publisher recreated $leftover after remote teardown"
done
pass "fm-playbot-lanes: remote teardown blocks prepared PR poll republication"

retired_writer_bin="$FIXTURE_ROOT/retired-writer-bin"
mkdir -p "$retired_writer_bin"
cat > "$retired_writer_bin/ln" <<'SH'
#!/usr/bin/env bash
set -u
destination=${@: -1}
if [ "$destination" = "$FM_TEST_BLOCK_PUBLICATION_LOCK" ]; then
  : > "$FM_TEST_BLOCKED_PUBLISH_ENTERED"
  while [ ! -e "$FM_TEST_BLOCKED_PUBLISH_RELEASE" ]; do sleep 0.05; done
fi
exec "$FM_TEST_REAL_LN" "$@"
SH
chmod 0700 "$retired_writer_bin/ln"

reuse_task_id=fm-autoarm-reused-task
reuse_meta="$FM_HOME_FIXTURE/state/$reuse_task_id.meta"
printf '%s\n' 'kind=ship' 'spawn_gen=spawn-old' > "$reuse_meta"
chmod 0600 "$reuse_meta"
reuse_publish_entered="$FIXTURE_ROOT/reuse-publish-entered"
reuse_publish_release="$FIXTURE_ROOT/reuse-publish-release"
rm -f "$reuse_publish_entered" "$reuse_publish_release"
FM_TEST_PRESERVE_TASK_IDENTITY=1 FM_TEST_REAL_LN="$real_ln" \
  FM_TEST_BLOCK_PUBLICATION_LOCK="$FM_HOME_FIXTURE/state/.$reuse_task_id.check-publish.lock" \
  FM_TEST_BLOCKED_PUBLISH_ENTERED="$reuse_publish_entered" \
  FM_TEST_BLOCKED_PUBLISH_RELEASE="$reuse_publish_release" \
  PATH="$retired_writer_bin:$PATH" home_dispatch \
  "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$reuse_task_id\"},\"title\":\"Reused task publisher\",\"message\":\"Do not bind this old worker to a replacement task\",\"taskId\":\"$reuse_task_id\"}" \
  > "$FIXTURE_ROOT/reuse-publisher.out" &
reuse_publisher_pid=$!
wait_for_file "$reuse_publish_entered" \
  || fail "task reuse publisher did not block after capturing its incarnation"
rm -f "$reuse_meta"
printf '%s\n' 'kind=ship' 'spawn_gen=spawn-new' > "$reuse_meta"
chmod 0600 "$reuse_meta"
: > "$reuse_publish_release"
wait "$reuse_publisher_pid" || fail "task reuse publisher did not return its refusal"
OUT=$(cat "$FIXTURE_ROOT/reuse-publisher.out") node --no-warnings <<'NODE' \
  || fail "old blocked publisher armed against a replacement task incarnation"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('retired or unavailable')) process.exit(1);
NODE
for leftover in "$reuse_task_id.check.sh" "$reuse_task_id.check-trust" "$reuse_task_id.lane-poll"; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "old blocked publisher created $leftover for a replacement task incarnation"
done
pass "fm-playbot-lanes: blocked publishers reject replacement task incarnations"

retired_receipt_task_id=fm-autoarm-retired-remote-receipt
retired_receipt_meta="$FM_HOME_FIXTURE/state/$retired_receipt_task_id.meta"
cat > "$retired_receipt_meta" <<EOF
window=remote:$retired_receipt_task_id
kind=secondmate
spawn_gen=fixture-$retired_receipt_task_id
remote_host=remote-test
remote_root=$ROOT
home=$retired_home
EOF
chmod 0600 "$retired_receipt_meta"
printf '%s\n' "- $retired_receipt_task_id - Retired remote receipt fixture (host: remote-test; root: $ROOT; home: $retired_home; scope: test; projects: none; added 2026-09-02)" \
  > "$retired_registry"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-pr-check.sh" "$retired_receipt_task_id" \
  https://github.com/o/r/pull/55 > "$FIXTURE_ROOT/retired-receipt-seed.out" 2>&1 \
  || fail "could not seed the retirement receipt publisher: $(cat "$FIXTURE_ROOT/retired-receipt-seed.out")"
retired_receipt_entered="$FIXTURE_ROOT/retired-receipt-entered"
retired_receipt_release="$FIXTURE_ROOT/retired-receipt-release"
rm -f "$retired_receipt_entered" "$retired_receipt_release"
FM_TEST_REAL_LN="$real_ln" \
  FM_TEST_BLOCK_PUBLICATION_LOCK="$FM_HOME_FIXTURE/state/.$retired_receipt_task_id.check-publish.lock" \
  FM_TEST_BLOCKED_PUBLISH_ENTERED="$retired_receipt_entered" \
  FM_TEST_BLOCKED_PUBLISH_RELEASE="$retired_receipt_release" \
  PATH="$retired_writer_bin:$PATH" bash -c '
    . "$1"
    fm_pr_poll_snapshot_capture "$2" "$3" "$4" || exit 1
    fm_pr_poll_retirement_publish "$2" "$3" "$4" merged
  ' _ "$ROOT/bin/fm-pr-lib.sh" "$FM_HOME_FIXTURE/state" "$retired_receipt_task_id" \
  "$ROOT/bin/fm-pr-poll.sh" > "$FIXTURE_ROOT/retired-receipt-publisher.out" 2>&1 &
retired_receipt_pid=$!
wait_for_file "$retired_receipt_entered" \
  || fail "retirement receipt publisher did not reach its task publication boundary"
env -u NO_MISTAKES_GATE FM_HOME="$FM_HOME_FIXTURE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SSH_BIN="$retire_bin/ssh" "$ROOT/bin/fm-teardown.sh" "$retired_receipt_task_id" \
  > "$FIXTURE_ROOT/retired-receipt-teardown.out" 2>&1 \
  || fail "remote teardown failed ahead of a blocked receipt publisher: $(cat "$FIXTURE_ROOT/retired-receipt-teardown.out")"
: > "$retired_receipt_release"
if wait "$retired_receipt_pid"; then
  fail "retirement receipt publisher accepted a task identity retired before publication"
fi
for leftover in "$retired_receipt_task_id.check.sh" "$retired_receipt_task_id.check-trust" \
  "$retired_receipt_task_id.pr-poll" "$retired_receipt_task_id.pr-poll-registration" \
  "$retired_receipt_task_id.pr-poll-retirement" "$retired_receipt_task_id.lane-poll"; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "retirement receipt publisher recreated $leftover after remote teardown"
done
assert_absent "$retired_receipt_meta" "remote teardown left receipt task metadata"
assert_no_grep "- $retired_receipt_task_id " "$retired_registry" \
  "remote teardown left the receipt task route"
pass "fm-playbot-lanes: remote teardown blocks retirement receipt republication"

rollback_receipt_task_id=fm-autoarm-receipt-rollback
rollback_receipt_meta="$FM_HOME_FIXTURE/state/$rollback_receipt_task_id.meta"
printf 'kind=ship\n' > "$rollback_receipt_meta"
chmod 0600 "$rollback_receipt_meta"
FM_HOME="$FM_HOME_FIXTURE" "$ROOT/bin/fm-pr-check.sh" "$rollback_receipt_task_id" \
  https://github.com/o/r/pull/56 > "$FIXTURE_ROOT/rollback-receipt-seed.out" 2>&1 \
  || fail "could not seed the receipt rollback publisher: $(cat "$FIXTURE_ROOT/rollback-receipt-seed.out")"
rollback_receipt_bin="$FIXTURE_ROOT/rollback-receipt-bin"
mkdir -p "$rollback_receipt_bin"
cat > "$rollback_receipt_bin/mv" <<'SH'
#!/usr/bin/env bash
set -u
destination=${@: -1}
"$FM_TEST_REAL_MV" "$@" || exit $?
if [ "$destination" = "$FM_TEST_ROLLBACK_RECEIPT" ]; then
  rm -f -- "$FM_TEST_ROLLBACK_META"
fi
SH
chmod 0700 "$rollback_receipt_bin/mv"
if FM_TEST_REAL_MV="$real_mv" \
  FM_TEST_ROLLBACK_RECEIPT="$FM_HOME_FIXTURE/state/$rollback_receipt_task_id.pr-poll-retirement" \
  FM_TEST_ROLLBACK_META="$rollback_receipt_meta" PATH="$rollback_receipt_bin:$PATH" bash -c '
    . "$1"
    fm_pr_poll_snapshot_capture "$2" "$3" "$4" || exit 1
    fm_pr_poll_retirement_publish "$2" "$3" "$4" merged
  ' _ "$ROOT/bin/fm-pr-lib.sh" "$FM_HOME_FIXTURE/state" "$rollback_receipt_task_id" \
  "$ROOT/bin/fm-pr-poll.sh" > "$FIXTURE_ROOT/rollback-receipt.out" 2>&1; then
  fail "retirement receipt publisher accepted failed final validation"
fi
assert_absent "$FM_HOME_FIXTURE/state/$rollback_receipt_task_id.pr-poll-retirement" \
  "retirement receipt publisher retained a receipt after final validation failed"
rm -f "$FM_HOME_FIXTURE/state/$rollback_receipt_task_id.check.sh" \
  "$FM_HOME_FIXTURE/state/$rollback_receipt_task_id.pr-poll" \
  "$FM_HOME_FIXTURE/state/$rollback_receipt_task_id.pr-poll-registration"
pass "fm-playbot-lanes: failed retirement receipt validation rolls publication back"

local_race_task_id=fm-autoarm-retired-local-pr
local_race_meta="$FM_HOME_FIXTURE/state/$local_race_task_id.meta"
cat > "$local_race_meta" <<EOF
window=firstmate:fm-$local_race_task_id
spawn_gen=fixture-$local_race_task_id
worktree=$FIXTURE_ROOT/missing-local-race-worktree
project=$FIXTURE_ROOT/worker
kind=ship
mode=local-only
EOF
chmod 0600 "$local_race_meta"
local_race_publish_entered="$FIXTURE_ROOT/local-race-publish-entered"
local_race_publish_release="$FIXTURE_ROOT/local-race-publish-release"
rm -f "$local_race_publish_entered" "$local_race_publish_release"
FM_HOME="$FM_HOME_FIXTURE" FM_TEST_REAL_LN="$real_ln" \
  FM_TEST_BLOCK_PUBLICATION_LOCK="$FM_HOME_FIXTURE/state/.$local_race_task_id.check-publish.lock" \
  FM_TEST_BLOCKED_PUBLISH_ENTERED="$local_race_publish_entered" \
  FM_TEST_BLOCKED_PUBLISH_RELEASE="$local_race_publish_release" \
  PATH="$retired_writer_bin:$PATH" "$ROOT/bin/fm-pr-check.sh" "$local_race_task_id" \
  https://github.com/o/r/pull/57 > "$FIXTURE_ROOT/local-race-publisher.out" 2>&1 &
local_race_publisher_pid=$!
wait_for_file "$local_race_publish_entered" \
  || fail "local PR publisher did not prepare its poll before publication"
local_race_bin="$FIXTURE_ROOT/local-race-bin"
mkdir -p "$local_race_bin"
real_rm=$(command -v rm)
cat > "$local_race_bin/rm" <<'SH'
#!/usr/bin/env bash
set -u
for target in "$@"; do
  if [ "$target" = "$FM_TEST_LOCAL_META" ]; then
    : > "$FM_TEST_LOCAL_RETIRE_ENTERED"
    while [ ! -e "$FM_TEST_LOCAL_RETIRE_RELEASE" ]; do sleep 0.05; done
    break
  fi
done
exec "$FM_TEST_REAL_RM" "$@"
SH
chmod 0700 "$local_race_bin/rm"
cat > "$local_race_bin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod 0700 "$local_race_bin/tmux"
local_race_retire_entered="$FIXTURE_ROOT/local-race-retire-entered"
local_race_retire_release="$FIXTURE_ROOT/local-race-retire-release"
rm -f "$local_race_retire_entered" "$local_race_retire_release"
env -u NO_MISTAKES_GATE FM_HOME="$FM_HOME_FIXTURE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_TEST_LOCAL_META="$local_race_meta" \
  FM_TEST_LOCAL_RETIRE_ENTERED="$local_race_retire_entered" \
  FM_TEST_LOCAL_RETIRE_RELEASE="$local_race_retire_release" FM_TEST_REAL_RM="$real_rm" \
  PATH="$local_race_bin:$PATH" "$ROOT/bin/fm-teardown.sh" "$local_race_task_id" --force \
  > "$FIXTURE_ROOT/local-race-teardown.out" 2>&1 &
local_race_teardown_pid=$!
wait_for_file "$local_race_retire_entered" \
  || fail "local teardown never reached metadata retirement under the publication lock: $(cat "$FIXTURE_ROOT/local-race-teardown.out")"
: > "$local_race_publish_release"
sleep 0.5
kill -0 "$local_race_publisher_pid" 2>/dev/null \
  || fail "prepared PR publisher did not wait through local metadata retirement"
: > "$local_race_retire_release"
wait "$local_race_teardown_pid" \
  || fail "local teardown failed while retiring publication identity: $(cat "$FIXTURE_ROOT/local-race-teardown.out")"
if wait "$local_race_publisher_pid"; then
  fail "prepared PR publisher accepted a locally retired task identity"
fi
for leftover in "$local_race_task_id.check.sh" "$local_race_task_id.check-trust" \
  "$local_race_task_id.pr-poll" "$local_race_task_id.pr-poll-registration" \
  "$local_race_task_id.pr-poll-retirement" "$local_race_task_id.lane-poll"; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "prepared PR publisher recreated $leftover after local teardown"
done
assert_absent "$local_race_meta" "local teardown left retired task metadata"
pass "fm-playbot-lanes: local teardown blocks prepared PR poll republication"

override_home="$FIXTURE_ROOT/override-home"
override_state="$FIXTURE_ROOT/independent-state"
override_data="$FIXTURE_ROOT/independent-data"
mkdir -p "$override_home" "$override_state" "$override_data"
printf '%s\n' fm-pr-check-migration-scan-v1 > "$override_state/.pr-check-migration-scan-v1"
printf '%s\n' fm-pr-check-migration-v1 > "$override_state/.pr-check-migration-v1"
chmod 0600 "$override_state/.pr-check-migration-scan-v1" \
  "$override_state/.pr-check-migration-v1"
override_task_id=fm-autoarm-independent-data-route
cat > "$override_state/$override_task_id.meta" <<EOF
window=remote:$override_task_id
kind=secondmate
remote_host=remote-test
remote_root=$ROOT
home=$retired_home
EOF
chmod 0600 "$override_state/$override_task_id.meta"
printf '%s\n' "- $override_task_id - Independent data fixture (host: remote-test; root: $ROOT; home: $retired_home; scope: test; projects: none; added 2026-09-03)" \
  > "$override_data/secondmates.md"
FM_HOME="$override_home" FM_STATE_OVERRIDE="$override_state" FM_DATA_OVERRIDE="$override_data" \
  "$ROOT/bin/fm-pr-check.sh" "$override_task_id" https://github.com/o/r/pull/58 \
  > "$FIXTURE_ROOT/override-publisher.out" 2>&1 \
  || fail "configured independent data route was treated as retired: $(cat "$FIXTURE_ROOT/override-publisher.out")"
bash -c '
  . "$1"
  fm_pr_poll_artifacts_valid "$2" "$3" "$4"
' _ "$ROOT/bin/fm-pr-lib.sh" "$override_state" "$override_task_id" \
  "$ROOT/bin/fm-pr-poll.sh" \
  || fail "independent state and data overrides did not publish a valid PR poll"
pass "fm-playbot-lanes: publication honors independent state and data overrides"

partial_task_id=fm-autoarm-partial-remote
partial_meta="$FM_HOME_FIXTURE/state/$partial_task_id.meta"
cat > "$partial_meta" <<EOF
window=remote:$partial_task_id
kind=secondmate
spawn_gen=fixture-$partial_task_id
remote_host=remote-test
remote_root=$ROOT
home=$retired_home
EOF
printf '%s\n' "- $partial_task_id - Partial remote fixture (host: remote-test; root: $ROOT; home: $retired_home; scope: test; projects: none; added 2026-09-02)" \
  > "$retired_registry"
printf 'old check\n' > "$FM_HOME_FIXTURE/state/$partial_task_id.check.sh"
printf 'old trust\n' > "$FM_HOME_FIXTURE/state/$partial_task_id.check-trust"
printf 'old lane\n' > "$FM_HOME_FIXTURE/state/$partial_task_id.lane-poll"
printf 'malformed\n' > "$FM_HOME_FIXTURE/state/.status-presentation-cursor"
rm -f "$retire_entered" "$retire_release" "$FIXTURE_ROOT/partial-publisher.out"
env -u NO_MISTAKES_GATE FM_HOME="$FM_HOME_FIXTURE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_SSH_BIN="$retire_bin/ssh" FM_TEST_RETIRE_REGISTRY="$retired_registry" \
  FM_TEST_RETIRE_ENTERED="$retire_entered" FM_TEST_RETIRE_RELEASE="$retire_release" \
  FM_TEST_REAL_MV="$real_mv" PATH="$retire_bin:$PATH" \
  "$ROOT/bin/fm-teardown.sh" "$partial_task_id" > "$FIXTURE_ROOT/partial-teardown.out" 2>&1 &
partial_teardown_pid=$!
wait_for_file "$retire_entered" || fail "partial remote teardown never reached registry retirement under the publication lock"
FM_TEST_PRESERVE_TASK_IDENTITY=1 home_dispatch \
  "{\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"$partial_task_id\"},\"title\":\"Partial retirement publisher\",\"message\":\"Do not republish this task\",\"taskId\":\"$partial_task_id\"}" \
  > "$FIXTURE_ROOT/partial-publisher.out" &
partial_publisher_pid=$!
sleep 0.5
kill -0 "$partial_publisher_pid" 2>/dev/null \
  || fail "task-keyed publisher did not wait for partial remote teardown's publication lock"
: > "$retire_release"
if wait "$partial_teardown_pid"; then
  fail "remote teardown ignored malformed presentation state after retiring its route"
fi
assert_present "$partial_meta" "partial remote teardown removed metadata after presentation cleanup failed"
assert_no_grep "- $partial_task_id " "$retired_registry" "partial remote teardown retained its retired registry route"
wait "$partial_publisher_pid" || fail "publisher blocked behind partial teardown failed to return its refusal"
OUT=$(cat "$FIXTURE_ROOT/partial-publisher.out") node --no-warnings <<'NODE' \
  || fail "publisher accepted route-absent remote secondmate metadata"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.armed !== false) process.exit(1);
if (!value.supervision.problem.includes('retired or unavailable')) process.exit(1);
NODE
for leftover in "$partial_task_id.check.sh" "$partial_task_id.check-trust" "$partial_task_id.lane-poll"; do
  [ ! -e "$FM_HOME_FIXTURE/state/$leftover" ] \
    || fail "route-absent task publisher recreated $leftover after partial teardown"
done
rm -f "$FM_HOME_FIXTURE/state/.status-presentation-cursor"
pass "fm-playbot-lanes: route-absent remote metadata cannot republish after partial teardown"

# A Playbot-chat caller has routed wakes already, so it must get none of this -
# and the result must say which path it took rather than leaving the caller to
# infer it from an absent field.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__dispatch"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-autoarm-7\"},\"title\":\"Routed task\",\"message\":\"Do the routed work\",\"taskId\":\"fm-autoarm-routed\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a Playbot-chat dispatch did not report its routed supervision path"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.supervision.mode !== 'routed-wake') process.exit(1);
if (value.supervision.laneId !== value.lane.id) process.exit(1);
if (value.supervision.armed !== undefined) process.exit(1);
NODE
[ ! -e "$FM_HOME_FIXTURE/state/fm-autoarm-routed.check.sh" ] \
  || fail "a Playbot-chat dispatch armed a redundant watcher poll"
pass "fm-playbot-lanes: a Playbot-chat dispatch keeps its routed wake and arms no poll"

# create_chat starts no agent turn, so there is no worker to watch yet and an
# armed poll would immediately report a chat that stopped without a card.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
before=$(find "$FM_HOME_FIXTURE/state" -name '*.check.sh' | sort)
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FM_HOME_FIXTURE" \
  rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\",\"title\":\"Unstarted chat\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "create_chat did not create the chat"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (!value.thread || !value.thread.id) process.exit(1);
if (value.supervision !== undefined) process.exit(1);
NODE
[ "$(find "$FM_HOME_FIXTURE/state" -name '*.check.sh' | sort)" = "$before" ] \
  || fail "create_chat armed a poll for a chat that has no work to supervise"
pass "fm-playbot-lanes: create_chat arms nothing, because it starts no worker"

# ---------------------------------------------------------------------------
# Guarded workspace retirement.
# ---------------------------------------------------------------------------

retirement_list() {
  rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_retirable_workspaces\",\"arguments\":{\"project\":$worker_json,\"landingBranch\":\"$1\"}}}"
}

retirement_call() {
  FM_HOME="$PLAYBOT_LANES_CONTROLLER_ROOT" "$ROOT/bin/fm-one-way-gate.py" record --kind deletion \
    --values "$(jq -cn --arg target "$1" '{system:"playbot-workspace",target:$target}')" \
    --words 'Fixture owner approves this exact workspace retirement' \
    --source "captain-message:retirement-fixture-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')" \
    --permanent 'The Playbot workspace and its worktrees may be removed permanently.' >/dev/null
  rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"retire_workspace\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"$1\",\"landingBranch\":\"main\"$2}}}"
}

out=$(rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}')
OUT="$out" node --no-warnings <<'NODE' || fail "workspace retirement tools were not exposed with one-at-a-time schemas"
const tools = JSON.parse(process.env.OUT).result.tools;
if (tools.length !== 39) process.exit(1);
const freshness = tools.find(tool => tool.name === 'get_workspace_freshness');
const list = tools.find(tool => tool.name === 'list_retirable_workspaces');
const retire = tools.find(tool => tool.name === 'retire_workspace');
const parked = tools.find(tool => tool.name === 'list_parked_threads');
const status = tools.find(tool => tool.name === 'get_thread_status');
if (!freshness || !list || !retire || !parked || !status) process.exit(1);
if (freshness.inputSchema.required.join(',') !== 'project,workspace,landingBranch') process.exit(1);
if (list.inputSchema.required.join(',') !== 'project,landingBranch') process.exit(1);
if (retire.inputSchema.required.join(',') !== 'project,workspace,landingBranch,confirm') process.exit(1);
if (parked.inputSchema.type !== 'object' || parked.inputSchema.required.length !== 0) process.exit(1);
if (Object.keys(parked.inputSchema.properties).join(',') !== 'project,landingBranch,landingBranches') process.exit(1);
if (!parked.inputSchema.properties.landingBranch.description.includes('required with project')) process.exit(1);
if (!parked.inputSchema.properties.landingBranches.description.includes('only when project is omitted')) process.exit(1);
const rootCombinators = ['oneOf', 'anyOf', 'allOf', 'not'];
for (const tool of tools) {
  if (tool.inputSchema.type !== 'object') process.exit(1);
  if (rootCombinators.some(keyword => keyword in tool.inputSchema)) process.exit(1);
}
if (status.inputSchema.required.join(',') !== 'project,thread,landingBranch') process.exit(1);
if (retire.inputSchema.properties.confirm.const !== true) process.exit(1);
if (retire.inputSchema.properties.workspaces || retire.inputSchema.properties.all) process.exit(1);
NODE
pass "fm-playbot-lanes: retirement exposes inspection plus one confirmed exact-workspace call"

# Add two explicit corrupt inventory rows after every earlier resolver test has
# run: one has no roots and one names an existing directory which is not Git.
mkdir -p "$FIXTURE_ROOT/not-a-git-worktree/.git"
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-no-roots', 'project-worker', 'No roots', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-unreadable', 'project-worker', 'Unreadable Git', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-unreadable', 'root-worker', path.join(process.env.FIXTURE_ROOT, 'not-a-git-worktree'), 'broken');
db.close();
NODE

db_before=$(cksum "$PLAYBOT_DESKTOP_DIR/playbot.db")
retirement_inventory="$FIXTURE_ROOT/retirement-inventory.json"
retirement_list main > "$retirement_inventory"
db_after=$(cksum "$PLAYBOT_DESKTOP_DIR/playbot.db")
[ "$db_before" = "$db_after" ] || fail "retirement inventory changed Playbot's database"
[ -d "$FIXTURE_ROOT/worker/.worktrees/alt" ] || fail "retirement inventory removed a worktree"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "retirement inventory did not report every active workspace with refusal evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const byId = Object.fromEntries(value.workspaces.map(workspace => [workspace.workspace.id, workspace]));
if (!value.trackedChurnAllowlist.includes("prototype-game/addons/playbot/")) process.exit(1);
if (!value.untrackedBoundary.includes('block retirement')) process.exit(1);
if (byId['ws-worker'].blockers[0]?.code !== 'local-workspace') process.exit(1);
if (byId['ws-worker'].roots[0]?.inspection !== 'skipped because Local workspaces are never retirable') process.exit(1);
if (!byId['ws-worker'].freshness || byId['ws-worker'].freshness.roots[0].distanceKnown !== true) process.exit(1);
if (!byId['ws-worker-alt'].blockers.some(blocker => blocker.code === 'active-threads')) process.exit(1);
const active = byId['ws-worker-alt'].threads.blocking;
if (active.length !== 1 || active[0].id !== 'chat-worker-alt' || active[0].status !== 'pending_input') process.exit(1);
if (!byId['ws-retire-no-roots'].blockers.some(blocker => blocker.code === 'missing-root')) process.exit(1);
if (!byId['ws-retire-unreadable'].blockers.some(blocker => blocker.code === 'git-unreadable')) process.exit(1);
if (!byId['ws-worker-alt'].roots[0].landing.commit || byId['ws-worker-alt'].roots[0].landing.remote !== 'origin') process.exit(1);
const freshness = byId['ws-worker-alt'].freshness;
if (!freshness.current || freshness.roots[0].commitsAhead !== 0 || freshness.roots[0].commitsBehind !== 0) process.exit(1);
if (JSON.stringify(freshness.roots[0]) !== JSON.stringify(byId['ws-worker-alt'].roots[0].freshness)) process.exit(1);
NODE
pass "fm-playbot-lanes: inventory is non-destructive and reports Local, thread, root, and Git refusals with evidence"

out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_retirable_workspaces\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker-alt\",\"landingBranch\":\"main\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "exact-workspace retirement inspection included other workspaces"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.workspaces.length !== 1 || value.workspaces[0].workspace.id !== 'ws-worker-alt') process.exit(1);
NODE
pass "fm-playbot-lanes: retirement inspection can narrow to one exact workspace"

retirement_list branch-that-does-not-exist > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "an unresolvable landing branch was not reported as a blocker"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
if (!workspace.blockers.some(blocker => blocker.code === 'landing-branch-unresolvable')) process.exit(1);
if (workspace.blockers.some(blocker => blocker.code === 'freshness-unreadable')) process.exit(1);
if (workspace.freshness !== null || workspace.roots[0].freshness !== null) process.exit(1);
const local = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker');
if (local.blockers[0]?.code !== 'local-workspace') process.exit(1);
const localBlocker = local.blockers.find(blocker => blocker.code === 'landing-branch-unresolvable');
if (!localBlocker?.message.includes('root root-worker')) process.exit(1);
if (local.blockers.some(blocker => blocker.code === 'freshness-unreadable')) process.exit(1);
if (local.freshness !== null) process.exit(1);
NODE
pass "fm-playbot-lanes: landing branches require current resolvable remote evidence"

PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS=abc retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "a malformed remote Git timeout was reported as a landing-branch failure in retirement inventory"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
for (const id of ['ws-worker-alt', 'ws-worker']) {
  const workspace = value.workspaces.find(candidate => candidate.workspace.id === id);
  if (workspace.blockers.some(blocker => blocker.code === 'landing-branch-unresolvable')) process.exit(1);
  const blocker = workspace.blockers.find(blocker => blocker.code === 'freshness-unreadable');
  if (!blocker?.message.includes('configuration error: PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS')) process.exit(1);
  if (blocker.message.includes('Landing branch')) process.exit(1);
  if (workspace.freshness !== null) process.exit(1);
}
NODE
pass "fm-playbot-lanes: retirement inventory reports a malformed remote Git timeout as configuration, not landing evidence"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_retirable_workspaces\",\"arguments\":{\"project\":$worker_json}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "retirement inventory accepted an omitted landing branch"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('requires an explicit landingBranch')) process.exit(1);
NODE
out=$(retirement_call ws-worker-alt '')
OUT="$out" node --no-warnings <<'NODE' || fail "retirement without confirmation was not refused"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('requires confirm=true')) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"retire_workspace\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"\",\"landingBranch\":\"main\",\"confirm\":true}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "retirement accepted an implicit workspace selector"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('requires one exact workspace selector')) process.exit(1);
NODE
out=$(retirement_call alt ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "retirement accepted an exact workspace name instead of its id"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('exact active workspace id')) process.exit(1);
NODE
out=$(retirement_call ALT ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "retirement accepted a case-folded workspace name"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('exact active workspace id')) process.exit(1);
NODE
out=$(retirement_call "$FIXTURE_ROOT/worker/.worktrees/alt" ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "retirement accepted a workspace path instead of its id"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('exact active workspace id')) process.exit(1);
NODE
if [ -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] && grep -F '"channel":"workspace:delete"' "$FIXTURE_ROOT/ipc-calls.jsonl" >/dev/null; then
  fail "retirement without confirmation reached workspace:delete"
fi
local_skip_git_bin="$FIXTURE_ROOT/local-skip-git-bin"
local_skip_marker="$FIXTURE_ROOT/local-retirement-inspection-ran"
mkdir -p "$local_skip_git_bin"
cat > "$local_skip_git_bin/git" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "status" ] || [ "$arg" = "fetch" ]; then
    : > "$FM_TEST_LOCAL_SKIP_MARKER"
  fi
done
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod 0700 "$local_skip_git_bin/git"
out=$(FM_TEST_REAL_GIT="$real_git" FM_TEST_LOCAL_SKIP_MARKER="$local_skip_marker" PATH="$local_skip_git_bin:$PATH" \
  retirement_call ws-worker ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "Local workspace retirement was not refused before IPC"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('local-workspace')) process.exit(1);
const inspection = value.error.data?.inspection;
if (!inspection?.freshness || inspection.freshness.roots[0].distanceKnown !== true) process.exit(1);
if (inspection.roots[0]?.inspection !== 'skipped because Local workspaces are never retirable') process.exit(1);
NODE
[ ! -e "$local_skip_marker" ] || fail "Local retirement ran Git status or submodule fetch inspection"
out=$(retirement_call ws-retire-no-roots ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "a workspace with no roots was not refused before IPC"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('missing-root')) process.exit(1);
NODE
out=$(retirement_call ws-retire-unreadable ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "a workspace with unreadable Git was not refused before IPC"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('git-unreadable')) process.exit(1);
NODE
pass "fm-playbot-lanes: explicit inputs, confirmation, Local, missing-root, and unreadable-Git refusals never reach IPC"

# Settle the fixture's parked thread, then prove a differently named upstream
# can choose the remote without replacing the caller's landing branch. The two
# commits also put an empty subject before another record in Git's output.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET agent_status = ? WHERE id = ?').run('ready', 'chat-worker-alt');
db.close();
NODE
printf 'release-only behavior\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit -m "release-only workspace behavior" >/dev/null \
  || fail "could not create the mismatched-upstream fixture commit"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit --allow-empty --allow-empty-message -m "" >/dev/null \
  || fail "could not create the empty-subject fixture commit"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit --allow-empty --cleanup=verbatim -m '  exact subject  ' >/dev/null \
  || fail "could not create the whitespace-bearing subject fixture commit"
encoded_subject_tree=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse 'HEAD^{tree}')
encoded_subject_head=$(printf '  caf\351  \n' \
  | git -C "$FIXTURE_ROOT/worker/.worktrees/alt" -c i18n.commitEncoding=ISO-8859-1 \
    commit-tree "$encoded_subject_tree" -p HEAD) \
  || fail "could not create the encoded subject fixture commit"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" reset --hard "$encoded_subject_head" >/dev/null
exact_subject_head=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD^)
empty_subject_head=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD^^)
named_subject_head=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD^^^)
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" push origin HEAD:release >/dev/null \
  || fail "could not publish the differently named upstream branch"
git -C "$FIXTURE_ROOT/worker" branch --set-upstream-to=origin/release main >/dev/null \
  || fail "could not configure the mismatched landing upstream"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" ENCODED_HEAD="$encoded_subject_head" EXACT_HEAD="$exact_subject_head" EMPTY_HEAD="$empty_subject_head" NAMED_HEAD="$named_subject_head" node --no-warnings <<'NODE' \
  || fail "the explicit landing branch, encoding, or commit-subject whitespace was not preserved"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const root = workspace.roots[0];
if (root.landing.remote !== 'origin' || root.landing.remoteRef !== 'refs/heads/main') process.exit(1);
if (root.head.commit !== process.env.ENCODED_HEAD || root.head.subject !== '  café  ') process.exit(1);
if (root.commitsAhead.length !== 4) process.exit(1);
if (root.commitsAhead[0].commit !== process.env.ENCODED_HEAD || root.commitsAhead[0].subject !== '  café  ') process.exit(1);
if (root.commitsAhead[1].commit !== process.env.EXACT_HEAD || root.commitsAhead[1].subject !== '  exact subject  ') process.exit(1);
if (root.commitsAhead[2].commit !== process.env.EMPTY_HEAD || root.commitsAhead[2].subject !== '') process.exit(1);
if (root.commitsAhead[3].commit !== process.env.NAMED_HEAD || root.commitsAhead[3].subject !== 'release-only workspace behavior') process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker" branch --set-upstream-to=origin/main main >/dev/null \
  || fail "could not restore the fixture landing upstream"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" push origin HEAD:main >/dev/null \
  || fail "could not land the upstream and empty-subject fixture commits"
pass "fm-playbot-lanes: explicit landing names and encoded commit subjects remain exact"

# Earlier dispatch cases prepared ignored task exchange data in this fixture
# worktree. Preserve those bytes outside the worktree before the independent
# churn and retirement cases below, whose initial state is intentionally clean.
if [ -d "$FIXTURE_ROOT/worker/.worktrees/alt/.firstmate" ]; then
  mv "$FIXTURE_ROOT/worker/.worktrees/alt/.firstmate" "$FIXTURE_ROOT/alt-lane-exchange-preserved"
fi

# Dirty representative tracked addon paths and the exact project settings path.
# Untracked files and neighbouring trees are tested separately.
for churn_path in \
  prototype-game/addons/playbot/playbot_common.gd.uid \
  prototype-game/addons/playbot/playbot_export_plugin.gd \
  prototype-game/addons/playbot/playbot_export_plugin.gd.uid \
  prototype-game/addons/playbot/playbot_log_capture.gd.source \
  prototype-game/addons/playbot/playbot_runtime_bridge.gd.uid \
  prototype-game/addons/playbot/playbot_runtime_debugger.gd.uid \
  prototype-game/addons/playbot/plugin.gd.uid \
  prototype-game/project.godot
do
  printf 'playbot rewrite\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/$churn_path"
done
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "the exact tracked Playbot churn set did not remain retirable"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const root = workspace.roots[0];
if (!workspace.retirable || workspace.verdict !== 'retirable') process.exit(1);
if (root.tracked.paths.length !== 8 || root.tracked.allowedChurnPaths.length !== 8) process.exit(1);
if (root.tracked.blockingPaths.length !== 0 || root.untrackedPaths.length !== 0 || root.ignoredPaths.length !== 0) process.exit(1);
if (!root.tracked.allowlist.includes("prototype-game/addons/playbot/")) process.exit(1);
NODE
pass "fm-playbot-lanes: tracked addon tree and project settings churn are allowed"

# Playbot injects source rewrites and removes repo-owned addon sources and UIDs.
printf 'injected source\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbot/plugin.gd"
rm "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbot/playbot_embedded_size_scope.gd" \
  "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbot/plugin.gd.uid"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "injected addon sources or deletions blocked retirement"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const tracked = workspace.roots[0].tracked;
if (!workspace.retirable || tracked.blockingPaths.length) process.exit(1);
for (const file of ['plugin.gd', 'plugin.gd.uid', 'playbot_embedded_size_scope.gd']) {
  if (!tracked.allowedChurnPaths.includes(`prototype-game/addons/playbot/${file}`)) process.exit(1);
}
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore prototype-game/addons/playbot/plugin.gd \
  prototype-game/addons/playbot/playbot_embedded_size_scope.gd prototype-game/addons/playbot/plugin.gd.uid
printf 'playbot rewrite\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbot/plugin.gd.uid"
pass "fm-playbot-lanes: addon source injection and tracked deletions are churn"

printf 'backslash edit\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbot\\plugin.gd.uid"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "a POSIX backslash pathname aliased an allowlisted path"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/addons/playbot\\plugin.gd.uid') process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore 'prototype-game/addons/playbot\plugin.gd.uid'
pass "fm-playbot-lanes: POSIX backslashes remain literal blocking path characters"

printf 'neighbour edit\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbot_extra/x.gd"
printf 'neighbour edit\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/addons/playbotx/y.gd"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "a neighbouring addons directory was treated as Playbot churn"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (workspace.retirable) process.exit(1);
if (!blocker || blocker.paths.join(',') !== 'prototype-game/addons/playbot_extra/x.gd,prototype-game/addons/playbotx/y.gd') process.exit(1);
if (workspace.roots[0].tracked.allowedChurnPaths.some(file => !file.startsWith('prototype-game/addons/playbot/') && file !== 'prototype-game/project.godot')) process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore prototype-game/addons/playbot_extra/x.gd prototype-game/addons/playbotx/y.gd
pass "fm-playbot-lanes: neighbouring addons directories are blocking tracked work, not churn"

printf 'real tracked edit\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "a tracked path outside the churn allowlist did not expose its exact path"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/real-work.txt') process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore prototype-game/real-work.txt
printf 'untracked work\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/untracked-work.txt"
printf 'ignored work\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/ignored-retirement.txt"
mkdir -p "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/ignored-retirement-dir"
printf 'nested ignored work\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/ignored-retirement-dir/secret.txt"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "untracked and ignored files were not visible and blocking"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const untracked = workspace.blockers.find(candidate => candidate.code === 'untracked-files');
const ignored = workspace.blockers.find(candidate => candidate.code === 'ignored-files');
if (!untracked || untracked.paths.join(',') !== 'prototype-game/untracked-work.txt') process.exit(1);
if (!ignored || ignored.paths.join(',') !== 'prototype-game/ignored-retirement-dir/secret.txt,prototype-game/ignored-retirement.txt') process.exit(1);
const root = workspace.roots[0];
if (root.untrackedPaths.join(',') !== 'prototype-game/untracked-work.txt') process.exit(1);
if (root.ignoredPaths.join(',') !== 'prototype-game/ignored-retirement-dir/secret.txt,prototype-game/ignored-retirement.txt') process.exit(1);
NODE
rm -f \
  "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/ignored-retirement-dir/secret.txt" \
  "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/ignored-retirement.txt" \
  "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/untracked-work.txt"
rmdir "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/ignored-retirement-dir"
pass "fm-playbot-lanes: tracked, untracked, and ignored work block by exact path"

untracked_cache_dir="$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game"
untracked_cache_file="$untracked_cache_dir/untracked-cache-hidden.txt"
untracked_cache_reference="$FIXTURE_ROOT/untracked-cache-directory-time"
untracked_cache_shim_dir="$FIXTURE_ROOT/untracked-cache-git"
untracked_cache_filter="$FIXTURE_ROOT/untracked-cache-filter.mjs"
untracked_cache_real_git=$(command -v git)
mkdir -p "$untracked_cache_shim_dir"
cat > "$untracked_cache_shim_dir/git" <<'SH'
#!/bin/sh
case " $* " in
  *" status "*)
    case " $* " in
      *core.untrackedCache=false*core.fsmonitor=false*) ;;
      *) "$FM_TEST_REAL_GIT" "$@" | "$FM_TEST_NODE" "$FM_TEST_UNTRACKED_FILTER" ; exit $? ;;
    esac
    ;;
esac
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod +x "$untracked_cache_shim_dir/git"
cat > "$untracked_cache_filter" <<'NODE'
const chunks = [];
for await (const chunk of process.stdin) chunks.push(chunk);
const input = Buffer.concat(chunks);
const separator = input.includes(0) ? 0 : 10;
const ended = input.at(-1) === separator;
const records = [];
let start = 0;
for (let index = 0; index < input.length; index += 1) {
  if (input[index] !== separator) continue;
  records.push(input.subarray(start, index));
  start = index + 1;
}
if (start < input.length) records.push(input.subarray(start));
const kept = records.filter(record => !record.toString('utf8').includes('prototype-game/untracked-cache-hidden.txt'));
process.stdout.write(Buffer.concat(kept.flatMap((record, index) => [record, ...(index < kept.length - 1 || ended ? [Buffer.from([separator])] : [])])));
NODE
touch -r "$untracked_cache_dir" "$untracked_cache_reference"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.untrackedCache true
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.trustctime false
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.checkStat minimal
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" status --porcelain=v1 --untracked-files=all >/dev/null
printf 'cache-hidden work\n' > "$untracked_cache_file"
touch -r "$untracked_cache_reference" "$untracked_cache_dir"
raw_cached_status=$(FM_TEST_REAL_GIT="$untracked_cache_real_git" FM_TEST_NODE="$FM_TEST_NODE_BIN" \
  FM_TEST_UNTRACKED_FILTER="$untracked_cache_filter" PATH="$untracked_cache_shim_dir:$PATH" \
  git -C "$FIXTURE_ROOT/worker/.worktrees/alt" status --porcelain=v1 --untracked-files=all)
case "$raw_cached_status" in
  *untracked-cache-hidden.txt*) fail "the Git untracked-cache fixture did not hide its new path" ;;
esac
FM_TEST_REAL_GIT="$untracked_cache_real_git" FM_TEST_NODE="$FM_TEST_NODE_BIN" \
  FM_TEST_UNTRACKED_FILTER="$untracked_cache_filter" PATH="$untracked_cache_shim_dir:$PATH" \
  retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' \
  || fail "cached untracked evidence was trusted by the retirement boundary"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'untracked-files');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/untracked-cache-hidden.txt') process.exit(1);
NODE
rm -f "$untracked_cache_file" "$untracked_cache_reference" "$untracked_cache_filter" "$untracked_cache_shim_dir/git"
rmdir "$untracked_cache_shim_dir"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config --unset core.untrackedCache
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config --unset core.trustctime
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config --unset core.checkStat
pass "fm-playbot-lanes: untracked inventory bypasses Git cache shortcuts"

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" update-index --assume-unchanged prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" update-index --skip-worktree prototype-game/project.godot
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "assume-unchanged and skip-worktree paths were allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'index-flags');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/project.godot,prototype-game/real-work.txt') process.exit(1);
const byPath = Object.fromEntries(blocker.entries.map(entry => [entry.path, entry]));
if (!byPath['prototype-game/real-work.txt']?.assumeUnchanged || byPath['prototype-game/real-work.txt']?.skipWorktree) process.exit(1);
if (byPath['prototype-game/project.godot']?.assumeUnchanged || !byPath['prototype-game/project.godot']?.skipWorktree) process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" update-index --no-assume-unchanged prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" update-index --no-skip-worktree prototype-game/project.godot
pass "fm-playbot-lanes: assume-unchanged and skip-worktree paths block with exact index evidence"

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.trustctime false
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.checkStat minimal
touch -t 202001010000 "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" update-index --refresh -- prototype-game/real-work.txt >/dev/null 2>&1 || true
baseline_status=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" status --porcelain -- prototype-game/real-work.txt)
[ -z "$baseline_status" ] || fail "the stat-cache masking fixture did not start clean: $baseline_status"
cp -p "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt" "$FIXTURE_ROOT/real-work.mtime"
FILE="$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt" node --no-warnings <<'NODE'
const fs = require('node:fs');
const value = fs.readFileSync(process.env.FILE);
value[0] = value[0] === 88 ? 89 : 88;
fs.writeFileSync(process.env.FILE, value);
NODE
touch -r "$FIXTURE_ROOT/real-work.mtime" "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
masked_status=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" status --porcelain -- prototype-game/real-work.txt)
[ -z "$masked_status" ] || fail "the same-length stat-cache fixture was not actually hidden from git status: $masked_status"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "a same-length content change hidden by Git's stat cache was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/real-work.txt') process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" checkout-index -- prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config --unset core.trustctime
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config --unset core.checkStat
post_cache_status=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" status --porcelain -- prototype-game/real-work.txt)
[ -z "$post_cache_status" ] || fail "the stat-cache fixture did not restore its tracked file: $post_cache_status"
pass "fm-playbot-lanes: tracked content comparison bypasses Git stat-cache shortcuts"

ln -sfn project.godot "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-link"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "a changed tracked symlink target did not block by exact path"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/real-link') {
  console.error(JSON.stringify(workspace.blockers));
  process.exit(1);
}
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore prototype-game/real-link
pass "fm-playbot-lanes: tracked symlink targets compare against index blobs"

filtered_worktree_object=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" hash-object --no-filters prototype-game/filtered-work.txt)
filtered_index_object=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse :prototype-game/filtered-work.txt)
[ "$filtered_worktree_object" != "$filtered_index_object" ] || fail "the clean-filter fixture did not produce distinct worktree and index representations"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "Git-clean-filter-equivalent worktree content produced a false blocker"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
if (!workspace.retirable || workspace.blockers.some(blocker => blocker.paths?.includes('prototype-game/filtered-work.txt'))) {
  console.error(JSON.stringify(workspace.blockers));
  process.exit(1);
}
NODE
pass "fm-playbot-lanes: tracked content comparison honors Git clean filters"

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.fileMode false
chmod 0755 "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "an executable-mode change hidden by core.fileMode=false was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/real-work.txt') process.exit(1);
NODE
chmod 0644 "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" config core.fileMode true
pass "fm-playbot-lanes: executable mode changes block despite core.fileMode false"

real_worktree_index=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse --path-format=absolute --git-path index)
clean_override_index="$FIXTURE_ROOT/clean-override-index"
cp "$real_worktree_index" "$clean_override_index"
printf 'staged-only work\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --worktree --source=HEAD prototype-game/real-work.txt
GIT_INDEX_FILE="$clean_override_index" retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' \
  || fail "an inherited GIT_INDEX_FILE hid the real staged workspace change"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'tracked-modifications');
if (!blocker || blocker.paths.join(',') !== 'prototype-game/real-work.txt') process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --staged prototype-game/real-work.txt
rm -f "$clean_override_index"
pass "fm-playbot-lanes: inherited Git repository overrides cannot hide tracked work"

# Commit subjects are returned, and pushing the same head to the explicitly
# named landing branch must become visible from ls-remote even though the local
# origin/main tracking ref is deliberately left stale.
printf 'landed behavior\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit -m "landed workspace behavior" >/dev/null \
  || fail "could not create the ahead-commit retirement fixture"
retirement_head=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD)
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" HEAD_COMMIT="$retirement_head" node --no-warnings <<'NODE' || fail "ahead commits were not returned with their subjects"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const commits = workspace.roots[0].commitsAhead;
if (commits.length !== 1 || commits[0].commit !== process.env.HEAD_COMMIT || commits[0].subject !== 'landed workspace behavior') process.exit(1);
if (!workspace.blockers.some(blocker => blocker.code === 'unlanded-commits')) process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" push origin HEAD:main >/dev/null \
  || fail "could not advance the current remote landing branch"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" HEAD_COMMIT="$retirement_head" node --no-warnings <<'NODE' || fail "current remote landing evidence did not supersede a stale tracking ref"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const landing = workspace.roots[0].landing;
if (!workspace.retirable || workspace.roots[0].commitsAhead.length !== 0) process.exit(1);
if (landing.commit !== process.env.HEAD_COMMIT || landing.remoteRef !== 'refs/heads/main' || !landing.observedAt) process.exit(1);
NODE
pass "fm-playbot-lanes: commit subjects block retirement until current remote evidence proves them landed"

replacement_landing="$retirement_head"
printf 'replacement-hidden workspace work\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit -m "replacement-hidden workspace work" >/dev/null \
  || fail "could not create the replacement-ref retirement fixture"
replacement_unpushed=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD)
replacement_tree=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse "$replacement_landing^{tree}")
replacement_object=$(printf '%s\n' 'replacement ancestry fixture' \
  | git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit-tree "$replacement_tree" -p "$replacement_unpushed")
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" replace "$replacement_landing" "$replacement_object"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" REPLACED_COMMIT="$replacement_landing" node --no-warnings <<'NODE' \
  || fail "a replacement ref was not returned as explicit blocking evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.roots[0].blockers.find(candidate => candidate.code === 'git-unreadable');
if (!blocker || !blocker.message.includes(`refs/replace/${process.env.REPLACED_COMMIT}`)) process.exit(1);
const freshnessBlocker = workspace.roots[0].blockers.find(candidate => candidate.code === 'freshness-unreadable');
if (!freshnessBlocker || !freshnessBlocker.message.includes(`refs/replace/${process.env.REPLACED_COMMIT}`)) process.exit(1);
if (workspace.roots[0].blockers.some(candidate => candidate.code === 'landing-branch-unresolvable')) process.exit(1);
if (workspace.freshness !== null || workspace.roots[0].freshness !== null) process.exit(1);
NODE
GIT_NO_REPLACE_OBJECTS=1 git -C "$FIXTURE_ROOT/worker/.worktrees/alt" reset --hard "$replacement_landing" >/dev/null
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" LANDING_COMMIT="$replacement_landing" node --no-warnings <<'NODE' \
  || fail "a replacement ref on an otherwise landed clean workspace did not block retirement"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const root = workspace.roots[0];
if (workspace.retirable || root.head.commit !== process.env.LANDING_COMMIT) process.exit(1);
if (!root.blockers.some(blocker => blocker.code === 'git-unreadable' && blocker.message.includes('refs/replace/'))) process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" replace -d "$replacement_landing" >/dev/null
pass "fm-playbot-lanes: replacement refs are explicit blocking evidence"

git_common_dir=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse --path-format=absolute --git-common-dir)
graft_file="$git_common_dir/info/grafts"
mkdir -p "$(dirname "$graft_file")"
printf '%s %s\n' "$replacement_landing" "$replacement_unpushed" > "$graft_file"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" GRAFT_FILE="$graft_file" node --no-warnings <<'NODE' \
  || fail "repository graft metadata did not block retirement evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'git-unreadable');
if (!blocker || !blocker.message.includes(process.env.GRAFT_FILE)) process.exit(1);
const local = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker');
if (local.blockers[0]?.code !== 'local-workspace') process.exit(1);
const localBlocker = local.blockers.find(candidate => candidate.code === 'freshness-unreadable');
if (!localBlocker?.message.includes(process.env.GRAFT_FILE)) process.exit(1);
if (local.blockers.some(candidate => candidate.code === 'landing-branch-unresolvable')) process.exit(1);
if (local.freshness !== null) process.exit(1);
if (local.roots[0]?.inspection !== 'skipped because Local workspaces are never retirable') process.exit(1);
NODE
rm -f "$graft_file"
pass "fm-playbot-lanes: repository graft metadata blocks retirement evidence"

submodule_seed="$FIXTURE_ROOT/submodule-seed"
submodule_remote="$FIXTURE_ROOT/submodule-remote.git"
git init --initial-branch=main "$submodule_seed" >/dev/null \
  || fail "could not initialize the submodule retirement fixture"
git -C "$submodule_seed" config user.name "Firstmate tests"
git -C "$submodule_seed" config user.email "firstmate-tests@example.invalid"
printf 'nested tracked work\n' > "$submodule_seed/tracked.txt"
printf 'ignored.txt\n' > "$submodule_seed/.gitignore"
git -C "$submodule_seed" add .
git -C "$submodule_seed" commit -m "submodule baseline" >/dev/null \
  || fail "could not commit the submodule retirement fixture"
git init --bare --initial-branch=main "$submodule_remote" >/dev/null \
  || fail "could not initialize the submodule fixture remote"
git -C "$submodule_seed" remote add origin "$submodule_remote"
git -C "$submodule_seed" push -u origin main >/dev/null \
  || fail "could not publish the submodule fixture"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" -c protocol.file.allow=always submodule add \
  "$submodule_remote" prototype-game/submodule >/dev/null \
  || fail "could not add the real submodule retirement fixture"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add .gitmodules prototype-game/submodule
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit -m "add submodule retirement fixture" >/dev/null \
  || fail "could not commit the submodule retirement fixture"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" push origin HEAD:main >/dev/null \
  || fail "could not land the submodule retirement fixture"
retirement_head=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD)
printf 'nested ignored work\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/submodule/ignored.txt"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' || fail "an ignored file inside a real submodule was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'ignored-files');
if (!blocker || !blocker.paths.includes('prototype-game/submodule/ignored.txt')) process.exit(1);
if (!workspace.roots[0].submodules.inspected.some(entry => entry.path === 'prototype-game/submodule')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/submodule/ignored.txt"
submodule_worktree="$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/submodule"
submodule_git_dir=$(git -C "$submodule_worktree" rev-parse --path-format=absolute --git-dir)
git -C "$submodule_worktree" config user.name "Firstmate tests"
git -C "$submodule_worktree" config user.email "firstmate-tests@example.invalid"
printf 'stashed nested work\n' >> "$submodule_worktree/tracked.txt"
git -C "$submodule_worktree" stash push -m "retirement stash" >/dev/null \
  || fail "could not create persisted submodule stash evidence"
submodule_stash=$(git -C "$submodule_worktree" rev-parse refs/stash)
printf 'unpushed nested work\n' >> "$submodule_worktree/tracked.txt"
git -C "$submodule_worktree" add tracked.txt
git -C "$submodule_worktree" commit -m "unpushed submodule work" >/dev/null \
  || fail "could not create persisted unpushed submodule evidence"
submodule_unpushed=$(git -C "$submodule_worktree" rev-parse HEAD)
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" submodule deinit -f prototype-game/submodule >/dev/null \
  || fail "could not return the submodule fixture to an uninitialized worktree"
pass "fm-playbot-lanes: initialized submodules expose nested ignored work before retirement"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rm --cached prototype-game/submodule >/dev/null \
  || fail "could not stage removed-submodule residue evidence"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" STASH_COMMIT="$submodule_stash" UNPUSHED_COMMIT="$submodule_unpushed" GIT_DIR="$submodule_git_dir" node --no-warnings <<'NODE' \
  || fail "deinitialized removed-submodule residue hid stashed or unpushed history"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue || residue.gitDir !== process.env.GIT_DIR) process.exit(1);
if (residue.stashCommit !== process.env.STASH_COMMIT) process.exit(1);
if (!residue.localOnlyCommits.some(entry => entry.commit === process.env.UNPUSHED_COMMIT && entry.subject === 'unpushed submodule work')) process.exit(1);
NODE
pass "fm-playbot-lanes: persisted removed-submodule storage exposes stash and unpushed commits"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --staged prototype-game/submodule
git --git-dir="$submodule_git_dir" update-ref -d refs/stash
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
git --git-dir="$submodule_git_dir" push origin refs/heads/main:refs/heads/retirement-stale >/dev/null \
  || fail "could not publish the stale submodule tracking fixture"
git --git-dir="$submodule_git_dir" push --delete origin retirement-stale >/dev/null \
  || fail "could not remove the stale submodule commit from its server"
git --git-dir="$submodule_git_dir" update-ref refs/remotes/origin/retirement-stale "$submodule_unpushed"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" UNPUSHED_COMMIT="$submodule_unpushed" node --no-warnings <<'NODE' \
  || fail "a server-deleted submodule commit was trusted through a stale remote-tracking ref"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue?.localOnlyCommits.some(entry => entry.commit === process.env.UNPUSHED_COMMIT && entry.subject === 'unpushed submodule work')) process.exit(1);
if (residue.publicationEvidence.remoteTips.includes(process.env.UNPUSHED_COMMIT)) process.exit(1);
if (residue.publicationEvidence.problems.length !== 0) process.exit(1);
NODE
git --git-dir="$submodule_git_dir" update-ref -d refs/remotes/origin/retirement-stale
git --git-dir="$submodule_git_dir" update-ref refs/heads/main refs/remotes/origin/main
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
pass "fm-playbot-lanes: fresh submodule remote evidence rejects stale tracking refs"

submodule_base=$(git --git-dir="$submodule_git_dir" rev-parse refs/remotes/origin/main)
submodule_tree=$(git --git-dir="$submodule_git_dir" rev-parse "$submodule_base^{tree}")
submodule_reflog_only=$(printf '%s\n' 'reflog-only submodule work' \
  | git --git-dir="$submodule_git_dir" commit-tree "$submodule_tree" -p "$submodule_base")
git --git-dir="$submodule_git_dir" update-ref --create-reflog refs/heads/main "$submodule_reflog_only"
git --git-dir="$submodule_git_dir" update-ref refs/heads/main "$submodule_base"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" REFLOG_COMMIT="$submodule_reflog_only" node --no-warnings <<'NODE' \
  || fail "a reset submodule commit reachable only through its reflog was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue?.localOnlyCommits.some(entry => entry.commit === process.env.REFLOG_COMMIT && entry.subject === 'reflog-only submodule work')) process.exit(1);
if (residue.publicationEvidence.remoteTips.includes(process.env.REFLOG_COMMIT)) process.exit(1);
NODE
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
git --git-dir="$submodule_git_dir" update-ref refs/heads/main refs/remotes/origin/main
git --git-dir="$submodule_git_dir" symbolic-ref HEAD refs/heads/main
pass "fm-playbot-lanes: persisted submodule reflogs expose reset unpushed commits"

submodule_orig_head_only=$(printf '%s\n' 'ORIG_HEAD-only submodule work' \
  | git --git-dir="$submodule_git_dir" commit-tree "$submodule_tree" -p "$submodule_base")
printf '%s\n' "$submodule_orig_head_only" > "$submodule_git_dir/ORIG_HEAD"
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" ORIG_HEAD_COMMIT="$submodule_orig_head_only" node --no-warnings <<'NODE' \
  || fail "an unpushed submodule commit reachable only through ORIG_HEAD was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue?.localOnlyCommits.some(entry => entry.commit === process.env.ORIG_HEAD_COMMIT && entry.subject === 'ORIG_HEAD-only submodule work')) process.exit(1);
if (!residue.localOnlyPseudoRefs.some(entry => entry.ref === 'ORIG_HEAD' && entry.commit === process.env.ORIG_HEAD_COMMIT && entry.subject === 'ORIG_HEAD-only submodule work')) process.exit(1);
if (!residue.publicationEvidence.pseudoRefs.some(entry => entry.ref === 'ORIG_HEAD' && entry.commit === process.env.ORIG_HEAD_COMMIT)) process.exit(1);
if (residue.publicationEvidence.remoteTips.includes(process.env.ORIG_HEAD_COMMIT)) process.exit(1);
NODE
rm -f "$submodule_git_dir/ORIG_HEAD"
pass "fm-playbot-lanes: persisted submodule pseudorefs expose reset unpushed commits"

printf '%s\n%s\n' "$submodule_orig_head_only" 'corrupt' > "$submodule_git_dir/ORIG_HEAD"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' \
  || fail "a mixed-validity persisted submodule pseudoref was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-unreadable');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue?.error.includes('unreadable persisted submodule ORIG_HEAD object evidence')) process.exit(1);
NODE
rm -f "$submodule_git_dir/ORIG_HEAD"
pass "fm-playbot-lanes: malformed persisted pseudorefs fail closed"

submodule_autostash=$(printf '%s\n' 'MERGE_AUTOSTASH-only submodule work' \
  | git --git-dir="$submodule_git_dir" commit-tree "$submodule_tree" -p "$submodule_base")
submodule_auto_merge_blob=$(printf '%s\n' 'AUTO_MERGE-only submodule work' \
  | git --git-dir="$submodule_git_dir" hash-object -w --stdin)
submodule_auto_merge_tree=$(printf '100644 blob %s\trescue.txt\n' "$submodule_auto_merge_blob" \
  | git --git-dir="$submodule_git_dir" mktree)
printf '%s\n' "$submodule_autostash" > "$submodule_git_dir/MERGE_AUTOSTASH"
printf '%s\n' "$submodule_auto_merge_tree" > "$submodule_git_dir/AUTO_MERGE"
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" AUTOSTASH_COMMIT="$submodule_autostash" AUTO_MERGE_TREE="$submodule_auto_merge_tree" node --no-warnings <<'NODE' \
  || fail "irregular persisted submodule pseudoref objects were allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue?.localOnlyCommits.some(entry => entry.commit === process.env.AUTOSTASH_COMMIT && entry.subject === 'MERGE_AUTOSTASH-only submodule work')) process.exit(1);
if (!residue.localOnlyPseudoObjects.some(entry => entry.ref === 'MERGE_AUTOSTASH'
  && entry.object === process.env.AUTOSTASH_COMMIT && entry.type === 'commit')) process.exit(1);
if (!residue.localOnlyPseudoObjects.some(entry => entry.ref === 'AUTO_MERGE'
  && entry.object === process.env.AUTO_MERGE_TREE && entry.type === 'tree')) process.exit(1);
if (!residue.publicationEvidence.pseudoObjects.some(entry => entry.ref === 'MERGE_AUTOSTASH')) process.exit(1);
if (!residue.publicationEvidence.pseudoObjects.some(entry => entry.ref === 'AUTO_MERGE')) process.exit(1);
NODE
rm -f "$submodule_git_dir/MERGE_AUTOSTASH" "$submodule_git_dir/AUTO_MERGE"
pass "fm-playbot-lanes: persisted irregular pseudoref objects block retirement"

submodule_fetch_head_only=$(printf '%s\n' 'FETCH_HEAD-only submodule work' \
  | git --git-dir="$submodule_git_dir" commit-tree "$submodule_tree" -p "$submodule_base")
git --git-dir="$submodule_git_dir" update-ref refs/heads/retirement-fetch-source "$submodule_fetch_head_only"
git --git-dir="$submodule_git_dir" push origin \
  refs/heads/retirement-fetch-source:refs/heads/retirement-fetch-only >/dev/null \
  || fail "could not publish the FETCH_HEAD-only submodule fixture"
git --git-dir="$submodule_git_dir" update-ref -d refs/heads/retirement-fetch-source
git --git-dir="$submodule_git_dir" fetch origin refs/heads/retirement-fetch-only >/dev/null \
  || fail "could not fetch the FETCH_HEAD-only submodule fixture"
git --git-dir="$submodule_git_dir" push --delete origin retirement-fetch-only >/dev/null \
  || fail "could not remove the FETCH_HEAD-only commit from its server"
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" FETCH_HEAD_COMMIT="$submodule_fetch_head_only" node --no-warnings <<'NODE' \
  || fail "an unpushed submodule commit reachable only through FETCH_HEAD was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue?.localOnlyCommits.some(entry => entry.commit === process.env.FETCH_HEAD_COMMIT && entry.subject === 'FETCH_HEAD-only submodule work')) process.exit(1);
if (!residue.localOnlyPseudoRefs.some(entry => entry.ref === 'FETCH_HEAD' && entry.commit === process.env.FETCH_HEAD_COMMIT && entry.subject === 'FETCH_HEAD-only submodule work')) process.exit(1);
if (!residue.publicationEvidence.pseudoRefs.some(entry => entry.ref === 'FETCH_HEAD' && entry.commit === process.env.FETCH_HEAD_COMMIT)) process.exit(1);
if (residue.publicationEvidence.remoteTips.includes(process.env.FETCH_HEAD_COMMIT)) process.exit(1);
NODE
rm -f "$submodule_git_dir/FETCH_HEAD"
pass "fm-playbot-lanes: persisted FETCH_HEAD exposes deleted remote commits"

submodule_published=$(git --git-dir="$submodule_git_dir" rev-parse refs/remotes/origin/main)
git --git-dir="$submodule_git_dir" update-ref refs/heads/retirement-local-branch "$submodule_published"
git --git-dir="$submodule_git_dir" tag -a retirement-local-tag "$submodule_published" -m "local retirement tag"
git --git-dir="$submodule_git_dir" update-ref refs/archive/safety "$submodule_published"
git --git-dir="$submodule_git_dir" push origin refs/heads/main:refs/archive/symbolic >/dev/null
git --git-dir="$submodule_git_dir" symbolic-ref refs/archive/symbolic refs/heads/main
submodule_local_tag=$(git --git-dir="$submodule_git_dir" rev-parse refs/tags/retirement-local-tag)
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" BRANCH_OBJECT="$submodule_published" TAG_OBJECT="$submodule_local_tag" node --no-warnings <<'NODE' \
  || fail "published submodule commits hid unpublished branch or tag refs"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue || residue.localOnlyCommits.length !== 0) process.exit(1);
if (!residue.localOnlyRefs.some(entry => entry.ref === 'refs/heads/retirement-local-branch' && entry.object === process.env.BRANCH_OBJECT)) process.exit(1);
if (!residue.localOnlyRefs.some(entry => entry.ref === 'refs/tags/retirement-local-tag' && entry.object === process.env.TAG_OBJECT)) process.exit(1);
if (!residue.localOnlyRefs.some(entry => entry.ref === 'refs/archive/safety' && entry.object === process.env.BRANCH_OBJECT)) process.exit(1);
if (!residue.localOnlyRefs.some(entry => entry.ref === 'refs/archive/symbolic' && entry.object === process.env.BRANCH_OBJECT && entry.symbolicTarget === 'refs/heads/main')) process.exit(1);
if (!residue.publicationEvidence.localRefs.some(entry => entry.ref === 'refs/heads/main' && entry.object === process.env.BRANCH_OBJECT)) process.exit(1);
if (residue.publicationEvidence.localRefs.some(entry => entry.ref.startsWith('refs/remotes/'))) process.exit(1);
NODE
git --git-dir="$submodule_git_dir" update-ref -d refs/heads/retirement-local-branch
git --git-dir="$submodule_git_dir" tag -d retirement-local-tag >/dev/null
git --git-dir="$submodule_git_dir" update-ref -d refs/archive/safety
git --git-dir="$submodule_git_dir" symbolic-ref --delete refs/archive/symbolic
git --git-dir="$submodule_git_dir" push --delete origin refs/archive/symbolic >/dev/null
pass "fm-playbot-lanes: persisted submodule unpublished and symbolic refs block"

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" -c protocol.file.allow=always submodule update --init --force prototype-game/submodule >/dev/null \
  || fail "could not restore the persisted-operation submodule worktree"
git -C "$submodule_worktree" checkout -B main refs/remotes/origin/main >/dev/null
git -C "$submodule_worktree" checkout -b retirement-persisted-operation >/dev/null
printf 'persisted operation index state\n' > "$submodule_worktree/operation-state.txt"
git -C "$submodule_worktree" add operation-state.txt
git -C "$submodule_worktree" commit -m "persisted operation side" >/dev/null \
  || fail "could not commit the persisted-operation side"
git -C "$submodule_worktree" push -u origin retirement-persisted-operation >/dev/null \
  || fail "could not publish the persisted-operation side"
git -C "$submodule_worktree" checkout main >/dev/null
git -C "$submodule_worktree" merge --no-ff --no-commit retirement-persisted-operation >/dev/null \
  || fail "could not create the persisted merge and index state"
git -C "$submodule_worktree" config diff.ignoreSubmodules all
git -C "$submodule_worktree" config submodule.nested-link.ignore all
git -C "$submodule_worktree" update-index --add --cacheinfo 160000,"$submodule_published",nested-link
hidden_gitlinks=$(git -C "$submodule_worktree" diff --cached --name-only HEAD --)
case "$hidden_gitlinks" in
  *nested-link*) fail "the persisted gitlink fixture was not hidden by configured submodule ignoring" ;;
esac
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" submodule deinit -f prototype-game/submodule >/dev/null \
  || fail "could not remove the submodule worktree with persisted operation state"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rm --cached prototype-game/submodule >/dev/null \
  || fail "could not stage persisted operation residue"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' \
  || fail "persisted submodule operation or index state was allowed to read clean"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'submodule-local-history');
const residue = blocker?.submodules.find(entry => entry.path === 'prototype-game/submodule');
if (!residue || residue.localOnlyCommits.length !== 0 || residue.localOnlyRefs.length !== 0) process.exit(1);
if (!residue.operations.some(entry => entry.operation === 'merge' && entry.marker === 'MERGE_HEAD')) process.exit(1);
if (residue.stagedPaths.join(',') !== 'nested-link,operation-state.txt') process.exit(1);
NODE
rm -f "$submodule_git_dir/MERGE_HEAD" "$submodule_git_dir/MERGE_MODE" "$submodule_git_dir/MERGE_MSG" "$submodule_git_dir/AUTO_MERGE"
git --git-dir="$submodule_git_dir" read-tree --reset HEAD
git --git-dir="$submodule_git_dir" update-ref -d refs/heads/retirement-persisted-operation
git --git-dir="$submodule_git_dir" push --delete origin retirement-persisted-operation >/dev/null
git --git-dir="$submodule_git_dir" update-ref -d refs/remotes/origin/retirement-persisted-operation
git --git-dir="$submodule_git_dir" reflog expire --expire=now --all
git --git-dir="$submodule_git_dir" config --unset diff.ignoreSubmodules
git --git-dir="$submodule_git_dir" config --unset submodule.nested-link.ignore
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --staged prototype-game/submodule
pass "fm-playbot-lanes: persisted submodule operations and index state block"

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore \
  prototype-game/addons/playbot/playbot_common.gd.uid \
  prototype-game/addons/playbot/playbot_export_plugin.gd \
  prototype-game/addons/playbot/playbot_export_plugin.gd.uid \
  prototype-game/addons/playbot/playbot_log_capture.gd.source \
  prototype-game/addons/playbot/playbot_runtime_bridge.gd.uid \
  prototype-game/addons/playbot/playbot_runtime_debugger.gd.uid \
  prototype-game/addons/playbot/plugin.gd.uid \
  prototype-game/project.godot

operation_base=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD)
printf 'operation side\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit -m "operation side" >/dev/null \
  || fail "could not create the operation-side fixture commit"
operation_side=$(git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rev-parse HEAD)
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" branch -f retirement-operation-side "$operation_side"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" reset --hard "$operation_base" >/dev/null
printf 'operation target\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" add prototype-game/real-work.txt
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" commit -m "operation target" >/dev/null \
  || fail "could not create the operation-target fixture commit"

assert_retirement_operation() {
  retirement_list main > "$retirement_inventory"
  OUT_FILE="$retirement_inventory" EXPECTED_OPERATION="$1" node --no-warnings <<'NODE'
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'git-operation-in-progress');
if (!blocker?.operations.some(entry => entry.operation === process.env.EXPECTED_OPERATION && entry.repositoryPath === '.')) process.exit(1);
NODE
}

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" merge --no-commit retirement-operation-side >/dev/null 2>&1 \
  && fail "the merge operation fixture did not stop on its expected conflict"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --source=HEAD --staged --worktree prototype-game/real-work.txt
assert_retirement_operation merge || fail "a clean-looking in-progress merge was allowed to read clean"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" merge --abort

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" cherry-pick retirement-operation-side >/dev/null 2>&1 \
  && fail "the cherry-pick operation fixture did not stop on its expected conflict"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --source=HEAD --staged --worktree prototype-game/real-work.txt
assert_retirement_operation cherry-pick || fail "a clean-looking in-progress cherry-pick was allowed to read clean"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" cherry-pick --abort

git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rebase retirement-operation-side >/dev/null 2>&1 \
  && fail "the rebase operation fixture did not stop on its expected conflict"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore --source=HEAD --staged --worktree prototype-game/real-work.txt
assert_retirement_operation rebase || fail "a clean-looking in-progress rebase was allowed to read clean"
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" rebase --abort
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" reset --hard "$operation_base" >/dev/null
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" branch -D retirement-operation-side >/dev/null
pass "fm-playbot-lanes: clean-looking merge, cherry-pick, and rebase states block retirement"

worktree_remote="$FIXTURE_ROOT/worktree-specific-remote.git"
worktree_remote_root="$FIXTURE_ROOT/worker/.worktrees/remote-specific"
git init --bare --initial-branch=main "$worktree_remote" >/dev/null \
  || fail "could not initialize the worktree-specific remote fixture"
git -C "$FIXTURE_ROOT/worker" push "$worktree_remote" "$operation_base^:refs/heads/main" >/dev/null \
  || fail "could not publish the older worktree-specific landing branch"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-remote-specific "$worktree_remote_root" "$operation_base" >/dev/null \
  || fail "could not create the worktree-specific remote fixture"
git -C "$FIXTURE_ROOT/worker" config extensions.worktreeConfig true
git -C "$FIXTURE_ROOT/worker" remote add retirement-specific "$worktree_remote"
git -C "$worktree_remote_root" config --worktree branch.main.remote retirement-specific
git -C "$worktree_remote_root" config --worktree branch.main.merge refs/heads/main
FIXTURE_ROOT="$FIXTURE_ROOT" WORKTREE_REMOTE_ROOT="$worktree_remote_root" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-remote-specific', 'project-worker', 'Remote specific', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-remote-specific', 'root-worker', process.env.WORKTREE_REMOTE_ROOT, 'retirement-remote-specific');
db.close();
NODE
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" DEFAULT_HEAD="$operation_base" node --no-warnings <<'NODE' \
  || fail "worktree-specific remote evidence was reused across roots"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const ordinary = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt').roots[0];
const specific = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-remote-specific').roots[0];
if (Object.hasOwn(ordinary.landing, 'remoteUrl') || ordinary.landing.commit !== process.env.DEFAULT_HEAD) process.exit(1);
if (specific.landing.remote !== 'retirement-specific' || Object.hasOwn(specific.landing, 'remoteUrl') || specific.landing.commit === ordinary.landing.commit) process.exit(1);
if (specific.commitsAhead.length === 0 || !specific.blockers.some(blocker => blocker.code === 'unlanded-commits')) process.exit(1);
NODE
git -C "$worktree_remote_root" config --worktree --unset-all branch.main.remote
git -C "$worktree_remote_root" config --worktree --unset-all branch.main.merge
git -C "$FIXTURE_ROOT/worker" remote remove retirement-specific
pass "fm-playbot-lanes: every root resolves its own worktree-specific remote evidence"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET agent_status = NULL WHERE id = ?').run('chat-worker-alt');
db.close();
NODE
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' \
  || fail "a missing unarchived thread state did not block retirement inventory"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker-alt');
const blocker = workspace.blockers.find(candidate => candidate.code === 'thread-state-uncertain');
if (workspace.retirable || blocker?.threads[0]?.id !== 'chat-worker-alt' || blocker.threads[0].status !== null) process.exit(1);
NODE
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET agent_status = ? WHERE id = ?').run('future_state', 'chat-worker-alt');
db.close();
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(retirement_call ws-worker-alt ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' \
  || fail "an unrecognized immediate thread state reached workspace deletion"
const value = JSON.parse(process.env.OUT);
const inspection = value.error?.data?.inspection;
const blocker = inspection?.blockers.find(candidate => candidate.code === 'thread-state-uncertain');
if (!value.error?.message.includes('thread-state-uncertain')) process.exit(1);
if (blocker?.threads[0]?.id !== 'chat-worker-alt' || blocker.threads[0].status !== 'future_state') process.exit(1);
NODE
if [ -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] && grep -F '"channel":"workspace:delete"' "$FIXTURE_ROOT/ipc-calls.jsonl" >/dev/null; then
  fail "an uncertain thread state still invoked workspace:delete"
fi
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET agent_status = ? WHERE id = ?').run('ready', 'chat-worker-alt');
db.close();
NODE
pass "fm-playbot-lanes: missing and unknown thread states block retirement"

# A safe inventory is never authorization: change a persisted safety condition
# after the read and prove retire_workspace catches it before workspace:delete.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET agent_status = ? WHERE id = ?').run('working', 'chat-worker-alt');
db.close();
NODE
printf 'recheck tracked edit\n' >> "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/real-work.txt"
printf 'recheck untracked edit\n' > "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/recheck-untracked.txt"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(retirement_call ws-worker-alt ',"confirm":true')
OUT="$out" node --no-warnings <<'NODE' || fail "retirement did not recheck a thread that started working after inventory"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('active-threads') || !value.error.message.includes('working or pending input')) process.exit(1);
const inspection = value.error.data?.inspection;
if (!inspection || inspection.workspace.id !== 'ws-worker-alt') process.exit(1);
const threadBlocker = inspection.blockers.find(blocker => blocker.code === 'active-threads');
if (threadBlocker?.threads[0]?.id !== 'chat-worker-alt' || threadBlocker.threads[0].status !== 'working') process.exit(1);
const trackedBlocker = inspection.blockers.find(blocker => blocker.code === 'tracked-modifications');
if (trackedBlocker?.paths.join(',') !== 'prototype-game/real-work.txt') process.exit(1);
const untrackedBlocker = inspection.blockers.find(blocker => blocker.code === 'untracked-files');
if (untrackedBlocker?.paths.join(',') !== 'prototype-game/recheck-untracked.txt') process.exit(1);
NODE
if [ -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] && grep -F '"channel":"workspace:delete"' "$FIXTURE_ROOT/ipc-calls.jsonl" >/dev/null; then
  fail "failed immediate safety recheck still invoked workspace:delete"
fi
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE workspace_threads SET agent_status = ? WHERE id = ?').run('ready', 'chat-worker-alt');
db.close();
NODE
git -C "$FIXTURE_ROOT/worker/.worktrees/alt" restore prototype-game/real-work.txt
rm -f "$FIXTURE_ROOT/worker/.worktrees/alt/prototype-game/recheck-untracked.txt"
pass "fm-playbot-lanes: immediate recheck returns exact thread and path blockers"

unregistered_root="$FIXTURE_ROOT/unregistered-workspace"
git clone "$FIXTURE_ROOT/worker-remote.git" "$unregistered_root" >/dev/null \
  || fail "could not create the already-unregistered workspace fixture"
FIXTURE_ROOT="$FIXTURE_ROOT" UNREGISTERED_ROOT="$unregistered_root" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-unregistered', 'project-worker', 'Unregistered', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-unregistered', 'root-worker', process.env.UNREGISTERED_ROOT, 'main');
db.close();
NODE
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" node --no-warnings <<'NODE' \
  || fail "an unregistered clone was not rejected as another repository"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const root = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-unregistered').roots[0];
if (root.gitRegistration !== null) process.exit(1);
if (!root.blockers.some(blocker => blocker.code === 'git-unreadable' && blocker.message.includes('workspace root repository does not match project root root-worker'))) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(retirement_call ws-retire-unregistered ',"confirm":true')
OUT="$out" UNREGISTERED_ROOT="$unregistered_root" node --no-warnings <<'NODE' \
  || fail "retirement did not fail closed on an unregistered clone from another repository"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('failed its immediate retirement safety recheck')) process.exit(1);
if (!value.error.message.includes('workspace root repository does not match project root root-worker')) process.exit(1);
NODE
[ -d "$unregistered_root" ] || fail "the rejected unregistered workspace was unexpectedly removed"
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "repository identity rejection reached destructive IPC"
pass "fm-playbot-lanes: retirement rejects unregistered clones from another repository"

partial_repository="$FIXTURE_ROOT/partial-repository"
partial_remote="$FIXTURE_ROOT/partial-remote.git"
partial_one="$FIXTURE_ROOT/worker/.worktrees/partial-one"
partial_two="$partial_repository/.worktrees/partial
two"
git -C "$FIXTURE_ROOT/worker" fetch --quiet origin main
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-partial-one "$partial_one" origin/main >/dev/null \
  || fail "could not create the first partial-deletion worktree"
git init --initial-branch=main "$partial_repository" >/dev/null \
  || fail "could not initialize the second partial-deletion repository"
git -C "$partial_repository" config user.name "Firstmate tests"
git -C "$partial_repository" config user.email "firstmate-tests@example.invalid"
printf 'second root\n' > "$partial_repository/root.txt"
git -C "$partial_repository" add root.txt
git -C "$partial_repository" commit -m "second root baseline" >/dev/null \
  || fail "could not commit the second partial-deletion repository"
git init --bare --initial-branch=main "$partial_remote" >/dev/null \
  || fail "could not initialize the second partial-deletion remote"
git -C "$partial_repository" remote add origin "$partial_remote"
git -C "$partial_repository" push -u origin main >/dev/null \
  || fail "could not publish the second partial-deletion repository"
git -C "$partial_repository" worktree add -b retirement-partial-two "$partial_two" main >/dev/null \
  || fail "could not create the newline-bearing partial-deletion worktree"
FIXTURE_ROOT="$FIXTURE_ROOT" PARTIAL_ONE="$partial_one" PARTIAL_TWO="$partial_two" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO repositories VALUES (?, ?, ?, ?)')
  .run('repo-partial-two', 'partial-two', path.join(process.env.FIXTURE_ROOT, 'partial-repository'), 'main');
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)')
  .run('root-partial-two', 'project-worker', 'repo-partial-two', 1);
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-partial', 'project-worker', 'Partial deletion', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-partial', 'root-worker', process.env.PARTIAL_ONE, 'retirement-partial-one');
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-partial', 'root-partial-two', process.env.PARTIAL_TWO, 'retirement-partial-two');
db.close();
NODE
printf '1\n' > "$FIXTURE_ROOT/workspace-delete-fail-after"
partial_route_file="$PLAYBOT_LANES_STATE_DIR/routes/partial-retirement-route.json"
printf '%s\n' '{"version":1,"id":"partial-retirement-route","active":true,"supervisor":{"id":"chat-controller","workspaceId":"ws-controller"},"worker":{"id":"chat-retire-partial","workspaceId":"ws-retire-partial"},"createdAt":"2026-08-30T00:00:00.000Z","updatedAt":"2026-08-30T00:00:00.000Z"}' > "$partial_route_file"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(retirement_call ws-retire-partial ',"confirm":true')
rm -f "$FIXTURE_ROOT/workspace-delete-fail-after"
OUT="$out" PARTIAL_ONE="$partial_one" PARTIAL_TWO="$partial_two" node --no-warnings <<'NODE' \
  || fail "a multi-root IPC rejection did not return exact partial-deletion evidence"
const value = JSON.parse(process.env.OUT);
if (!value.error || !value.error.message.includes('partial deletion occurred') || !value.error.message.includes('Do not retry')) process.exit(1);
const data = value.error.data;
if (!data || data.deleted || !data.partialAction || data.postActionComplete) process.exit(1);
if (data.ipc.succeeded || !data.ipc.error.includes('after removing 1 root')) process.exit(1);
if (!data.audit.appended || !data.retryWarning.includes('Do not retry')) process.exit(1);
if (data.verification.checks.workspaceRowCount !== 1 || data.verification.checks.workspaceRootRowCount !== 2) process.exit(1);
const directories = Object.fromEntries(data.verification.checks.worktreeDirectoriesGone.map(entry => [entry.path, entry]));
const registrations = Object.fromEntries(data.verification.checks.gitRegistrationsGone.map(entry => [entry.path, entry]));
if (!directories[process.env.PARTIAL_ONE]?.gone || directories[process.env.PARTIAL_TWO]?.gone) process.exit(1);
if (!registrations[process.env.PARTIAL_ONE]?.gone || registrations[process.env.PARTIAL_TWO]?.gone) process.exit(1);
if (!data.reconciliation.removed.directories.includes(process.env.PARTIAL_ONE)) process.exit(1);
if (!data.reconciliation.remaining.directories.includes(process.env.PARTIAL_TWO)) process.exit(1);
if (data.baseline.database.workspaceRows.length !== 1 || data.baseline.database.workspaceRootRows.length !== 2) process.exit(1);
if (!data.baseline.directories.every(entry => entry.present) || data.baseline.gitRegistrations.length !== 2) process.exit(1);
if (!data.baseline.routes.some(route => route.file === 'partial-retirement-route.json' && route.namesWorkspace && route.active)) process.exit(1);
if (!data.routes.reconciliation.matchingBefore.includes('partial-retirement-route.json')) process.exit(1);
if (!data.routes.reconciliation.matchingAfter.includes('partial-retirement-route.json')) process.exit(1);
if (!data.routes.reconciliation.remainingActive.includes('partial-retirement-route.json')) process.exit(1);
NODE
[ ! -e "$partial_one" ] || fail "the partial-deletion fixture did not remove its first worktree"
[ -d "$partial_two" ] || fail "the partial-deletion fixture removed its newline-bearing second worktree"
retirement_list main > "$retirement_inventory"
OUT_FILE="$retirement_inventory" PARTIAL_ONE="$partial_one" PARTIAL_TWO="$partial_two" node --no-warnings <<'NODE' \
  || fail "inventory became untruthful after a partial Playbot deletion"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-partial');
if (!workspace || workspace.blockers.some(blocker => blocker.code === 'missing-root')) process.exit(1);
const removedRoot = workspace.roots.find(root => root.path === process.env.PARTIAL_ONE);
if (!removedRoot || removedRoot.blockers.length !== 0 || removedRoot.orphan?.directoryPresent !== false) process.exit(1);
if (removedRoot.orphan.gitMetadata.kind !== 'missing-directory' || removedRoot.orphan.registered !== false) process.exit(1);
if (!workspace.roots.some(root => root.path === process.env.PARTIAL_TWO && root.blockers.length === 0)) process.exit(1);
NODE
AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" PARTIAL_ONE="$partial_one" PARTIAL_TWO="$partial_two" node --no-warnings <<'NODE' \
  || fail "the partial-deletion audit did not preserve exact reconciliation evidence"
const fs = require('node:fs');
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-partial' || audit.ipc.succeeded || !audit.deletionObserved) process.exit(1);
if (!audit.deletedPaths.includes(process.env.PARTIAL_ONE) || !audit.remainingPaths.includes(process.env.PARTIAL_TWO)) process.exit(1);
if (!audit.retryWarning.includes('Do not retry') || !audit.verification.problems.length) process.exit(1);
if (!audit.baseline.routes.some(route => route.file === 'partial-retirement-route.json' && route.namesWorkspace)) process.exit(1);
NODE
rm -f "$partial_route_file"
pass "fm-playbot-lanes: rejected multi-root deletion reconciles and audits exact partial state"

root_row_one="$FIXTURE_ROOT/worker/.worktrees/root-row-one"
root_row_two="$partial_repository/.worktrees/root-row-two"
git -C "$FIXTURE_ROOT/worker" fetch --quiet origin main
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-root-row-one "$root_row_one" origin/main >/dev/null \
  || fail "could not create the first root-row reconciliation worktree"
git -C "$partial_repository" worktree add -b retirement-root-row-two "$root_row_two" main >/dev/null \
  || fail "could not create the second root-row reconciliation worktree"
FIXTURE_ROOT="$FIXTURE_ROOT" ROOT_ROW_ONE="$root_row_one" ROOT_ROW_TWO="$root_row_two" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-root-row', 'project-worker', 'Root row partial', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-root-row', 'root-worker', process.env.ROOT_ROW_ONE, 'retirement-root-row-one');
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-root-row', 'root-partial-two', process.env.ROOT_ROW_TWO, 'retirement-root-row-two');
db.close();
NODE
printf '1\n' > "$FIXTURE_ROOT/workspace-delete-root-row-fail-after"
out=$(retirement_call ws-retire-root-row ',"confirm":true')
rm -f "$FIXTURE_ROOT/workspace-delete-root-row-fail-after"
OUT="$out" ROOT_ROW_ONE="$root_row_one" ROOT_ROW_TWO="$root_row_two" node --no-warnings <<'NODE' \
  || fail "an exact root-row removal was not reported as a partial deletion"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('partial deletion occurred')) process.exit(1);
const data = value.error.data;
if (!data.partialAction || data.deleted) process.exit(1);
if (data.verification.checks.workspaceRootRowCount !== 1 || data.verification.checks.workspaceRootRowsGone) process.exit(1);
if (data.reconciliation.removed.workspaceRootRows.length !== 1) process.exit(1);
const removed = data.reconciliation.removed.workspaceRootRows[0];
if (data.reconciliation.remaining.workspaceRootRows.length !== 1) process.exit(1);
const remaining = data.reconciliation.remaining.workspaceRootRows[0];
const expectedRemoved = data.baseline.database.workspaceRootRows.find((row) => row.path !== remaining.path);
if (JSON.stringify(removed) !== JSON.stringify(expectedRemoved)) process.exit(1);
if (!new Set([removed.path, remaining.path]).has(process.env.ROOT_ROW_ONE)) process.exit(1);
if (!new Set([removed.path, remaining.path]).has(process.env.ROOT_ROW_TWO)) process.exit(1);
if (data.reconciliation.added.workspaceRootRows.length !== 0) process.exit(1);
if (data.reconciliation.removed.directories.length !== 0 || data.reconciliation.removed.gitRegistrations.length !== 0) process.exit(1);
if (!data.audit.appended) process.exit(1);
NODE
[ -d "$root_row_one" ] || fail "root-row reconciliation unexpectedly removed the first directory"
[ -d "$root_row_two" ] || fail "root-row reconciliation unexpectedly removed the second directory"
AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings <<'NODE' \
  || fail "the root-row partial-deletion audit lost its exact row delta"
const fs = require('node:fs');
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-root-row' || !audit.deletionObserved) process.exit(1);
if (audit.reconciliation.removed.workspaceRootRows.length !== 1) process.exit(1);
const remaining = audit.reconciliation.remaining.workspaceRootRows[0];
const expectedRemoved = audit.baseline.database.workspaceRootRows.find((row) => row.path !== remaining.path);
if (JSON.stringify(audit.reconciliation.removed.workspaceRootRows[0]) !== JSON.stringify(expectedRemoved)) process.exit(1);
NODE
pass "fm-playbot-lanes: exact root-row deltas report partial deletion"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("UPDATE workspaces SET archive_state = 'archived' WHERE id IN (?, ?)")
  .run('ws-retire-partial', 'ws-retire-root-row');
db.prepare('DELETE FROM project_roots WHERE id = ?').run('root-partial-two');
db.close();
NODE

incomplete_success_root="$FIXTURE_ROOT/worker/.worktrees/incomplete-success"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-incomplete-success "$incomplete_success_root" "$operation_base" >/dev/null \
  || fail "could not create the incomplete-success retirement worktree"
FIXTURE_ROOT="$FIXTURE_ROOT" INCOMPLETE_SUCCESS_ROOT="$incomplete_success_root" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-incomplete-success', 'project-worker', 'Incomplete success', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-incomplete-success', 'root-worker', process.env.INCOMPLETE_SUCCESS_ROOT, 'retirement-incomplete-success');
db.close();
NODE
incomplete_success_route="$PLAYBOT_LANES_STATE_DIR/routes/incomplete-success-route.json"
printf '%s\n' '{"version":1,"id":"incomplete-success-route","active":true,"supervisor":{"id":"chat-controller","workspaceId":"ws-controller"},"worker":{"id":"chat-retire-incomplete-success","workspaceId":"ws-retire-incomplete-success"},"createdAt":"2026-08-30T00:00:00.000Z","updatedAt":"2026-08-30T00:00:00.000Z"}' > "$incomplete_success_route"
printf 'succeed without removal\n' > "$FIXTURE_ROOT/workspace-delete-succeeds-without-removal"
audit_short_write_shim="$FIXTURE_ROOT/audit-short-write-shim.cjs"
audit_file="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl"
audit_file_sync="$FIXTURE_ROOT/audit-file-synced"
audit_directory_sync="$FIXTURE_ROOT/audit-directory-synced"
cat > "$audit_short_write_shim" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalOpenSync = fs.openSync;
const originalWriteSync = fs.writeSync;
const originalFsyncSync = fs.fsyncSync;
const originalWriteFileSync = fs.writeFileSync;
let auditDescriptor = null;
let directoryDescriptor = null;
let shortened = false;
let auditOpened = false;
fs.openSync = function trackAuditOpen(file, ...rest) {
  const descriptor = originalOpenSync.call(fs, file, ...rest);
  const resolved = path.resolve(String(file));
  if (resolved === path.resolve(process.env.FM_TEST_AUDIT_FILE)) {
    auditDescriptor = descriptor;
    auditOpened = true;
  }
  if (resolved === path.dirname(path.resolve(process.env.FM_TEST_AUDIT_FILE))) directoryDescriptor = descriptor;
  return descriptor;
};
fs.writeSync = function shortAuditWrite(descriptor, data, ...rest) {
  if (descriptor === auditDescriptor && !shortened) {
    shortened = true;
    if (Buffer.isBuffer(data)) {
      const [offset, length, position] = rest;
      return originalWriteSync.call(fs, descriptor, data, offset, Math.max(1, Math.floor(length / 2)), position);
    }
    return originalWriteSync.call(fs, descriptor, String(data).slice(0, Math.max(1, Math.floor(String(data).length / 2))), ...rest);
  }
  return originalWriteSync.call(fs, descriptor, data, ...rest);
};
fs.fsyncSync = function recordDurability(descriptor) {
  const result = originalFsyncSync.call(fs, descriptor);
  if (descriptor === auditDescriptor) originalWriteFileSync.call(fs, process.env.FM_TEST_AUDIT_FILE_SYNC, 'synced\n');
  if (descriptor === directoryDescriptor && auditOpened) originalWriteFileSync.call(fs, process.env.FM_TEST_AUDIT_DIRECTORY_SYNC, 'synced\n');
  return result;
};
NODE
rm -f "$audit_file"
out=$(FM_TEST_AUDIT_FILE="$audit_file" \
  FM_TEST_AUDIT_FILE_SYNC="$audit_file_sync" \
  FM_TEST_AUDIT_DIRECTORY_SYNC="$audit_directory_sync" \
  NODE_OPTIONS="--require=$audit_short_write_shim" \
  retirement_call ws-retire-incomplete-success ',"confirm":true')
rm -f "$FIXTURE_ROOT/workspace-delete-succeeds-without-removal"
OUT="$out" INCOMPLETE_SUCCESS_ROOT="$incomplete_success_root" node --no-warnings <<'NODE' \
  || fail "successful IPC mislabeled incomplete removal as deleted"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (value.deleted || !value.partialAction || value.postActionComplete) process.exit(1);
if (!value.ipc.succeeded || value.verification.complete || value.deletionObserved) process.exit(1);
if (!value.retryWarning?.includes('Do not retry')) process.exit(1);
if (value.reconciliation.remaining.workspaceRowCount !== 1) process.exit(1);
if (value.reconciliation.remaining.workspaceRootRows.length !== 1) process.exit(1);
if (!value.reconciliation.remaining.directories.includes(process.env.INCOMPLETE_SUCCESS_ROOT)) process.exit(1);
if (!value.reconciliation.remaining.gitRegistrations.includes(process.env.INCOMPLETE_SUCCESS_ROOT)) process.exit(1);
if (!value.audit.appended) process.exit(1);
if (value.routes.affected.length !== 0) process.exit(1);
if (!value.routes.reconciliation.matchingBefore.includes('incomplete-success-route.json')) process.exit(1);
if (!value.routes.reconciliation.matchingAfter.includes('incomplete-success-route.json')) process.exit(1);
if (!value.routes.reconciliation.remainingActive.includes('incomplete-success-route.json')) process.exit(1);
NODE
[ -f "$audit_file_sync" ] || fail "the completed audit record was not fsynced"
[ -f "$audit_directory_sync" ] || fail "the first audit-file creation was not directory-synced"
AUDIT_FILE="$audit_file" node --no-warnings <<'NODE' \
  || fail "a short audit write left an incomplete durable record"
const rows = require('node:fs').readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n');
if (rows.length !== 1 || JSON.parse(rows[0]).workspace.id !== 'ws-retire-incomplete-success') process.exit(1);
NODE
rm -f "$audit_short_write_shim" "$audit_file_sync" "$audit_directory_sync"
pass "fm-playbot-lanes: audit append completes short writes and syncs creation"

audit_concurrency_shim="$FIXTURE_ROOT/pause-audit-append.cjs"
audit_concurrency_ready="$FIXTURE_ROOT/audit-concurrency-ready"
audit_concurrency_release="$FIXTURE_ROOT/audit-concurrency-release"
audit_concurrency_one_out="$FIXTURE_ROOT/audit-concurrency-one.json"
audit_concurrency_two_out="$FIXTURE_ROOT/audit-concurrency-two.json"
cat > "$audit_concurrency_shim" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalOpenSync = fs.openSync;
const originalWriteSync = fs.writeSync;
const originalWriteFileSync = fs.writeFileSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
let auditDescriptor = null;
let paused = false;
fs.openSync = function trackAuditOpen(file, ...rest) {
  const descriptor = originalOpenSync.call(fs, file, ...rest);
  if (path.resolve(String(file)) === path.resolve(process.env.FM_TEST_AUDIT_FILE)) auditDescriptor = descriptor;
  return descriptor;
};
fs.writeSync = function pauseShortAuditWrite(descriptor, data, ...rest) {
  if (descriptor === auditDescriptor && !paused && Buffer.isBuffer(data)) {
    paused = true;
    const [offset, length, position] = rest;
    const written = originalWriteSync.call(fs, descriptor, data, offset, Math.max(1, Math.floor(length / 2)), position);
    originalWriteFileSync.call(fs, process.env.FM_TEST_AUDIT_READY, 'ready\n');
    while (!fs.existsSync(process.env.FM_TEST_AUDIT_RELEASE)) Atomics.wait(wait, 0, 0, 20);
    return written;
  }
  return originalWriteSync.call(fs, descriptor, data, ...rest);
};
NODE
printf '%s\n%s' '{"seed":true}' '{"incomplete":' > "$audit_file"
printf 'succeed without removal\n' > "$FIXTURE_ROOT/workspace-delete-succeeds-without-removal"
(
  FM_TEST_AUDIT_FILE="$audit_file" \
    FM_TEST_AUDIT_READY="$audit_concurrency_ready" \
    FM_TEST_AUDIT_RELEASE="$audit_concurrency_release" \
    NODE_OPTIONS="--require=$audit_concurrency_shim" \
    retirement_call ws-retire-incomplete-success ',"confirm":true' > "$audit_concurrency_one_out"
) &
audit_concurrency_one_pid=$!
for _ in $(seq 1 100); do
  [ -f "$audit_concurrency_ready" ] && break
  sleep 0.02
done
[ -f "$audit_concurrency_ready" ] || fail "the first audit append did not reach its deterministic short write"
(
  retirement_call ws-retire-incomplete-success ',"confirm":true' > "$audit_concurrency_two_out"
) &
audit_concurrency_two_pid=$!
sleep 0.2
touch "$audit_concurrency_release"
wait "$audit_concurrency_one_pid" || fail "the first concurrent audit append failed"
wait "$audit_concurrency_two_pid" || fail "the second concurrent audit append failed"
rm -f "$FIXTURE_ROOT/workspace-delete-succeeds-without-removal"
OUT_ONE="$audit_concurrency_one_out" OUT_TWO="$audit_concurrency_two_out" AUDIT_FILE="$audit_file" node --no-warnings <<'NODE' \
  || fail "concurrent audit appends interleaved or preserved an incomplete tail"
const fs = require('node:fs');
for (const file of [process.env.OUT_ONE, process.env.OUT_TWO]) {
  const value = JSON.parse(fs.readFileSync(file, 'utf8')).result?.structuredContent;
  if (!value?.audit?.appended || value.workspace?.id !== 'ws-retire-incomplete-success') process.exit(1);
}
const rows = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse);
if (rows.length !== 3 || rows[0].seed !== true) process.exit(1);
if (rows.slice(1).some(row => row.workspace?.id !== 'ws-retire-incomplete-success')) process.exit(1);
NODE
rm -f \
  "$audit_concurrency_shim" \
  "$audit_concurrency_ready" \
  "$audit_concurrency_release" \
  "$audit_concurrency_one_out" \
  "$audit_concurrency_two_out"
pass "fm-playbot-lanes: audit appends serialize and recover incomplete tails"
[ -d "$incomplete_success_root" ] || fail "the incomplete-success fixture unexpectedly removed its worktree"
AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" INCOMPLETE_SUCCESS_ROOT="$incomplete_success_root" ROUTE_FILE="$incomplete_success_route" node --no-warnings <<'NODE' \
  || fail "successful incomplete removal lost reconciliation in the durable audit"
const fs = require('node:fs');
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-incomplete-success' || !audit.ipc.succeeded) process.exit(1);
if (audit.deletionObserved || !audit.retryWarning?.includes('Do not retry')) process.exit(1);
if (!audit.remainingPaths.includes(process.env.INCOMPLETE_SUCCESS_ROOT)) process.exit(1);
if (audit.affectedLaneRoutes.length !== 0 || !audit.routeReconciliation.remainingActive.includes('incomplete-success-route.json')) process.exit(1);
const route = JSON.parse(fs.readFileSync(process.env.ROUTE_FILE, 'utf8'));
if (!route.active || route.retiredWorkspace || route.retiredWorkspaceAt) process.exit(1);
NODE
rm -f "$incomplete_success_route"
pass "fm-playbot-lanes: successful IPC cannot label incomplete removal deleted"

malformed_route_root="$FIXTURE_ROOT/worker/.worktrees/malformed-route"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-malformed-route "$malformed_route_root" "$operation_base" >/dev/null \
  || fail "could not create the malformed-route retirement worktree"
FIXTURE_ROOT="$FIXTURE_ROOT" MALFORMED_ROUTE_ROOT="$malformed_route_root" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run('ws-retire-malformed-route', 'project-worker', 'Malformed route', 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run('ws-retire-malformed-route', 'root-worker', process.env.MALFORMED_ROUTE_ROOT, 'retirement-malformed-route');
db.close();
NODE
malformed_route_file="$PLAYBOT_LANES_STATE_DIR/routes/malformed-retirement-route.json"
printf '%s\n' '{}' > "$malformed_route_file"
out=$(retirement_call ws-retire-malformed-route ',"confirm":true')
OUT="$out" ROUTE_FILE_NAME="$(basename "$malformed_route_file")" node --no-warnings <<'NODE' \
  || fail "malformed route state disappeared from post-action cleanup"
const value = JSON.parse(process.env.OUT).result.structuredContent;
if (!value.deleted || !value.verification.complete || value.postActionComplete) process.exit(1);
if (!value.routes.problems.some(problem => problem.includes(process.env.ROUTE_FILE_NAME))) process.exit(1);
if (!value.routes.reconciliation.uncertain.some(problem => problem.includes(`baseline ${process.env.ROUTE_FILE_NAME}`))) process.exit(1);
if (!value.audit.appended || !value.problems.some(problem => problem.includes(process.env.ROUTE_FILE_NAME))) process.exit(1);
NODE
[ -f "$malformed_route_file" ] || fail "retirement silently removed the malformed route evidence"
AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" ROUTE_FILE_NAME="$(basename "$malformed_route_file")" node --no-warnings <<'NODE' \
  || fail "malformed route cleanup failure was absent from the durable audit"
const fs = require('node:fs');
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-malformed-route' || !audit.ipc.succeeded) process.exit(1);
if (!audit.routeProblems.some(problem => problem.includes(process.env.ROUTE_FILE_NAME))) process.exit(1);
NODE
rm -f "$malformed_route_file"
pass "fm-playbot-lanes: invalid route objects make post-action cleanup incomplete"

# Register a real durable route naming the retiring workspace so deletion has
# to clean it up as part of the public behavior.
printf '%s\n' '{"session_id":"controller-session","cwd":"fixture-controller","tool_name":"mcp__playbot_lanes__register_lane"}' \
  | node --no-warnings "$SCRIPT" hook-pretool
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"register_lane\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker-alt\",\"thread\":\"chat-worker-alt\"}}}")
retirement_lane=$(OUT="$out" node -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.lane.id)')
[ -n "$retirement_lane" ] || fail "could not create the route cleanup fixture"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const rollout = path.join(process.env.FIXTURE_ROOT, 'harness', 'worker-alt-retirement-rollout.jsonl');
const now = '2026-08-29T12:01:00.000Z';
fs.writeFileSync(rollout, [
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'user_message', message: 'Final retirement task' } }),
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'agent_message', message: 'RETIREMENT ACK', phase: 'final_answer' } }),
  JSON.stringify({ timestamp: now, type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn-worker-alt-retirement', last_agent_message: 'RETIREMENT ACK', completed_at: 1788004860, duration_ms: 100 } }),
].join('\n') + '\n');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'harness', 'state_5.sqlite'));
db.prepare('INSERT OR REPLACE INTO threads VALUES (?, ?, ?, ?, ?, ?)')
  .run('worker-alt-session', rollout, path.join(process.env.FIXTURE_ROOT, 'worker', '.worktrees', 'alt'), 'Alt greeting', 1788004860000, 0);
db.close();
NODE
route_pause="$FIXTURE_ROOT/pause-route-notification.cjs"
route_ready="$FIXTURE_ROOT/route-notification-ready"
route_release="$FIXTURE_ROOT/route-notification-release"
route_hook_out="$FIXTURE_ROOT/route-notification-hook.out"
retirement_concurrent_out="$FIXTURE_ROOT/retirement-concurrent.out"
cat > "$route_pause" <<'NODE'
const fs = require('node:fs');
const originalWriteFileSync = fs.writeFileSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
fs.writeFileSync = function pausedRouteWrite(file, data, ...rest) {
  let route = null;
  if (String(file).startsWith(`${process.env.FM_TEST_ROUTE_FILE}.`) && String(file).endsWith('.tmp')) {
    try {
      route = JSON.parse(String(data));
    } catch {
      route = null;
    }
  }
  if (route?.lastNotifiedTurnId === 'turn-worker-alt-retirement') {
    originalWriteFileSync.call(fs, file, data, ...rest);
    originalWriteFileSync.call(fs, process.env.FM_TEST_ROUTE_READY, 'ready\n');
    while (!fs.existsSync(process.env.FM_TEST_ROUTE_RELEASE)) Atomics.wait(wait, 0, 0, 20);
    return;
  }
  return originalWriteFileSync.call(fs, file, data, ...rest);
};
NODE
rm -f "$route_ready" "$route_release" "$route_hook_out" "$retirement_concurrent_out" "$FIXTURE_ROOT/ipc-calls.jsonl"
(
  printf '%s\n' '{"session_id":"worker-alt-session","stop_hook_active":false}' \
    | FM_TEST_ROUTE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$retirement_lane.json" \
      FM_TEST_ROUTE_READY="$route_ready" \
      FM_TEST_ROUTE_RELEASE="$route_release" \
      NODE_OPTIONS="--require=$route_pause" \
      PLAYBOT_LANES_DRY_RUN=1 \
      node --no-warnings "$SCRIPT" hook-stop > "$route_hook_out" 2>&1
) &
route_hook_pid=$!
route_paused=0
for _ in $(seq 1 100); do
  if [ -f "$route_ready" ]; then
    route_paused=1
    break
  fi
  sleep 0.02
done
if [ "$route_paused" != 1 ]; then
  wait "$route_hook_pid" >/dev/null 2>&1 || true
  fail "the concurrent Stop notification did not reach its paused durable route write: $(cat "$route_hook_out")"
fi
(
  retirement_call ws-worker-alt ',"confirm":true' > "$retirement_concurrent_out"
) &
retirement_pid=$!
sleep 0.2
if [ -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] \
  && grep -F '"channel":"workspace:delete"' "$FIXTURE_ROOT/ipc-calls.jsonl" >/dev/null; then
  printf 'release\n' > "$route_release"
  wait "$route_hook_pid" >/dev/null 2>&1 || true
  wait "$retirement_pid" >/dev/null 2>&1 || true
  fail "retirement reached workspace:delete before capturing its serialized route baseline"
fi
printf 'release\n' > "$route_release"
route_hook_status=0
wait "$route_hook_pid" || route_hook_status=$?
retirement_status=0
wait "$retirement_pid" || retirement_status=$?
[ "$route_hook_status" = 0 ] || fail "the concurrent Stop notification failed: $(cat "$route_hook_out")"
[ "$retirement_status" = 0 ] || fail "concurrent retirement failed before returning JSON"
out=$(cat "$retirement_concurrent_out")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" HEAD_COMMIT="$retirement_head" LANE_ID="$retirement_lane" node --no-warnings <<'NODE' \
  || fail "confirmed safe workspace retirement did not report complete verified deletion"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
const deletes = calls.filter(call => call.channel === 'workspace:delete');
if (deletes.length !== 1) process.exit(1);
if (JSON.stringify(deletes[0].payload) !== JSON.stringify({ workspaceId: 'ws-worker-alt', preserveWorktrees: false })) process.exit(1);
if (!value.deleted || !value.postActionComplete || !value.verification.complete) process.exit(1);
if (!value.verification.checks.workspaceRowGone || !value.verification.checks.workspaceRootRowsGone) process.exit(1);
if (!value.verification.checks.worktreeDirectoriesGone.every(check => check.gone)) process.exit(1);
if (!value.verification.checks.gitRegistrationsGone.every(check => check.gone)) process.exit(1);
if (!value.routes.affected.some(route => route.id === process.env.LANE_ID && route.deactivated)) process.exit(1);
if (!value.routes.reconciliation.changedFiles.includes(`${process.env.LANE_ID}.json`)) process.exit(1);
if (!value.audit.appended || value.problems.length !== 0) process.exit(1);
NODE

[ ! -e "$FIXTURE_ROOT/worker/.worktrees/alt" ] || fail "Playbot IPC left the retired worktree directory"
git -C "$FIXTURE_ROOT/worker" worktree list --porcelain | grep -F "$FIXTURE_ROOT/worker/.worktrees/alt" >/dev/null \
  && fail "Playbot IPC left the retired Git worktree registration"
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "Playbot IPC left workspace database rows"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'), { readOnly: true });
if (db.prepare('SELECT COUNT(*) AS count FROM workspaces WHERE id = ?').get('ws-worker-alt').count !== 0) process.exit(1);
if (db.prepare('SELECT COUNT(*) AS count FROM workspace_roots WHERE workspace_id = ?').get('ws-worker-alt').count !== 0) process.exit(1);
db.close();
NODE
LANE_FILE="$PLAYBOT_LANES_STATE_DIR/routes/$retirement_lane.json" node --no-warnings <<'NODE' \
  || fail "retirement did not deactivate the durable lane route"
const route = JSON.parse(require('node:fs').readFileSync(process.env.LANE_FILE, 'utf8'));
if (route.active !== false || route.retiredWorkspace !== 'ws-worker-alt' || !route.retiredWorkspaceAt) process.exit(1);
NODE
pass "fm-playbot-lanes: concurrent Stop notification cannot reactivate retired routes"
AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" HEAD_COMMIT="$retirement_head" LANE_ID="$retirement_lane" node --no-warnings <<'NODE' \
  || fail "retirement audit did not preserve exact Git, landing, path, and route evidence"
const fs = require('node:fs');
const rows = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse);
const audit = rows.at(-1);
if (audit.workspace.id !== 'ws-worker-alt' || audit.project.id !== 'project-worker') process.exit(1);
if (audit.landingBranch !== 'main' || audit.heads[0].commit !== process.env.HEAD_COMMIT) process.exit(1);
if (audit.verifiedLandingCommits[0].commit !== process.env.HEAD_COMMIT) process.exit(1);
if (audit.deletedPaths.length !== 1 || audit.remainingPaths.length !== 0) process.exit(1);
if (!audit.affectedLaneRoutes.some(route => route.id === process.env.LANE_ID && route.deactivated)) process.exit(1);
if (!audit.verification.complete || !audit.ipc.succeeded) process.exit(1);
if ((fs.statSync(process.env.AUDIT_FILE).mode & 0o777) !== 0o600) process.exit(1);
NODE
pass "fm-playbot-lanes: confirmed retirement uses exact IPC and verifies audit, routes, database, directory, and Git removal"

# ---------------------------------------------------------------------------
# Retirement cleanup passes: discardable build output, orphaned roots, local
# landing evidence for a local-only registry project, and an explicit recorded
# discard authorization, each with the refusals it must preserve.
# ---------------------------------------------------------------------------

retire_home="$FIXTURE_ROOT/retire-home"
cleanup_out="$FIXTURE_ROOT/retirement-cleanup-out.json"
mkdir -p "$retire_home/state" "$retire_home/data"
cat > "$retire_home/data/projects.md" <<'MD'
# Projects

- frog [local-only +yolo] - local-only fixture project (added 2026-09-23)
- remote-proj [no-mistakes] - remote-backed fixture project (added 2026-09-23)
MD

add_retirement_workspace() {
  FIXTURE_ROOT="$FIXTURE_ROOT" WS_ID="$1" WS_PATH="$2" WS_BRANCH="$3" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('INSERT INTO workspaces VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
  .run(process.env.WS_ID, 'project-worker', process.env.WS_ID, 'worktree', 0, 'active', now, now);
db.prepare('INSERT INTO workspace_roots VALUES (?, ?, ?, ?)')
  .run(process.env.WS_ID, 'root-worker', process.env.WS_PATH, process.env.WS_BRANCH);
db.close();
NODE
}

set_retirement_thread() {
  FIXTURE_ROOT="$FIXTURE_ROOT" THREAD_ID="$1" WS_ID="$2" THREAD_STATUS="$3" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = new Date().toISOString();
db.prepare('DELETE FROM workspace_threads WHERE id = ?').run(process.env.THREAD_ID);
if (process.env.THREAD_STATUS !== 'none') {
  db.prepare(`INSERT INTO workspace_threads (
    id, workspace_id, title, position, is_active, session_id, approval_mode,
    plan_mode, ephemeral, draft_input, pending_queue_json, agent_status,
    has_unread, last_user_activity_at, created_at, updated_at, archived
  ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`)
    .run(process.env.THREAD_ID, process.env.WS_ID, process.env.THREAD_ID, 0, 1, null, 'full-access', 0, 0, '', null, process.env.THREAD_STATUS, 0, now, now, now, 0);
}
db.close();
NODE
}

cleanup_list() {
  PLAYBOT_LANES_CONTROLLER_ROOT="$retire_home" \
    rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_retirable_workspaces\",\"arguments\":{\"project\":$worker_json,\"landingBranch\":\"$1\"${2:-}}}}"
}

cleanup_retire() {
  FM_HOME="$retire_home" "$ROOT/bin/fm-one-way-gate.py" record --kind deletion \
    --values "$(jq -cn --arg target "$1" '{system:"playbot-workspace",target:$target}')" \
    --words 'Fixture owner approves this exact workspace retirement' \
    --source "captain-message:retirement-fixture-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')" \
    --permanent 'The Playbot workspace and its worktrees may be removed permanently.' >/dev/null
  PLAYBOT_LANES_CONTROLLER_ROOT="$retire_home" \
    rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"retire_workspace\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"$1\",\"landingBranch\":\"$2\",\"confirm\":true${3:-}}}}"
}

no_delete_ipc() {
  if [ -s "$FIXTURE_ROOT/ipc-calls.jsonl" ] && grep -F '"channel":"workspace:delete"' "$FIXTURE_ROOT/ipc-calls.jsonl" >/dev/null; then
    fail "$1"
  fi
}

rpc '{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "retirement cleanup inputs were not exposed"
const tools = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.tools;
const list = tools.find(tool => tool.name === 'list_retirable_workspaces');
const retire = tools.find(tool => tool.name === 'retire_workspace');
if (!list.inputSchema.properties.registryProject || list.inputSchema.required.includes('registryProject')) process.exit(1);
const discard = retire.inputSchema.properties.discardLocalChanges;
if (!discard || retire.inputSchema.required.includes('discardLocalChanges')) process.exit(1);
if (discard.required.join(',') !== 'authorization,allow' || discard.additionalProperties !== false) process.exit(1);
const codes = discard.properties.allow.items.enum;
if (codes.join(',') !== 'tracked-modifications,untracked-files,ignored-files,orphaned-files,unlanded-commits,prune-would-drop-unlanded-head') process.exit(1);
if (['active-threads', 'thread-state-uncertain', 'local-workspace', 'live-task-record'].some(code => codes.includes(code))) process.exit(1);
NODE
pass "fm-playbot-lanes: retirement cleanup exposes registry posture and discard authorization inputs"

# Gitignored build caches and Playbot's native addon tree are discardable, and
# a native file byte-identical to the main clone's copy is identified as such.
worker_exclude="$(git -C "$FIXTURE_ROOT/worker" rev-parse --path-format=absolute --git-common-dir)/info/exclude"
mkdir -p "$(dirname "$worker_exclude")"
printf '.godot/\n__pycache__/\n.task_tmp/\nprototype-game/addons/playbot/native/\n' >> "$worker_exclude"
git -C "$FIXTURE_ROOT/worker" fetch --quiet origin main
cache_ws="$FIXTURE_ROOT/worker/.worktrees/cache-output"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-cache-output "$cache_ws" origin/main >/dev/null \
  || fail "could not create the build-output worktree"
mkdir -p "$cache_ws/prototype-game/.godot/imported" "$cache_ws/tools/__pycache__" "$cache_ws/.task_tmp" \
  "$cache_ws/prototype-game/addons/playbot/native/lib" "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/native/lib"
printf 'import cache\n' > "$cache_ws/prototype-game/.godot/imported/icon.ctex"
printf 'bytecode\n' > "$cache_ws/tools/__pycache__/lint.cpython-313.pyc"
printf 'scratch\n' > "$cache_ws/.task_tmp/run.log"
printf 'native rtc bytes\n' > "$cache_ws/prototype-game/addons/playbot/native/lib/libplaybot_rtc.so"
printf 'native rtc bytes\n' > "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/native/lib/libplaybot_rtc.so"
printf 'workspace-only notice\n' > "$cache_ws/prototype-game/addons/playbot/native/NOTICE.md"
add_retirement_workspace ws-retire-cache "$cache_ws" retirement-cache-output
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "gitignored build output or the native addon tree still blocked retirement"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.ignoredBoundary.includes('addons/playbot/native')) process.exit(1);
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-cache');
if (!workspace.retirable || workspace.blockers.length !== 0) process.exit(1);
const root = workspace.roots[0];
if (root.ignoredPathCount !== 5 || root.ignoredPaths.length !== 5 || root.blockingIgnoredPaths.length !== 0) process.exit(1);
const byPath = Object.fromEntries(root.discardableIgnoredPaths.map(entry => [entry.path, entry]));
if (byPath['prototype-game/.godot/imported/icon.ctex']?.kind !== 'build-cache') process.exit(1);
if (byPath['tools/__pycache__/lint.cpython-313.pyc']?.kind !== 'build-cache') process.exit(1);
if (byPath['.task_tmp/run.log']?.kind !== 'build-cache') process.exit(1);
if (byPath['prototype-game/addons/playbot/native/lib/libplaybot_rtc.so']?.identity !== 'matches-main-clone') process.exit(1);
if (byPath['prototype-game/addons/playbot/native/NOTICE.md']?.identity !== 'absent-from-main-clone') process.exit(1);
if (byPath['prototype-game/addons/playbot/native/NOTICE.md']?.kind !== 'playbot-native-addon') process.exit(1);
NODE
printf 'ignored work\n' > "$cache_ws/prototype-game/ignored-retirement.txt"
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an ignored path outside build output stopped blocking beside discardable caches"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-cache');
const blocker = workspace.blockers.find(candidate => candidate.code === 'ignored-files');
if (workspace.retirable || blocker?.paths.join(',') !== 'prototype-game/ignored-retirement.txt') process.exit(1);
if (workspace.roots[0].discardableIgnoredPaths.length !== 5) process.exit(1);
NODE
rm -f "$cache_ws/prototype-game/ignored-retirement.txt"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-cache main ',"discardLocalChanges":{"authorization":"discard old commit","allow":["unlanded-commits"],"commits":["0000000000000000000000000000000000000000"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a stale commit authorization was accepted for a clean workspace"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (value.error?.data?.uncoveredBlockers?.map(blocker => blocker.code).join(',') !== 'discard-authorization-stale') process.exit(1);
NODE
no_delete_ipc "a stale commit authorization reached workspace:delete"
cleanup_list main > "$cleanup_out"
cleanup_retire ws-retire-cache main > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings <<'NODE' \
  || fail "a workspace holding only discardable build output did not retire with an audited path record"
const fs = require('node:fs');
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete || value.discard.authorization !== null) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-cache' || audit.discard.roots[0].discardableIgnoredPaths.length !== 5) process.exit(1);
if (audit.discard.roots[0].trackedPaths.length !== 0 || audit.verifiedLandingCommits[0].evidence !== 'remote') process.exit(1);
NODE
[ ! -e "$cache_ws" ] || fail "the build-output workspace directory survived retirement"
pass "fm-playbot-lanes: gitignored build output and the native addon tree are discardable while other ignored paths block"

ignored_ws="$FIXTURE_ROOT/worker/.worktrees/ignored-discard"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-ignored-discard "$ignored_ws" origin/main >/dev/null \
  || fail "could not create the ignored-discard worktree"
printf 'ignored but not build output\n' > "$ignored_ws/prototype-game/ignored-retirement.txt"
add_retirement_workspace ws-retire-ignored-discard "$ignored_ws" retirement-ignored-discard
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-ignored-discard main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "unclassified ignored work was discarded without authorization"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('ignored-files')) process.exit(1);
NODE
no_delete_ipc "an unauthorized ignored path reached workspace:delete"
cleanup_list main > "$cleanup_out"
cleanup_retire ws-retire-ignored-discard main ',"discardLocalChanges":{"authorization":"discard ignored work","allow":["ignored-files"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings <<'NODE' \
  || fail "an authorized ignored path was not retired and audited"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-ignored-discard' || audit.discard.authorization !== 'discard ignored work') process.exit(1);
if (audit.discard.roots[0].ignoredPaths.join(',') !== 'prototype-game/ignored-retirement.txt') process.exit(1);
NODE
pass "fm-playbot-lanes: an explicitly authorized ignored path is discarded with its exact path in the audit"

# An untracked plugin file at an exact injected path, or byte-identical to the
# main clone's copy, is discardable, while an unidentified addon file and a
# sibling non-ignored source file must still block the same workspace.
addon_ws="$FIXTURE_ROOT/worker/.worktrees/addon-injected"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-addon-injected "$addon_ws" origin/main >/dev/null \
  || fail "could not create the addon injection worktree"
mkdir -p "$addon_ws/prototype-game/addons/playbot/icons" "$addon_ws/prototype-game/addons/playbot-other" \
  "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/icons"
printf 'injected plugin\n' > "$addon_ws/prototype-game/addons/playbot/plugin.cfg"
printf 'injected icon\n' > "$addon_ws/prototype-game/addons/playbot/icons/logo.svg"
printf 'injected icon\n' > "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/icons/logo.svg"
printf 'user tool\n' > "$addon_ws/prototype-game/addons/playbot/my_tool.gd"
printf 'main clone tool\n' > "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/my_tool.gd"
printf 'source work\n' > "$addon_ws/prototype-game/addons/playbot-other/user.gd"
add_retirement_workspace ws-retire-addon "$addon_ws" retirement-addon-injected
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "injected addon paths and user source were not separated"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-addon');
const root = workspace.roots[0];
if (workspace.retirable || root.blockingUntrackedPaths.join(',') !== 'prototype-game/addons/playbot-other/user.gd,prototype-game/addons/playbot/my_tool.gd') process.exit(1);
const byPath = Object.fromEntries(root.discardableUntrackedPaths.map(entry => [entry.path, entry]));
if (Object.keys(byPath).length !== 2) process.exit(1);
if (byPath['prototype-game/addons/playbot/plugin.cfg']?.kind !== 'playbot-addon') process.exit(1);
if (byPath['prototype-game/addons/playbot/icons/logo.svg']?.identity !== 'matches-main-clone') process.exit(1);
NODE
rm "$addon_ws/prototype-game/addons/playbot-other/user.gd" "$addon_ws/prototype-game/addons/playbot/my_tool.gd"
rm -r "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/icons" "$FIXTURE_ROOT/worker/prototype-game/addons/playbot/my_tool.gd"
printf 'injected icon\n' > "$addon_ws/prototype-game/addons/playbot/icons/logo.svg"
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an addon file absent from the main clone was discardable"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-addon');
if (workspace.retirable || workspace.roots[0].blockingUntrackedPaths.join(',') !== 'prototype-game/addons/playbot/icons/logo.svg') process.exit(1);
NODE
rm -r "$addon_ws/prototype-game/addons/playbot/icons"
cleanup_list main > "$cleanup_out"
cleanup_retire ws-retire-addon main > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings <<'NODE' || fail "injected untracked addon files did not retire with audit evidence"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (!value.deleted || !value.postActionComplete) process.exit(1);
if (audit.discard.roots[0].discardableUntrackedPaths.map(entry => entry.path).join(',') !== 'prototype-game/addons/playbot/plugin.cfg') process.exit(1);
NODE
pass "fm-playbot-lanes: exact or byte-identified injected addon files are discardable and other untracked files block"

# Discarding local changes needs an explicit authorization naming each blocker
# code, and unlanded commits need every exact commit id.
discard_ws="$FIXTURE_ROOT/worker/.worktrees/discard-work"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-discard-work "$discard_ws" origin/main >/dev/null \
  || fail "could not create the discard worktree"
git -C "$discard_ws" config user.name "Firstmate tests"
git -C "$discard_ws" config user.email "firstmate-tests@example.invalid"
printf 'unlanded work\n' > "$discard_ws/prototype-game/unlanded.txt"
git -C "$discard_ws" add prototype-game/unlanded.txt
git -C "$discard_ws" commit -m "unlanded discard work" >/dev/null || fail "could not create the unlanded commit"
discard_commit=$(git -C "$discard_ws" rev-parse HEAD)
printf 'abandoned edit\n' >> "$discard_ws/prototype-game/real-work.txt"
printf 'editor churn\n' >> "$discard_ws/prototype-game/project.godot"
printf 'abandoned scratch\n' > "$discard_ws/prototype-game/scratch.txt"
add_retirement_workspace ws-retire-discard "$discard_ws" retirement-discard-work
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" COMMIT="$discard_commit" node --no-warnings <<'NODE' || fail "inventory did not say which blockers an authorization could discard"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-discard');
if (workspace.retirable || !workspace.discard.possible) process.exit(1);
if (workspace.discard.codes.slice().sort().join(',') !== 'tracked-modifications,unlanded-commits,untracked-files') process.exit(1);
if (workspace.discard.unlandedCommits.join(',') !== process.env.COMMIT) process.exit(1);
const local = value.workspaces.find(candidate => candidate.workspace.id === 'ws-worker');
if (local.discard.possible || !local.discard.neverDiscardableCodes.includes('local-workspace')) process.exit(1);
NODE
full_discard=",\"discardLocalChanges\":{\"authorization\":\"whatever local changes are there, if it's not needed can be discarded\",\"allow\":[\"tracked-modifications\",\"untracked-files\",\"unlanded-commits\"],\"commits\":[\"$discard_commit\"]}"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-discard main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "local changes were discarded without an authorization"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('tracked-modifications') || value.error.data.uncoveredBlockers) process.exit(1);
NODE
cleanup_retire ws-retire-discard main ',"discardLocalChanges":{"authorization":"discard it","allow":["tracked-modifications","untracked-files"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an authorization that did not name unlanded commits deleted them"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('beyond what the discard authorization covers')) process.exit(1);
if (value.error.data.uncoveredBlockers.map(blocker => blocker.code).join(',') !== 'unlanded-commits') process.exit(1);
NODE
cleanup_retire ws-retire-discard main ',"discardLocalChanges":{"authorization":"discard it","allow":["tracked-modifications","untracked-files","unlanded-commits"],"commits":["0000000000000000000000000000000000000000"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" COMMIT="$discard_commit" node --no-warnings <<'NODE' || fail "an authorization naming the wrong commit was accepted"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
const codes = value.error?.data?.uncoveredBlockers?.map(blocker => blocker.code) ?? [];
if (codes.join(',') !== 'unlanded-commits,discard-authorization-stale') process.exit(1);
if (!value.error.message.includes(process.env.COMMIT)) process.exit(1);
NODE
for bad in \
  ',"discardLocalChanges":{"authorization":"","allow":["untracked-files"]}' \
  ',"discardLocalChanges":{"authorization":"discard it","allow":["active-threads"]}' \
  ',"discardLocalChanges":{"authorization":"discard it","allow":["untracked-files"],"commits":["0000000000000000000000000000000000000000"]}' \
  ',"discardLocalChanges":{"authorization":"discard it","allow":["unlanded-commits"],"commits":["abc123"]}'
do
  cleanup_retire ws-retire-discard main "$bad" > "$cleanup_out"
  OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a malformed discard authorization was not refused: $bad"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('discardLocalChanges')) process.exit(1);
NODE
done
no_delete_ipc "an insufficient or malformed discard authorization reached workspace:delete"
pass "fm-playbot-lanes: discard authorization must name each blocker and every exact unlanded commit"

for thread_status in working pending_input mystery-state; do
  set_retirement_thread chat-retire-discard ws-retire-discard "$thread_status"
  cleanup_retire ws-retire-discard main "$full_discard" > "$cleanup_out"
  OUT_FILE="$cleanup_out" STATUS="$thread_status" node --no-warnings <<'NODE' || fail "a discard authorization cleared a $thread_status chat"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
const codes = value.error?.data?.uncoveredBlockers?.map(blocker => blocker.code) ?? [];
const expected = process.env.STATUS === 'mystery-state' ? 'thread-state-uncertain' : 'active-threads';
if (codes.join(',') !== expected) process.exit(1);
NODE
done
set_retirement_thread chat-retire-discard ws-retire-discard none
printf 'worktree=%s\nkind=ship\n' "$discard_ws" > "$retire_home/state/fm-discard-task.meta"
cleanup_retire ws-retire-discard main "$full_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a discard authorization cleared a workspace named by a live task record"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
const blocker = value.error?.data?.uncoveredBlockers?.find(candidate => candidate.code === 'live-task-record');
if (!blocker || blocker.records[0].file !== 'fm-discard-task.meta' || !blocker.records[0].reason.includes('worktree')) process.exit(1);
NODE
rm -f "$retire_home/state/fm-discard-task.meta"
printf 'fm-playbot-lane-poll-v8\nworking\n' > "$retire_home/state/ws-retire-discard.lane-poll"
cleanup_retire ws-retire-discard main "$full_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a workspace-keyed lane poll did not block retirement"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
const blocker = value.error?.data?.uncoveredBlockers?.find(candidate => candidate.code === 'live-task-record');
if (blocker?.records[0].file !== 'ws-retire-discard.lane-poll') process.exit(1);
NODE
rm -f "$retire_home/state/ws-retire-discard.lane-poll"
printf 'worktree=%s\nproject=%s\n' "$FIXTURE_ROOT/elsewhere" "$FIXTURE_ROOT/worker" > "$retire_home/state/fm-unrelated.meta"
no_delete_ipc "a chat or live task record refusal reached workspace:delete"
pass "fm-playbot-lanes: discard authorization never clears active or uncertain chats or live task records"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-discard main "$full_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" COMMIT="$discard_commit" node --no-warnings <<'NODE' \
  || fail "an authorized discard did not retire and record the authorization and exact discarded paths"
const fs = require('node:fs');
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const deletes = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse).filter(call => call.channel === 'workspace:delete');
if (deletes.length !== 1 || deletes[0].payload.workspaceId !== 'ws-retire-discard') process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-discard') process.exit(1);
if (audit.discard.authorization !== "whatever local changes are there, if it's not needed can be discarded") process.exit(1);
const root = audit.discard.roots[0];
if (root.trackedPaths.join(',') !== 'prototype-game/real-work.txt') process.exit(1);
if (root.allowedChurnPaths.join(',') !== 'prototype-game/project.godot') process.exit(1);
if (root.untrackedPaths.join(',') !== 'prototype-game/scratch.txt') process.exit(1);
if (root.unlandedCommits.map(entry => `${entry.commit} ${entry.subject}`).join(',') !== `${process.env.COMMIT} unlanded discard work`) process.exit(1);
if (audit.discard.commits.join(',') !== process.env.COMMIT) process.exit(1);
NODE
[ ! -e "$discard_ws" ] || fail "the authorized discard left the workspace directory"
[ "$(git -C "$FIXTURE_ROOT/worker" rev-parse retirement-discard-work)" = "$discard_commit" ] \
  || fail "retirement removed the discarded workspace's branch"
rm -f "$retire_home/state/fm-unrelated.meta"
pass "fm-playbot-lanes: an authorized discard retires one workspace and audits the authorization and exact paths"

# Orphaned roots: a missing directory is registration cleanup, and a directory
# whose Git metadata is gone is inventoried and removed only with authorization.
missing_ws="$FIXTURE_ROOT/worker/.worktrees/missing-dir"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-missing-dir "$missing_ws" origin/main >/dev/null \
  || fail "could not create the missing-directory worktree"
rm -rf "$missing_ws"
add_retirement_workspace ws-retire-missing "$missing_ws" retirement-missing-dir
orphan_storage="$PLAYBOT_DESKTOP_DIR/worktrees/repo-worker"
make_orphan() {
  mkdir -p "$1"
  printf 'gitdir: %s\n' "$FIXTURE_ROOT/deleted-clone/.git/worktrees/$(basename "$1")" > "$1/.git"
}
files_orphan="$orphan_storage/orphan-files"
make_orphan "$files_orphan"
mkdir -p "$files_orphan/prototype-game/.godot"
printf 'unaccounted work\n' > "$files_orphan/prototype-game/notes.txt"
printf 'cache\n' > "$files_orphan/prototype-game/.godot/cache.bin"
add_retirement_workspace ws-retire-orphan-files "$files_orphan" retirement-orphan-files
cache_orphan="$orphan_storage/orphan-cache"
make_orphan "$cache_orphan"
mkdir -p "$cache_orphan/prototype-game/.godot"
printf 'cache\n' > "$cache_orphan/prototype-game/.godot/cache.bin"
add_retirement_workspace ws-retire-orphan-cache "$cache_orphan" retirement-orphan-cache
large_orphan="$orphan_storage/orphan-large"
make_orphan "$large_orphan"
for index in $(seq 1 8295); do
  printf 'unaccounted work\n' > "$large_orphan/file-$index.txt"
done
add_retirement_workspace ws-retire-orphan-large "$large_orphan" retirement-orphan-large
branch_orphan="$orphan_storage/orphan-main-branch"
make_orphan "$branch_orphan"
add_retirement_workspace ws-retire-orphan-branch "$branch_orphan" main
outside_orphan="$FIXTURE_ROOT/outside-orphan"
make_orphan "$outside_orphan"
add_retirement_workspace ws-retire-orphan-outside "$outside_orphan" retirement-orphan-outside
empty_orphan="$orphan_storage/orphan-empty"
make_orphan "$empty_orphan"
add_retirement_workspace ws-retire-orphan-empty "$empty_orphan" retirement-orphan-empty
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "orphaned roots were not classified with inventory evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const byId = Object.fromEntries(value.workspaces.map(workspace => [workspace.workspace.id, workspace]));
const missing = byId['ws-retire-missing'];
if (!missing.retirable || missing.roots[0].orphan.directoryPresent !== false || missing.roots[0].orphan.registered !== true) process.exit(1);
const files = byId['ws-retire-orphan-files'];
const filesBlocker = files.blockers.find(blocker => blocker.code === 'orphaned-files');
if (files.retirable || !files.discard.possible || files.blockers.length !== 1) process.exit(1);
if (files.roots[0].orphan.gitMetadata.kind !== 'dangling-gitdir-file') process.exit(1);
if (filesBlocker.inventory.otherPathsSample.join(',') !== 'prototype-game/notes.txt') process.exit(1);
if (filesBlocker.inventory.buildCacheFileCount !== 1 || filesBlocker.inventory.fileCount !== 2) process.exit(1);
if (files.verdict !== 'orphaned' || filesBlocker.inventory.paths.join(',') !== 'prototype-game/.godot/cache.bin,prototype-game/notes.txt') process.exit(1);
if (filesBlocker.inventory.otherPaths.join(',') !== 'prototype-game/notes.txt') process.exit(1);
const cache = byId['ws-retire-orphan-cache'];
if (cache.retirable || cache.verdict !== 'orphaned' || cache.blockers[0]?.code !== 'orphaned-files' || cache.roots[0].orphan.inventory.otherFileCount !== 0) process.exit(1);
const large = byId['ws-retire-orphan-large'];
const inventory = large.roots[0].orphan.inventory;
if (large.verdict !== 'orphaned' || inventory.paths.length !== 50 || inventory.otherPaths.length !== 50) process.exit(1);
const proof = large.roots[0].pathEvidence;
const bytes = require('node:fs').readFileSync(proof.file);
const crypto = require('node:crypto');
if (crypto.createHash('sha256').update(bytes).digest('hex') !== proof.sha256) process.exit(1);
const paths = bytes.toString('utf8').trim().split('\n').map(JSON.parse);
if (paths.length !== 8296 || new Set(paths).size !== 8296 || paths[0] !== '.git') process.exit(1);
if (large.pathSummary.counts.orphanFiles !== 8295 || large.pathSummary.pathCount !== 8296 || proof.counts.orphanFiles !== 8295 || !proof.truncated || proof.sample.length !== 50) process.exit(1);
if (JSON.stringify(large).length > 50000) process.exit(1);
if (inventory.entries.length !== 50 || !inventory.entries.some(entry => entry.path === '.git' && entry.type === 'file')) process.exit(1);
if (!inventory.otherPathsSampleTruncated || inventory.otherPathsSample.length !== 50) process.exit(1);
const branch = byId['ws-retire-orphan-branch'];
if (branch.retirable || branch.discard.possible || !branch.blockers.some(blocker => blocker.code === 'orphan-branch-checked-out')) process.exit(1);
const outside = byId['ws-retire-orphan-outside'];
if (outside.retirable || outside.discard.possible || !outside.blockers.some(blocker => blocker.code === 'orphan-outside-playbot-storage')) process.exit(1);
const corrupt = byId['ws-retire-unreadable'];
if (!corrupt.blockers.some(blocker => blocker.code === 'git-unreadable') || corrupt.roots[0].orphan !== null) process.exit(1);
const empty = byId['ws-retire-orphan-empty'];
if (!empty.retirable || empty.verdict !== 'retirable' || empty.roots[0].orphan.directoryPresent !== true || empty.roots[0].orphan.inventory.fileCount !== 0) process.exit(1);
if (branch.verdict !== 'blocked' || outside.verdict !== 'blocked') process.exit(1);
NODE
pass "fm-playbot-lanes: orphaned roots are classified apart from unreadable Git with an inventory"

printf 'arrived after inspection\n' > "$large_orphan/new-work.txt"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-orphan-large main ',"discardLocalChanges":{"authorization":"discard large orphan","allow":["orphaned-files"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a changed complete orphan inventory reached deletion"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('inventory changed')) process.exit(1);
NODE
no_delete_ipc "a changed complete inventory reached workspace:delete"
rm "$large_orphan/new-work.txt"
cleanup_list main > "$cleanup_out"
large_proof=$(OUT_FILE="$cleanup_out" node --no-warnings <<'NODE'
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
console.log(value.workspaces.find(workspace => workspace.workspace.id === 'ws-retire-orphan-large').roots[0].pathEvidence.file);
NODE
)
printf '"tampered"\n' >> "$large_proof"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-orphan-large main ',"discardLocalChanges":{"authorization":"discard large orphan","allow":["orphaned-files"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a modified complete inventory was allowed to reach deletion"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('inventory evidence was modified')) process.exit(1);
NODE
no_delete_ipc "a modified complete inventory reached workspace:delete"
cleanup_list main > "$cleanup_out"
cleanup_retire ws-retire-orphan-large main ',"discardLocalChanges":{"authorization":"discard large orphan","allow":["orphaned-files"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a large inventory could not retire after exact evidence was republished"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete || value.orphanCleanup[0].removedFileCount !== 8296) process.exit(1);
if (value.orphanCleanup[0].removedFiles.length !== 50) process.exit(1);
NODE
pass "fm-playbot-lanes: large orphan evidence is bounded, complete, and checked before deletion"

inventory_dir="$PLAYBOT_LANES_STATE_DIR/retirement-inventories"
files_proof() {
  cleanup_list main > "$cleanup_out"
  OUT_FILE="$cleanup_out" node --no-warnings <<'NODE'
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const proof = value.workspaces.find(workspace => workspace.workspace.id === 'ws-retire-orphan-files').roots[0].pathEvidence;
const bytes = fs.readFileSync(proof.file);
if (require('node:crypto').createHash('sha256').update(bytes).digest('hex') !== proof.sha256) process.exit(1);
console.log(`${proof.file} ${fs.statSync(proof.file).ino}`);
NODE
}
first_proof=$(files_proof) || fail "the orphan inventory was not published with a matching SHA-256"
reused_proof=$(files_proof) || fail "the republished orphan inventory did not match its SHA-256"
[ "$reused_proof" = "$first_proof" ] || fail "an unchanged verified inventory was rewritten instead of reused"
first_file=${first_proof% *}
node -e 'const fs = require("node:fs"); const bytes = fs.readFileSync(process.argv[1]); bytes[0] ^= 1; fs.writeFileSync(process.argv[1], bytes);' "$first_file"
repaired_proof=$(files_proof) || fail "a tampered unchanged inventory was reused without verification"
[ "${repaired_proof% *}" = "$first_file" ] && [ "$repaired_proof" != "$first_proof" ] \
  || fail "a tampered unchanged inventory was not rewritten in place"
printf 'more unaccounted work\n' > "$files_orphan/prototype-game/extra.txt"
changed_proof=$(files_proof) || fail "a changed orphan inventory was not published"
changed_file=${changed_proof% *}
[ "$changed_file" != "$first_file" ] || fail "a changed inventory reused the superseded file name"
[ ! -e "$first_file" ] || fail "a superseded unreferenced inventory was retained"
rm "$files_orphan/prototype-game/extra.txt"
restored_proof=$(files_proof) || fail "a restored orphan inventory was not republished"
[ "${restored_proof% *}" = "$first_file" ] && [ ! -e "$changed_file" ] \
  || fail "restoring the orphan did not republish its inventory and prune the superseded one"
audited_file=$(AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings -e '
const audit = require("node:fs").readFileSync(process.env.AUDIT_FILE, "utf8").trim().split("\n").map(JSON.parse).at(-1);
if (audit.workspace.id !== "ws-retire-orphan-large") process.exit(1);
console.log(audit.discard.roots[0].pathEvidence.file);
') || fail "the large orphan audit did not link its complete inventory"
audited_name=$(basename "$audited_file")
rm "$inventory_dir/${audited_name%%-*}.json"
stray_inventory="$inventory_dir/$(printf '0%.0s' $(seq 64))-$(printf '1%.0s' $(seq 64)).jsonl"
printf '"superseded"\n' > "$stray_inventory"
printf 'unmanaged\n' > "$inventory_dir/unmanaged.txt"
files_proof > /dev/null || fail "listing failed while pruning superseded inventories"
[ -f "$audited_file" ] || fail "an inventory linked from a retirement audit was pruned"
[ ! -e "$stray_inventory" ] || fail "an unreferenced superseded inventory was retained"
[ -f "$inventory_dir/unmanaged.txt" ] || fail "pruning removed a file outside the managed inventory names"
rm "$inventory_dir/unmanaged.txt"
pass "fm-playbot-lanes: complete inventories are verified before reuse, pruned when superseded, and kept while audited"

publish_shim="$FIXTURE_ROOT/pause-inventory-publication.cjs"
publish_ready="$FIXTURE_ROOT/inventory-publication-ready"
publish_go="$FIXTURE_ROOT/inventory-publication-go"
publish_one_out="$FIXTURE_ROOT/inventory-publication-one.json"
publish_two_out="$FIXTURE_ROOT/inventory-publication-two.json"
files_root_key=$(basename "$first_file")
files_root_key=${files_root_key%%-*}
cat > "$publish_shim" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const originalRenameSync = fs.renameSync;
const wait = new Int32Array(new SharedArrayBuffer(4));
let paused = false;
fs.renameSync = function pauseAfterInventoryPublication(from, to, ...rest) {
  const result = originalRenameSync.call(fs, from, to, ...rest);
  const name = path.basename(String(to));
  if (!paused && name.startsWith(`${process.env.FM_TEST_ROOT_KEY}-`) && name.endsWith('.jsonl')) {
    paused = true;
    fs.writeFileSync(process.env.FM_TEST_PUBLISH_READY, 'ready\n');
    const deadline = Date.now() + 8_000;
    while (!fs.existsSync(process.env.FM_TEST_PUBLISH_GO) && Date.now() < deadline) Atomics.wait(wait, 0, 0, 20);
  }
  return result;
};
NODE
rm -f "$publish_ready" "$publish_go"
printf 'published while paused\n' > "$files_orphan/prototype-game/paused.txt"
(
  FM_TEST_ROOT_KEY="$files_root_key" FM_TEST_PUBLISH_READY="$publish_ready" FM_TEST_PUBLISH_GO="$publish_go" \
    NODE_OPTIONS="--require=$publish_shim" cleanup_list main > "$publish_one_out"
) &
publish_one_pid=$!
for _ in $(seq 1 1000); do
  [ -f "$publish_ready" ] && break
  sleep 0.02
done
[ -f "$publish_ready" ] || fail "the first listing did not pause after publishing its changed inventory"
rm "$files_orphan/prototype-game/paused.txt"
( cleanup_list main > "$publish_two_out" ) &
publish_two_pid=$!
for _ in $(seq 1 150); do
  kill -0 "$publish_two_pid" 2>/dev/null || break
  sleep 0.02
done
[ ! -s "$publish_two_out" ] || fail "the concurrent listing completed while inventory publication was paused before its receipt"
touch "$publish_go"
wait "$publish_one_pid" || fail "the paused inventory listing failed"
wait "$publish_two_pid" || fail "the concurrent inventory listing failed"
RECEIPT="$inventory_dir/$files_root_key.json" OUT_ONE="$publish_one_out" OUT_TWO="$publish_two_out" node --no-warnings <<'NODE' \
  || fail "concurrent inventory publication left a receipt naming a pruned or mismatched inventory"
const fs = require('node:fs');
for (const file of [process.env.OUT_ONE, process.env.OUT_TWO]) {
  if (!JSON.parse(fs.readFileSync(file, 'utf8')).result?.structuredContent?.workspaces) process.exit(1);
}
const receipt = JSON.parse(fs.readFileSync(process.env.RECEIPT, 'utf8'));
const bytes = fs.readFileSync(receipt.file);
if (require('node:crypto').createHash('sha256').update(bytes).digest('hex') !== receipt.sha256) process.exit(1);
NODE
[ -f "$first_file" ] || fail "the listing that ran last did not keep the inventory its receipt names"
AUDITED_FILE="$audited_file" node --no-warnings <<'NODE' \
  || fail "a concurrent listing pruned the inventory retained by the retirement audit"
const fs = require('node:fs');
const crypto = require('node:crypto');
const file = process.env.AUDITED_FILE;
const expected = /^([0-9a-f]{64})-([0-9a-f]{64})\.jsonl$/.exec(require('node:path').basename(file));
if (!expected || crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex') !== expected[2]) process.exit(1);
NODE
rm -f "$publish_shim" "$publish_ready" "$publish_go" "$publish_one_out" "$publish_two_out"
pass "fm-playbot-lanes: concurrent listings cannot leave a receipt naming a pruned inventory"


rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
orphan_discard=',"discardLocalChanges":{"authorization":"discard it","allow":["orphaned-files"]}'
cleanup_retire ws-retire-orphan-files main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "orphaned files were discarded without an authorization"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('orphaned-files')) process.exit(1);
NODE
for refused in ws-retire-orphan-branch ws-retire-orphan-outside; do
  cleanup_retire "$refused" main "$orphan_discard" > "$cleanup_out"
  OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an authorization cleared an unsafe orphan: $refused"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('beyond what the discard authorization covers')) process.exit(1);
NODE
done
no_delete_ipc "an unauthorized or unsafe orphan reached workspace:delete"
[ -f "$files_orphan/prototype-game/notes.txt" ] || fail "a refused orphan retirement removed orphaned files"
[ -d "$outside_orphan" ] && [ -d "$branch_orphan" ] || fail "a refused orphan directory was removed"
pass "fm-playbot-lanes: orphan retirement refuses unauthorized files, branch collisions, and paths outside Playbot storage"

cleanup_retire ws-retire-missing main > "$cleanup_out"
OUT_FILE="$cleanup_out" MISSING="$missing_ws" node --no-warnings <<'NODE' || fail "a missing-directory orphan was not retired as registration cleanup"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
if (!value.verification.checks.gitRegistrationsGone.every(check => check.gone)) process.exit(1);
NODE
git -C "$FIXTURE_ROOT/worker" worktree list --porcelain | grep -F "$missing_ws" >/dev/null \
  && fail "the missing-directory orphan kept its Git registration"
cleanup_retire ws-retire-orphan-cache main "$orphan_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a cache-only orphan was not retired and removed"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete || value.orphanCleanup[0]?.removed !== true) process.exit(1);
NODE
[ ! -e "$cache_orphan" ] || fail "the cache-only orphan directory survived retirement"
cleanup_retire ws-retire-orphan-files main "$orphan_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings <<'NODE' \
  || fail "an authorized orphan discard did not remove and audit the exact orphaned files"
const fs = require('node:fs');
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-orphan-files' || audit.discard.authorization !== 'discard it') process.exit(1);
if (audit.orphanCleanup[0].removedFiles.join(',') !== '.git,prototype-game/.godot/cache.bin,prototype-game/notes.txt') process.exit(1);
if (audit.verifiedLandingCommits[0].evidence !== null || audit.verifiedLandingCommits[0].orphan !== true) process.exit(1);
NODE
[ ! -e "$files_orphan" ] || fail "the authorized orphan directory survived retirement"
pass "fm-playbot-lanes: orphaned roots retire as registration cleanup and remove only inventoried directories"

# Database row identity is the stored spelling, while filesystem identity uses
# the real directory. A symlinked parent models /home -> /var/home on Linux.
alias_storage="$FIXTURE_ROOT/orphan-storage-alias"
ln -s "$orphan_storage" "$alias_storage"
alias_orphan="$orphan_storage/orphan-alias"
make_orphan "$alias_orphan"
printf 'aliased orphan work\n' > "$alias_orphan/notes.txt"
add_retirement_workspace ws-retire-orphan-alias "$alias_storage/orphan-alias" retirement-orphan-alias
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" STORED_PATH="$alias_storage/orphan-alias" node --no-warnings <<'NODE' || fail "the orphan alias fixture did not exercise distinct stored and canonical paths"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const root = value.workspaces.find(workspace => workspace.workspace.id === 'ws-retire-orphan-alias').roots[0];
if (root.path === process.env.STORED_PATH || root.path !== fs.realpathSync.native(process.env.STORED_PATH)) process.exit(1);
if (!root.orphan || root.branch !== 'retirement-orphan-alias') process.exit(1);
NODE
cleanup_retire ws-retire-orphan-alias main "$orphan_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" STORED_PATH="$alias_storage/orphan-alias" CANONICAL_PATH="$alias_orphan" node --no-warnings <<'NODE' || fail "an unchanged orphan with an aliased stored path failed retirement"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete || !value.orphanCleanup[0]?.removed) process.exit(1);
if (value.baseline.database.workspaceRootRows[0].path !== process.env.STORED_PATH) process.exit(1);
if (value.baseline.directories[0].path !== process.env.CANONICAL_PATH) process.exit(1);
if (value.reconciliation.removed.workspaceRootRows[0].path !== process.env.STORED_PATH) process.exit(1);
NODE
[ ! -e "$alias_orphan" ] || fail "the unchanged aliased orphan directory survived retirement"
pass "fm-playbot-lanes: unchanged orphan rows with a symlinked parent pass the pre-action baseline"

# Mutate one stored column after topology discovery but during Git inspection.
# Even replacing the path with its canonical spelling must refuse: it is a
# real row change, although both spellings identify the same directory.
row_race_orphan="$orphan_storage/orphan-row-race"
make_orphan "$row_race_orphan"
printf 'preserve raced orphan\n' > "$row_race_orphan/notes.txt"
add_retirement_workspace ws-retire-orphan-row-race "$alias_storage/orphan-row-race" retirement-orphan-row-race
row_race_bin="$FIXTURE_ROOT/retirement-row-race-bin"
mkdir -p "$row_race_bin"
cat > "$row_race_bin/git" <<'SH'
#!/usr/bin/env bash
set -eu
if [ ! -e "$FM_TEST_ROW_RACE_MARKER" ] && [ "${1:-}" = "-C" ] \
  && [ "${2:-}" = "$FM_TEST_ROW_RACE_ROOT" ] && [ "${3:-}" = 'rev-parse' ] \
  && [ "${4:-}" = '--show-toplevel' ]; then
  : > "$FM_TEST_ROW_RACE_MARKER"
  node --no-warnings <<'NODE'
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(require('node:path').join(process.env.PLAYBOT_DESKTOP_DIR, 'playbot.db'));
const values = { path: process.env.FM_TEST_ROW_RACE_ROOT, branch: 'changed-branch', project_root_id: 'changed-root' };
const column = process.env.FM_TEST_ROW_RACE_COLUMN;
if (!Object.hasOwn(values, column)) throw new Error('invalid race column');
db.prepare(`UPDATE workspace_roots SET ${column} = ? WHERE workspace_id = ?`)
  .run(values[column], 'ws-retire-orphan-row-race');
db.close();
NODE
fi
exec "$FM_TEST_REAL_GIT" "$@"
SH
chmod 0700 "$row_race_bin/git"
for row_race_column in path branch project_root_id; do
  cleanup_list main > "$cleanup_out"
  rm -f "$FIXTURE_ROOT/retirement-row-race-marker"
  : > "$FIXTURE_ROOT/ipc-calls.jsonl"
  FM_TEST_REAL_GIT="$real_git" FM_TEST_ROW_RACE_ROOT="$row_race_orphan" \
    FM_TEST_ROW_RACE_MARKER="$FIXTURE_ROOT/retirement-row-race-marker" \
    FM_TEST_ROW_RACE_COLUMN="$row_race_column" PATH="$row_race_bin:$PATH" \
    cleanup_retire ws-retire-orphan-row-race main "$orphan_discard" > "$cleanup_out"
  [ -f "$FIXTURE_ROOT/retirement-row-race-marker" ] || fail "the $row_race_column race was not injected"
  OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a changed orphan root row passed the pre-action baseline"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('workspace root rows changed after the immediate safety inspection')) process.exit(1);
NODE
  no_delete_ipc "a $row_race_column row change reached workspace:delete"
  [ -f "$row_race_orphan/notes.txt" ] || fail "a changed orphan root row lost its directory"
  STORED_PATH="$alias_storage/orphan-row-race" node --no-warnings <<'NODE' || fail "could not restore the raced orphan row"
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(require('node:path').join(process.env.PLAYBOT_DESKTOP_DIR, 'playbot.db'));
if (!db.prepare('SELECT id FROM workspaces WHERE id = ?').get('ws-retire-orphan-row-race')) process.exit(1);
db.prepare('UPDATE workspace_roots SET project_root_id = ?, path = ?, branch = ? WHERE workspace_id = ?')
  .run('root-worker', process.env.STORED_PATH, 'retirement-orphan-row-race', 'ws-retire-orphan-row-race');
db.close();
NODE
done
pass "fm-playbot-lanes: changed orphan path, branch, and root id refuse before deletion"
cleanup_retire ws-retire-orphan-row-race main "$orphan_discard" > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "restoring the exact orphan row did not permit retirement"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
NODE
pass "fm-playbot-lanes: restoring the exact stored orphan row clears the baseline refusal"

# A missing directory Git still registers keeps its recorded HEAD reachable, and
# Playbot prunes every such registration when it deletes an orphan, so a
# detached unlanded HEAD blocks its own retirement and every orphan's.
detached_missing_ws="$FIXTURE_ROOT/worker/.worktrees/missing-detached"
git -C "$FIXTURE_ROOT/worker" worktree add --detach "$detached_missing_ws" origin/main >/dev/null \
  || fail "could not create the detached missing-directory worktree"
git -C "$detached_missing_ws" -c user.name="Firstmate tests" -c user.email="firstmate-tests@example.invalid" \
  commit --allow-empty -m "detached unlanded work" >/dev/null
detached_missing_commit=$(git -C "$detached_missing_ws" rev-parse HEAD)
rm -rf "$detached_missing_ws"
add_retirement_workspace ws-retire-missing-detached "$detached_missing_ws" retirement-missing-detached
bystander_ws="$FIXTURE_ROOT/worker/.worktrees/missing-bystander"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-missing-bystander "$bystander_ws" origin/main >/dev/null \
  || fail "could not create the bystander missing-directory worktree"
rm -rf "$bystander_ws"
add_retirement_workspace ws-retire-missing-bystander "$bystander_ws" retirement-missing-bystander
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" COMMIT="$detached_missing_commit" DETACHED="$detached_missing_ws" node --no-warnings <<'NODE' || fail "a missing worktree's detached unlanded HEAD was not preserved as blocking evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const byId = Object.fromEntries(value.workspaces.map(workspace => [workspace.workspace.id, workspace]));
const detached = byId['ws-retire-missing-detached'];
const blocker = detached.blockers.find(candidate => candidate.code === 'unlanded-commits');
if (detached.retirable || detached.blockers.length !== 1 || !detached.discard.possible) process.exit(1);
if (blocker?.commits.map(entry => entry.commit).join(',') !== process.env.COMMIT) process.exit(1);
if (detached.discard.unlandedCommits.join(',') !== process.env.COMMIT) process.exit(1);
const recorded = detached.roots[0].orphan.recordedHead;
if (recorded?.commit !== process.env.COMMIT || recorded.detached !== true || recorded.branch !== null) process.exit(1);
const bystander = byId['ws-retire-missing-bystander'];
const prune = bystander.blockers.find(candidate => candidate.code === 'prune-would-drop-unlanded-head');
if (bystander.retirable || !bystander.discard.possible || bystander.blockers.length !== 1) process.exit(1);
if (prune?.discardable !== true || prune.commits.map(entry => entry.commit).join(',') !== process.env.COMMIT) process.exit(1);
if (bystander.discard.unlandedCommits.join(',') !== process.env.COMMIT) process.exit(1);
if (prune?.worktrees.map(entry => `${entry.path} ${entry.head}`).join(',') !== `${require('node:fs').realpathSync(require('node:path').dirname(process.env.DETACHED))}/missing-detached ${process.env.COMMIT}`) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-missing-detached main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a missing worktree's unlanded recorded HEAD was retired without authorization"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('unlanded-commits') || !value.error.message.includes('recorded HEAD')) process.exit(1);
NODE
cleanup_retire ws-retire-missing-detached main ',"discardLocalChanges":{"authorization":"discard it","allow":["orphaned-files"]}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an authorization that does not name the unlanded commit cleared a missing worktree's recorded HEAD"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('beyond what the discard authorization covers') || !value.error.message.includes('unlanded-commits')) process.exit(1);
NODE
cleanup_retire ws-retire-missing-bystander main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an orphan retirement would have pruned another worktree's unlanded HEAD"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('prune-would-drop-unlanded-head')) process.exit(1);
NODE
no_delete_ipc "a missing worktree holding unlanded work reached workspace:delete"
git -C "$FIXTURE_ROOT/worker" worktree list --porcelain | grep -F "$detached_missing_ws" >/dev/null \
  || fail "a refused retirement dropped the missing worktree registration holding unlanded work"
[ "$(git -C "$FIXTURE_ROOT/worker" cat-file -t "$detached_missing_commit")" = commit ] \
  || fail "the missing worktree's unlanded commit is no longer present"
cleanup_retire ws-retire-missing-detached main ",\"discardLocalChanges\":{\"authorization\":\"discard it\",\"allow\":[\"unlanded-commits\"],\"commits\":[\"$detached_missing_commit\"]}" > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" COMMIT="$detached_missing_commit" node --no-warnings <<'NODE' \
  || fail "an authorization naming a missing worktree's unlanded commit did not retire and audit it"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-missing-detached') process.exit(1);
if (audit.discard.roots[0].unlandedCommits.map(entry => entry.commit).join(',') !== process.env.COMMIT) process.exit(1);
NODE
cleanup_retire ws-retire-missing-bystander main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an orphan was not retirable once the unlanded registration was retired"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
NODE
pass "fm-playbot-lanes: a missing worktree's unproven recorded HEAD blocks until an authorization names its commits"

# Two missing detached registrations each hold unlanded work, and retiring
# either lets Playbot prune both, so one authorization must name every commit.
make_missing_detached() {  # <path> <subject>
  git -C "$FIXTURE_ROOT/worker" worktree add --detach "$1" origin/main >/dev/null \
    || fail "could not create the detached missing-directory worktree $1"
  git -C "$1" -c user.name="Firstmate tests" -c user.email="firstmate-tests@example.invalid" \
    commit --allow-empty -m "$2" >/dev/null
  git -C "$1" rev-parse HEAD
  rm -rf "$1"
}
pair_a_ws="$FIXTURE_ROOT/worker/.worktrees/missing-pair-a"
pair_b_ws="$FIXTURE_ROOT/worker/.worktrees/missing-pair-b"
pair_a_commit=$(make_missing_detached "$pair_a_ws" "pair a unlanded work")
pair_b_commit=$(make_missing_detached "$pair_b_ws" "pair b unlanded work")
add_retirement_workspace ws-retire-pair-a "$pair_a_ws" retirement-pair-a
add_retirement_workspace ws-retire-pair-b "$pair_b_ws" retirement-pair-b
cleanup_list main > "$cleanup_out"
OUT_FILE="$cleanup_out" A="$pair_a_commit" B="$pair_b_commit" node --no-warnings <<'NODE' || fail "paired missing detached registrations did not each name the other's prunable commits"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const byId = Object.fromEntries(value.workspaces.map(workspace => [workspace.workspace.id, workspace]));
for (const [id, own, other] of [['ws-retire-pair-a', process.env.A, process.env.B], ['ws-retire-pair-b', process.env.B, process.env.A]]) {
  const workspace = byId[id];
  if (workspace.retirable || !workspace.discard.possible) process.exit(1);
  if (workspace.blockers.map(blocker => blocker.code).sort().join(',') !== 'prune-would-drop-unlanded-head,unlanded-commits') process.exit(1);
  const unlanded = workspace.blockers.find(blocker => blocker.code === 'unlanded-commits');
  const prune = workspace.blockers.find(blocker => blocker.code === 'prune-would-drop-unlanded-head');
  if (unlanded.commits.map(entry => entry.commit).join(',') !== own) process.exit(1);
  if (prune.commits.map(entry => entry.commit).join(',') !== other) process.exit(1);
  if (workspace.discard.unlandedCommits.slice().sort().join(',') !== [own, other].sort().join(',')) process.exit(1);
  if (workspace.roots[0].prunableRegistrations[0]?.commits[0]?.commit !== other) process.exit(1);
}
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
pair_allow='"allow":["unlanded-commits","prune-would-drop-unlanded-head"]'
for attempt in \
  "ws-retire-pair-a|$pair_allow,\"commits\":[\"$pair_a_commit\"]" \
  "ws-retire-pair-a|$pair_allow,\"commits\":[\"$pair_b_commit\"]" \
  "ws-retire-pair-a|\"allow\":[\"unlanded-commits\"],\"commits\":[\"$pair_a_commit\",\"$pair_b_commit\"]" \
  "ws-retire-pair-b|$pair_allow,\"commits\":[\"$pair_b_commit\"]" \
  "ws-retire-pair-b|$pair_allow,\"commits\":[\"$pair_a_commit\"]"; do
  cleanup_retire "${attempt%%|*}" main ",\"discardLocalChanges\":{\"authorization\":\"discard it\",${attempt#*|}}" > "$cleanup_out"
  OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an authorization missing a prunable commit retired a paired registration: $attempt"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('beyond what the discard authorization covers')) process.exit(1);
NODE
done
no_delete_ipc "an authorization missing a prunable commit reached workspace:delete"
for registered in "$pair_a_ws" "$pair_b_ws"; do
  git -C "$FIXTURE_ROOT/worker" worktree list --porcelain | grep -F "$registered" >/dev/null \
    || fail "a refused retirement dropped the paired registration $registered"
done
cleanup_retire ws-retire-pair-a main ",\"discardLocalChanges\":{\"authorization\":\"discard both\",$pair_allow,\"commits\":[\"$pair_a_commit\",\"$pair_b_commit\"]}" > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" A="$pair_a_commit" B="$pair_b_commit" node --no-warnings <<'NODE' \
  || fail "an authorization naming every prunable commit did not retire and audit the paired registration"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-retire-pair-a' || audit.discard.authorization !== 'discard both') process.exit(1);
if (audit.discard.commits.slice().sort().join(',') !== [process.env.A, process.env.B].sort().join(',')) process.exit(1);
const root = audit.discard.roots[0];
if (root.unlandedCommits.map(entry => entry.commit).join(',') !== process.env.A) process.exit(1);
if (root.prunedRegistrations.flatMap(entry => entry.commits.map(commit => commit.commit)).join(',') !== process.env.B) process.exit(1);
NODE
cleanup_retire ws-retire-pair-b main > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "the second paired registration retired without naming its own unlanded commit"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('unlanded-commits')) process.exit(1);
NODE
cleanup_retire ws-retire-pair-b main ",\"discardLocalChanges\":{\"authorization\":\"discard both\",\"allow\":[\"unlanded-commits\"],\"commits\":[\"$pair_b_commit\"]}" > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "the second paired workspace did not retire with an authorization naming its commit"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
NODE
pass "fm-playbot-lanes: paired missing detached registrations retire only when one authorization names every prunable commit"

# A local-only project lands by advancing its local landing branch without
# pushing, so its main clone's branch is landing evidence only for that posture.
git -C "$FIXTURE_ROOT/worker" branch retirement-local-landing origin/main >/dev/null
git -C "$FIXTURE_ROOT/worker" push --quiet origin retirement-local-landing >/dev/null 2>&1 \
  || fail "could not publish the lagging remote landing branch"
local_ws="$FIXTURE_ROOT/worker/.worktrees/local-landed"
git -C "$FIXTURE_ROOT/worker" worktree add -b retirement-local-work "$local_ws" retirement-local-landing >/dev/null \
  || fail "could not create the local-landing worktree"
git -C "$local_ws" config user.name "Firstmate tests"
git -C "$local_ws" config user.email "firstmate-tests@example.invalid"
git -C "$local_ws" commit --allow-empty -m "locally landed work" >/dev/null
local_commit=$(git -C "$local_ws" rev-parse HEAD)
git -C "$FIXTURE_ROOT/worker" branch -f retirement-local-landing "$local_commit" >/dev/null
add_retirement_workspace ws-retire-local-landed "$local_ws" retirement-local-work
for registry in none remote-proj not-registered; do
  extra=""
  [ "$registry" = none ] || extra=",\"registryProject\":\"$registry\""
  cleanup_list retirement-local-landing "$extra" > "$cleanup_out"
  OUT_FILE="$cleanup_out" COMMIT="$local_commit" node --no-warnings <<'NODE' || fail "local landing evidence was used without a local-only registry posture ($registry)"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (value.landingEvidence.kind !== 'remote') process.exit(1);
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-local-landed');
const blocker = workspace.blockers.find(candidate => candidate.code === 'unlanded-commits');
if (workspace.retirable || blocker?.commits[0].commit !== process.env.COMMIT) process.exit(1);
NODE
done
cleanup_list retirement-local-landing ',"registryProject":"../frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a malformed registry project name was accepted"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('registryProject')) process.exit(1);
NODE
cleanup_list retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "an unrelated local-only registry posture was accepted as landing evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('registered main clone is not a root')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
cleanup_retire ws-retire-local-landed retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "retirement accepted local-only evidence from an unrelated registered clone"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('registered main clone is not a root')) process.exit(1);
NODE
no_delete_ipc "a mismatched registry project reached workspace:delete"
set_playbot_root() {
  FIXTURE_ROOT="$FIXTURE_ROOT" PLAYBOT_ROOT="$1" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('UPDATE repositories SET path = ? WHERE id = ?').run(process.env.PLAYBOT_ROOT, 'repo-project-worker');
db.close();
NODE
}
mkdir -p "$retire_home/projects/frog"
git init --initial-branch=main "$retire_home" >/dev/null || fail "could not initialize the controller home repository"
set_playbot_root "$retire_home/data"
cleanup_list retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a plain registered clone directory inherited the controller repository as landing identity"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('registered main clone is not a root')) process.exit(1);
NODE
rm -rf "$retire_home/.git"
rmdir "$retire_home/projects/frog"
set_playbot_root "$FIXTURE_ROOT/worker"
pass "fm-playbot-lanes: local landing rejects a registered clone that is not its own worktree top level"
printf '%s\n' "- external [local-only] - Godot subdirectory at $FIXTURE_ROOT/worker (added 2026-09-28)" >> "$retire_home/data/projects.md"
set_playbot_root "$FIXTURE_ROOT/worker/prototype-game"
cleanup_list retirement-local-landing ',"registryProject":"external"' > "$cleanup_out"
OUT_FILE="$cleanup_out" MAIN="$FIXTURE_ROOT/worker" node --no-warnings <<'NODE' || fail "an external registered clone path failed nested-root retirement inspection"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (value.error || value.result.structuredContent.landingEvidence.registry.path !== process.env.MAIN) process.exit(1);
NODE
rpc '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_retirable_workspaces","arguments":{"project":"prototype-game","landingBranch":"main"}}}' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "duplicate project names stopped refusing"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('Ambiguous')) process.exit(1);
NODE
ln -s "$FIXTURE_ROOT/worker" "$retire_home/projects/frog"
set_playbot_root "$FIXTURE_ROOT/worker/prototype-game"
cleanup_list retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" COMMIT="$local_commit" node --no-warnings <<'NODE' || fail "a Playbot root inside the registered main clone did not use local landing evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (value.error || value.result?.structuredContent?.landingEvidence.kind !== 'local-branch') process.exit(1);
const workspace = value.result.structuredContent.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-local-landed');
if (workspace.roots[0].landing?.commit !== process.env.COMMIT) process.exit(1);
NODE
set_playbot_root "$FIXTURE_ROOT/controller"
cleanup_list retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a Playbot root in another repository used local landing evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('registered main clone is not a root')) process.exit(1);
NODE
set_playbot_root "$local_ws/prototype-game"
cleanup_list retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "a Playbot root in another worktree used local landing evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8'));
if (!value.error?.message.includes('registered main clone is not a root')) process.exit(1);
NODE
set_playbot_root "$FIXTURE_ROOT/worker"
pass "fm-playbot-lanes: local landing accepts a subdirectory root but rejects another repository or worktree"
cleanup_list retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" COMMIT="$local_commit" MAIN="$FIXTURE_ROOT/worker" node --no-warnings <<'NODE' || fail "a local-only registry project did not use its main clone's local landing branch"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (value.landingEvidence.kind !== 'local-branch' || value.landingEvidence.registry.mode !== 'local-only') process.exit(1);
const workspace = value.workspaces.find(candidate => candidate.workspace.id === 'ws-retire-local-landed');
if (!workspace.retirable) process.exit(1);
const landing = workspace.roots[0].landing;
if (landing.evidence !== 'local-branch' || landing.localRef !== 'refs/heads/retirement-local-landing' || landing.commit !== process.env.COMMIT) process.exit(1);
if (landing.remote !== null || landing.mainClone !== require('node:fs').realpathSync(process.env.MAIN)) process.exit(1);
NODE
cleanup_retire ws-retire-local-landed retirement-local-landing ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" COMMIT="$local_commit" node --no-warnings <<'NODE' \
  || fail "a locally landed workspace did not retire with local landing evidence in its audit"
const fs = require('node:fs');
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
const landing = audit.verifiedLandingCommits[0];
if (landing.evidence !== 'local-branch' || landing.commit !== process.env.COMMIT || landing.registry.project !== 'frog') process.exit(1);
NODE
pass "fm-playbot-lanes: a local-only registry posture accepts the main clone's local landing branch as landing evidence"

# ---------------------------------------------------------------------------
# Squash-merged landing: a project that squash-merges feat/fix PRs never makes
# the workspace's commits ancestors of its landing branch, so a merged PR into
# that branch whose final head is the workspace HEAD is the landing evidence.
# The fixture names the worker remote as a GitHub URL that Git rewrites to the
# local bare remote, and a gh-axi stub serves GitHub's raw commit->pulls answer
# through the tool's own jq filter.
# ---------------------------------------------------------------------------
squash_bin="$FIXTURE_ROOT/squash-bin"
squash_pulls="$FIXTURE_ROOT/squash-pulls"
mkdir -p "$squash_bin" "$squash_pulls"
cat > "$squash_bin/gh-axi" <<'SH'
#!/usr/bin/env bash
# Fixture gh-axi: api repos/<repo>/commits/<sha>/pulls --jq <filter>.
[ "$1" = api ] || exit 9
commit=$(printf '%s\n' "$2" | sed -n 's#^repos/[^/]*/[^/]*/commits/\([0-9a-f]*\)/pulls.*#\1#p')
printf '%s\n' "$2" >> "$SQUASH_PULLS/calls"
file="$SQUASH_PULLS/$commit.json"
if [ -f "$SQUASH_PULLS/$commit.fail" ]; then printf 'Error: Validation error\ncode: VALIDATION_ERROR\n'; exit 2; fi
[ -f "$file" ] || file=/dev/null
body=$( { cat "$file"; [ -s "$file" ] || printf '[]'; } | jq -r "$4") || exit 3
printf 'api_response:\n  body: %s\n  truncated: false\n' "$body"
SH
chmod +x "$squash_bin/gh-axi"
squash_pull() {
  # squash_pull <workspace-commit> <number> <merged:true|false> <base> <pr-head> [base-repo]
  jq -cn --arg n "$2" --arg merged "$3" --arg base "$4" --arg head "$5" --arg repo "${6:-fixture-org/frogpile}" \
    '[{number:($n|tonumber), html_url:("https://github.com/fixture-org/frogpile/pull/"+$n), state:"closed",
       merged_at:(if $merged=="true" then "2026-12-14T03:53:31Z" else null end),
       base:{ref:$base, repo:{full_name:$repo}}, head:{sha:$head, ref:"fix/squash"}}]' > "$squash_pulls/$1.json"
}
squash_list() {
  SQUASH_PULLS="$squash_pulls" PATH="$squash_bin:$PATH" cleanup_list "$@"
}
worker_origin_url=$(git -C "$FIXTURE_ROOT/worker" config --get remote.origin.url)
git -C "$FIXTURE_ROOT/worker" config remote.origin.url https://github.com/fixture-org/frogpile.git
git -C "$FIXTURE_ROOT/worker" config "url.$worker_origin_url.insteadOf" https://github.com/fixture-org/frogpile.git
git -C "$FIXTURE_ROOT/worker" branch retirement-squash-landing origin/main >/dev/null
git -C "$FIXTURE_ROOT/worker" push --quiet origin retirement-squash-landing >/dev/null 2>&1 \
  || fail "could not publish the squash landing branch"
squash_workspace() {
  # squash_workspace <id> <commit-count>; prints the HEAD commit and the first commit.
  local ws="$FIXTURE_ROOT/worker/.worktrees/$1" i
  git -C "$FIXTURE_ROOT/worker" worktree add --quiet -b "fix/$1" "$ws" retirement-squash-landing >/dev/null \
    || fail "could not create squash worktree $1"
  git -C "$ws" config user.name "Firstmate tests"
  git -C "$ws" config user.email "firstmate-tests@example.invalid"
  for i in $(seq 1 "$2"); do git -C "$ws" commit --allow-empty -m "$1 work $i" >/dev/null; done
  add_retirement_workspace "$1" "$ws" "fix/$1"
  printf '%s %s\n' "$(git -C "$ws" rev-parse HEAD)" "$(git -C "$ws" rev-parse HEAD~$(($2 - 1)))"
}
read -r squash_head_commit _ < <(squash_workspace ws-squash-head 2)
read -r squash_later_commit squash_later_first < <(squash_workspace ws-squash-later 2)
read -r squash_open_commit _ < <(squash_workspace ws-squash-open 1)
squash_workspace ws-squash-none 1 >/dev/null
read -r squash_base_commit _ < <(squash_workspace ws-squash-other-base 1)
read -r squash_repo_commit _ < <(squash_workspace ws-squash-other-repo 1)
read -r squash_fail_commit _ < <(squash_workspace ws-squash-lookup-fails 1)
squash_pull "$squash_head_commit" 365 true retirement-squash-landing "$squash_head_commit"
# GitHub lists the earlier PR for HEAD; its merged head is the first commit, so the later one is unlanded.
squash_pull "$squash_later_commit" 366 true retirement-squash-landing "$squash_later_first"
squash_pull "$squash_open_commit" 367 false retirement-squash-landing "$squash_open_commit"
squash_pull "$squash_base_commit" 368 true main "$squash_base_commit"
squash_pull "$squash_repo_commit" 369 true retirement-squash-landing "$squash_repo_commit" someone-else/frogpile
touch "$squash_pulls/$squash_fail_commit.fail"
squash_list retirement-squash-landing > "$cleanup_out"
OUT_FILE="$cleanup_out" HEAD_COMMIT="$squash_head_commit" LATER="$squash_later_commit" node --no-warnings <<'NODE' \
  || fail "merged-PR landing evidence did not separate a squash-merged head from unlanded commits"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const byId = Object.fromEntries(value.workspaces.map(workspace => [workspace.workspace.id, workspace]));
const landed = byId['ws-squash-head'];
const evidence = landed.roots[0].pullRequestLanding;
if (!landed.retirable || landed.blockers.length !== 0) process.exit(1);
if (evidence?.landed !== true || evidence.evidence !== 'merged-pull-request' || evidence.repository !== 'fixture-org/frogpile') process.exit(1);
if (evidence.pullRequest.number !== 365 || evidence.pullRequest.head !== process.env.HEAD_COMMIT || evidence.pullRequest.relation !== 'head') process.exit(1);
// Ancestry facts stay truthful: the commits are still ahead of the branch tip.
if (landed.roots[0].commitsAhead.length !== 2) process.exit(1);
const expectBlocked = {
  'ws-squash-later': 'do not end at or locally contain HEAD',
  'ws-squash-open': 'no merged pull request',
  'ws-squash-none': 'no merged pull request',
  'ws-squash-other-base': 'no merged pull request',
  'ws-squash-other-repo': 'no merged pull request',
  'ws-squash-lookup-fails': 'Validation error',
};
for (const [id, reason] of Object.entries(expectBlocked)) {
  const workspace = byId[id];
  const blocker = workspace.blockers.find(candidate => candidate.code === 'unlanded-commits');
  if (workspace.retirable || !blocker || !blocker.message.includes(reason)) {
    console.error(id, JSON.stringify(workspace.blockers));
    process.exit(1);
  }
  if (workspace.roots[0].pullRequestLanding?.landed !== false) process.exit(1);
}
const later = byId['ws-squash-later'].blockers.find(candidate => candidate.code === 'unlanded-commits');
if (!later.commits.some(entry => entry.commit === process.env.LATER)) process.exit(1);
NODE
pass "fm-playbot-lanes: a merged PR ending at the workspace HEAD lands squash-merged commits; later, unmerged, unrelated, and unreadable PR evidence still blocks"

# A local-only registry posture reads its main clone's local branch, which lags
# origin when the project lands through PRs; origin's branch then shows the
# landing, and a merged PR does too.
git -C "$FIXTURE_ROOT/worker" branch retirement-squash-stale origin/main >/dev/null
git -C "$FIXTURE_ROOT/worker" push --quiet origin retirement-squash-stale >/dev/null 2>&1 \
  || fail "could not publish the stale-local landing branch"
stale_ws="$FIXTURE_ROOT/worker/.worktrees/ws-squash-origin"
git -C "$FIXTURE_ROOT/worker" worktree add --quiet -b fix/ws-squash-origin "$stale_ws" retirement-squash-stale >/dev/null \
  || fail "could not create the origin-landed worktree"
git -C "$stale_ws" config user.name "Firstmate tests"
git -C "$stale_ws" config user.email "firstmate-tests@example.invalid"
git -C "$stale_ws" commit --allow-empty -m "landed on origin only" >/dev/null
stale_commit=$(git -C "$stale_ws" rev-parse HEAD)
git -C "$stale_ws" push --quiet origin "HEAD:retirement-squash-stale" >/dev/null 2>&1 \
  || fail "could not advance origin's landing branch"
add_retirement_workspace ws-squash-origin "$stale_ws" fix/ws-squash-origin
local_pr_ws="$FIXTURE_ROOT/worker/.worktrees/ws-squash-local-pr"
git -C "$FIXTURE_ROOT/worker" worktree add --quiet -b fix/ws-squash-local-pr "$local_pr_ws" origin/main >/dev/null \
  || fail "could not create the local-only squash worktree"
git -C "$local_pr_ws" config user.name "Firstmate tests"
git -C "$local_pr_ws" config user.email "firstmate-tests@example.invalid"
git -C "$local_pr_ws" commit --allow-empty -m "squash merged under local-only" >/dev/null
local_pr_commit=$(git -C "$local_pr_ws" rev-parse HEAD)
add_retirement_workspace ws-squash-local-pr "$local_pr_ws" fix/ws-squash-local-pr
squash_pull "$local_pr_commit" 370 true retirement-squash-stale "$local_pr_commit"
squash_list retirement-squash-stale ',"registryProject":"frog"' > "$cleanup_out"
OUT_FILE="$cleanup_out" STALE="$stale_commit" node --no-warnings <<'NODE' \
  || fail "a local-only project's stale local branch hid origin or merged-PR landing evidence"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (value.landingEvidence.kind !== 'local-branch') process.exit(1);
const byId = Object.fromEntries(value.workspaces.map(workspace => [workspace.workspace.id, workspace]));
const origin = byId['ws-squash-origin'];
if (!origin.retirable || origin.roots[0].pullRequestLanding?.evidence !== 'remote-branch' || origin.roots[0].pullRequestLanding.commit !== process.env.STALE) process.exit(1);
const pr = byId['ws-squash-local-pr'];
if (!pr.retirable || pr.roots[0].pullRequestLanding?.pullRequest?.number !== 370) process.exit(1);
NODE
pass "fm-playbot-lanes: a local-only project's stale local branch yields to origin's branch and merged-PR evidence"

# A workspace whose HEAD is not ahead of the landing branch never asks GitHub.
calls_before=$(wc -l < "$squash_pulls/calls")
squash_list retirement-squash-stale ',"workspace":"ws-squash-origin"' > "$cleanup_out"
calls_after=$(wc -l < "$squash_pulls/calls")
OUT_FILE="$cleanup_out" node --no-warnings <<'NODE' || fail "the remote-evidence check of a landed workspace failed"
const value = JSON.parse(require('node:fs').readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
const root = value.workspaces[0].roots[0];
if (!value.workspaces[0].retirable || root.commitsAhead.length !== 0 || root.pullRequestLanding !== null) process.exit(1);
NODE
[ "$calls_before" = "$calls_after" ] || fail "a workspace without unlanded commits queried GitHub"
pass "fm-playbot-lanes: merged-PR lookup runs only for commits ahead of the landing branch"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
SQUASH_PULLS="$squash_pulls" PATH="$squash_bin:$PATH" cleanup_retire ws-squash-head retirement-squash-landing > "$cleanup_out"
OUT_FILE="$cleanup_out" AUDIT_FILE="$PLAYBOT_LANES_STATE_DIR/workspace-retirements.jsonl" node --no-warnings <<'NODE' \
  || fail "a squash-merged workspace did not retire with its merged PR in the audit"
const fs = require('node:fs');
const value = JSON.parse(fs.readFileSync(process.env.OUT_FILE, 'utf8')).result.structuredContent;
if (!value.deleted || !value.postActionComplete) process.exit(1);
const audit = fs.readFileSync(process.env.AUDIT_FILE, 'utf8').trim().split('\n').map(JSON.parse).at(-1);
if (audit.workspace.id !== 'ws-squash-head') process.exit(1);
if (audit.verifiedLandingCommits[0].landedThrough?.pullRequest?.number !== 365) process.exit(1);
NODE
pass "fm-playbot-lanes: retirement audit records the merged PR that landed a squash-merged workspace"
git -C "$FIXTURE_ROOT/worker" config --unset "url.$worker_origin_url.insteadOf"
git -C "$FIXTURE_ROOT/worker" config remote.origin.url "$worker_origin_url"
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "could not remove the squash fixture workspaces"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare("DELETE FROM workspace_roots WHERE workspace_id LIKE 'ws-squash-%'").run();
db.prepare("DELETE FROM workspaces WHERE id LIKE 'ws-squash-%'").run();
db.close();
NODE
for squash_ws in "$FIXTURE_ROOT"/worker/.worktrees/ws-squash-*; do
  [ -d "$squash_ws" ] && git -C "$FIXTURE_ROOT/worker" worktree remove --force "$squash_ws" >/dev/null
done

# The envelope below was captured from a fresh Playbot 0.117.0 chat. Its ids
# and workspace path are sanitized in the fixture; the server overlays live
# fixture state so each tool still exercises its public interface and IPC path.
printf '0.117.0\n' > "$FIXTURE_ROOT/app-version"
printf 'on\n' > "$FIXTURE_ROOT/snapshot-envelope"
FIXTURE_ROOT="$FIXTURE_ROOT" PLAYBOT_0117_SNAPSHOT_FIXTURE="$PLAYBOT_0117_SNAPSHOT_FIXTURE" node --no-warnings <<'NODE' || fail "could not seed the 0.117.0 snapshot fixture"
const fs = require('node:fs');
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const envelope = JSON.parse(fs.readFileSync(process.env.PLAYBOT_0117_SNAPSHOT_FIXTURE, 'utf8'));
const file = path.join(process.env.FIXTURE_ROOT, 'snapshots.json');
const snapshots = JSON.parse(fs.readFileSync(file, 'utf8'));
const threadId = 'chat-0117-probe';
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const now = '2026-09-24T07:00:00.000Z';
db.prepare(`INSERT INTO workspace_threads (
  id, workspace_id, title, position, is_active, session_id, approval_mode,
  plan_mode, ephemeral, draft_input, pending_queue_json, agent_status,
  has_unread, last_user_activity_at, created_at, updated_at, archived
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`).run(
  threadId, 'ws-worker', '0.117 snapshot probe', 0, 0, 'session-0117', 'full-access',
  0, 0, '', JSON.stringify({ messages: [{ id: 'msg-117', text: 'Earlier steer', state: { type: 'pending' } }] }),
  'pending_input', 0, now, now, now, 0,
);
db.close();
snapshots[threadId] = {
  ...envelope.state,
  threadId,
  agentStatus: 'pending_input',
  phase: { kind: 'prompting', turnId: 'turn-117' },
  userInputRequests: [{
    id: 117,
    method: 'item/tool/requestUserInput',
    params: {
      threadId: 'worker-alt-session', turnId: 'turn-117', itemId: 'call-117',
      questions: [{ id: 'choice', header: 'Choice', question: 'Proceed?', options: [{ label: 'Proceed' }] }],
    },
  }],
  pendingMessages: [{ id: 'msg-117', text: 'Earlier steer' }],
};
fs.writeFileSync(file, `${JSON.stringify(snapshots, null, 2)}\n`);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "get_thread_card could not read the captured 0.117.0 envelope"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.playbot.version !== '0.117.0' || value.parked !== true
    || value.status !== 'pending_input' || value.cards?.[0]?.requestId !== 117
    || value.queue.queued?.[0]?.id !== 'msg-117'
    || value.playbot.verifiedVersions !== '0.95.x and 0.117.0') {
  console.error(process.env.OUT);
  process.exit(1);
}
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_queued_messages\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "list_queued_messages could not read the captured 0.117.0 envelope"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.queued?.[0]?.id !== 'msg-117' || value.sending?.length !== 0) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\",\"message\":\"0.117 send\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "send_message could not read the 0.117.0 delivery envelope"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.delivery?.state !== 'queued' || !value.delivery.messageId || value.delivery.queuedTotal !== 2) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"project\":$worker_json,\"thread\":\"chat-0117-probe\",\"message\":\"0.117 dispatch\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "dispatch could not read the 0.117.0 delivery envelope"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.delivery?.state !== 'queued' || value.delivery.queuedTotal !== 3) process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"drop_queued_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\",\"messageId\":\"msg-117\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "drop_queued_message could not read the 0.117.0 post-action envelope"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.outcome !== 'recalled' || value.queueAfter?.queued?.length !== 2
    || value.playbot.verifiedVersions !== '0.95.x') process.exit(1);
NODE
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"answer_thread_card\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\",\"requestId\":117,\"answers\":{\"choice\":\"Proceed\"}}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "answer_thread_card could not read the 0.117.0 post-action envelope"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.answered !== true || value.statusAfter !== 'working' || value.cardsRemaining?.length !== 0) process.exit(1);
NODE
printf 'pendingMessages\n' > "$FIXTURE_ROOT/snapshot-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"list_queued_messages\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the 0.117.0 envelope hid a genuinely missing queue field"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('without pendingMessages')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/snapshot-drop-key"
printf 'pendingMessages:null\n' > "$FIXTURE_ROOT/send-drop-key"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"send_message\",\"arguments\":{\"project\":$worker_json,\"thread\":\"chat-0117-probe\",\"message\":\"0.117 unreadable send\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "the 0.117.0 envelope hid an unreadable send verdict"
const value = JSON.parse(process.env.OUT);
if (!value.error?.message.includes('without pendingMessages')
    || !value.error.message.includes('re-verify the snapshot shape')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/send-drop-key" "$FIXTURE_ROOT/snapshot-envelope" "$FIXTURE_ROOT/app-version"
pass "fm-playbot-lanes: captured Playbot 0.117.0 envelope supports card, queue, recall, answer, send, and dispatch while missing fields fail closed"

# ---------------------------------------------------------------------------
# Engine dispatch into a new workspace is refused before Playbot creates any
# workspace or chat, since a fresh workspace cannot have a connected session.
printf '0.117.0' > "$FIXTURE_ROOT/app-version"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"branch\":\"fm-engine-unconfirmed\"},\"landingBranch\":\"main\",\"title\":\"Engine readiness refusal\",\"message\":\"Validate Godot\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "new-workspace engine dispatch was not refused before creation: $out"
const value = JSON.parse(process.env.OUT);
if (!value.error || !/cannot target newWorkspace/.test(value.error.message)) process.exit(1);
NODE
[ ! -e "$FIXTURE_ROOT/ipc-calls.jsonl" ] || fail "new-workspace engine dispatch contacted Playbot before refusing"
printf '0.95.0' > "$FIXTURE_ROOT/app-version"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
pass "fm-playbot-lanes: new-workspace engine dispatch refuses before creating anything"

# The engine snapshot IPC contract is classified by capability, never by an
# app-version allowlist: a version this tool has never seen is admitted when the
# channel returns the contract it reads, so a Playbot upgrade cannot strand
# engine-dependent lanes until someone extends a list. A channel Playbot no
# longer registers is what still refuses, and it is named rather than guessed at.
printf '0.129.0' > "$FIXTURE_ROOT/app-version"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_engine_readiness\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "0.129.0 engine readiness did not use the verified read path"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.app.version !== '0.129.0' || value.app.verifiedVersions !== '0.117.0, 0.124.0, and 0.129.0') process.exit(1);
if (value.ipc?.contract?.status !== 'version-verified' || value.ipc.bridge?.status !== 'reachable') process.exit(1);
const channels = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(line => JSON.parse(line).channel);
if (!channels.includes('app:metadata') || !channels.includes('engine:listWorkspaceProjects')) process.exit(1);
NODE
printf '0.128.0' > "$FIXTURE_ROOT/app-version"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_engine_readiness\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "an unlisted 0.128.0 was refused by an allowlist instead of classified by capability"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.app.version !== '0.128.0') process.exit(1);
if (value.ipc?.contract?.status !== 'capability-verified' || !value.ipc.contract.detail.includes('not on the verified list')) process.exit(1);
if (!value.ipc.contract.detail.includes('0.117.0, 0.124.0, and 0.129.0')) process.exit(1);
if (value.errors.some(error => error.source === 'engine:listWorkspaceProjects')) process.exit(1);
const channels = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(line => JSON.parse(line).channel);
if (!channels.includes('engine:listWorkspaceProjects')) process.exit(1);
NODE
printf 'engine:listWorkspaceProjects\n' > "$FIXTURE_ROOT/ipc-missing"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"get_engine_readiness\",\"arguments\":{\"project\":$worker_json,\"workspace\":\"ws-worker\"}}}")
OUT="$out" node --no-warnings <<'NODE' || fail "a channel Playbot no longer registers did not fail closed"
const value = JSON.parse(process.env.OUT).result?.structuredContent;
if (value?.verdict !== 'unconfirmed' || value.ipc?.contract?.status !== 'channel-missing') process.exit(1);
if (!value.ipc.contract.detail.includes('does not register engine:listWorkspaceProjects')) process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-missing"
printf '0.95.0' > "$FIXTURE_ROOT/app-version"
pass "fm-playbot-lanes: 0.129.0 is version-verified, an unlisted 0.128.0 is admitted on capability evidence, and a missing channel fails closed"

# Playbot's current launch schema requires mode from and baseRef, and has no
# workspace name field. Probe it before a write, preserve the selected branches,
# and refuse a name rather than silently dropping the caller's request.
printf 'mode\n' > "$FIXTURE_ROOT/ipc-mode"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"baseBranch\":\"main\",\"branch\":\"fm-mode-workspace\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "mode-schema create_workspace did not launch and read back the requested branch"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:archiveThread') process.exit(1);
const spec = calls[1].payload.destination.workspace;
if (JSON.stringify(spec) !== JSON.stringify({ projectId: 'project-worker', mode: 'from', baseRef: 'main', branch: 'fm-mode-workspace' })) process.exit(1);
const workspace = JSON.parse(process.env.OUT).result?.structuredContent?.workspace;
if (workspace?.roots?.[0]?.branch !== 'fm-mode-workspace') process.exit(1);
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"name\":\"unrepresentable\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "mode-schema launch silently discarded a requested workspace name"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.length !== 1 || calls[0].channel !== 'threads:launch') process.exit(1);
if (!JSON.parse(process.env.OUT).error?.message.includes('cannot carry a workspace name')) process.exit(1);
NODE
pass "fm-playbot-lanes: current workspace mode schema preserves base and branch and refuses unsupported names"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"baseBranch\":\"main\",\"branch\":\"fm-mode-chat\"},\"title\":\"Mode chat\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "mode-schema create_chat did not use the new workspace payload"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch') process.exit(1);
if (JSON.stringify(calls[1].payload.destination.workspace) !== JSON.stringify({ projectId: 'project-worker', mode: 'from', baseRef: 'main', branch: 'fm-mode-chat' })) process.exit(1);
const thread = JSON.parse(process.env.OUT).result?.structuredContent?.thread;
if (!thread?.workspaceId || thread.title !== 'Mode chat') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$FIXTURE_ROOT/not-a-playbot-project" rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"dispatch\",\"arguments\":{\"engineDependent\":false,\"landingBranch\":\"main\",\"project\":$worker_json,\"newWorkspace\":{\"baseBranch\":\"main\",\"branch\":\"fm-mode-dispatch\"},\"title\":\"Mode task\",\"message\":\"Do mode task\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "mode-schema dispatch did not create, read back, and send"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:send') process.exit(1);
if (JSON.stringify(calls[1].payload.destination.workspace) !== JSON.stringify({ projectId: 'project-worker', mode: 'from', baseRef: 'main', branch: 'fm-mode-dispatch' })) process.exit(1);
const result = JSON.parse(process.env.OUT).result?.structuredContent;
if (result?.workspace?.roots?.[0]?.branch !== 'fm-mode-dispatch' || !result.thread?.id) process.exit(1);
NODE
pass "fm-playbot-lanes: current mode schema works for create_chat and dispatch newWorkspace"

# Playbot's documented project strategy gives every project root a worktree;
# the mode/from launch schema carries no strategy or root-count marker at all,
# so a workspace it creates for a multi-root project is confirmed to cover
# every project root exactly once rather than trusted on name alone - and a
# schema that silently provisioned only one root is refused by the created
# workspace's own id instead of being handed back as if it were complete.
FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('INSERT INTO project_roots VALUES (?, ?, ?, ?)')
  .run('root-mode-multi-two', 'project-worker', 'repo-partial-two', 1);
db.close();
NODE
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"baseBranch\":\"main\",\"branch\":\"fm-mode-multi\"}}}")
OUT="$out" FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "mode-schema create_workspace did not cover every root of a multi-root project"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const workspace = JSON.parse(process.env.OUT).result?.structuredContent?.workspace;
if (!workspace) process.exit(1);
const rootIds = workspace.roots.map((root) => root.projectRootId).sort();
if (JSON.stringify(rootIds) !== JSON.stringify(['root-mode-multi-two', 'root-worker'])) process.exit(1);
if (!workspace.roots.every((root) => root.branch === 'fm-mode-multi')) process.exit(1);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const count = db.prepare('SELECT COUNT(*) AS n FROM workspace_roots WHERE workspace_id = ?').get(workspace.id).n;
db.close();
if (count !== 2) process.exit(1);
NODE
pass "fm-playbot-lanes: mode-schema create_workspace covers every root of a multi-root project"

printf 'true\n' > "$FIXTURE_ROOT/create-workspace-single-root"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=900 rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json,\"baseBranch\":\"main\",\"branch\":\"fm-mode-partial\"}}}")
rm -f "$FIXTURE_ROOT/create-workspace-single-root"
OUT="$out" node --no-warnings <<'NODE' || fail "mode-schema create_workspace did not refuse a workspace that silently dropped a project root"
const value = JSON.parse(process.env.OUT);
const message = value.error?.message ?? '';
if (!/^Workspace (\S+) was created, but its project root coverage is incomplete: workspace \1 root coverage mismatch: missing project root id\(s\): (root-worker|root-mode-multi-two)\.?$/.test(message)) process.exit(1);
NODE
pass "fm-playbot-lanes: mode-schema create_workspace refuses a workspace that silently dropped a project root"

# create_chat's own 'launch' branch builds a new workspace directly, without
# going through createWorkspace() at all, so it needs this same confirmation
# at its own call site rather than inheriting create_workspace's.
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"baseBranch\":\"main\",\"branch\":\"fm-mode-chat-multi\"},\"title\":\"Mode chat multi\"}}}")
OUT="$out" FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE' || fail "mode-schema create_chat did not cover every root of a multi-root project"
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const thread = JSON.parse(process.env.OUT).result?.structuredContent?.thread;
if (!thread?.workspaceId) process.exit(1);
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
const rows = db.prepare('SELECT project_root_id FROM workspace_roots WHERE workspace_id = ?').all(thread.workspaceId);
db.close();
const ids = rows.map((row) => row.project_root_id).sort();
if (JSON.stringify(ids) !== JSON.stringify(['root-mode-multi-two', 'root-worker'])) process.exit(1);
NODE
pass "fm-playbot-lanes: mode-schema create_chat covers every root of a multi-root project"

printf 'true\n' > "$FIXTURE_ROOT/create-workspace-single-root"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS=900 rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"baseBranch\":\"main\",\"branch\":\"fm-mode-chat-partial\"},\"title\":\"Mode chat partial\"}}}")
rm -f "$FIXTURE_ROOT/create-workspace-single-root"
OUT="$out" node --no-warnings <<'NODE' || fail "mode-schema create_chat did not refuse a workspace that silently dropped a project root"
const value = JSON.parse(process.env.OUT);
const message = value.error?.message ?? '';
if (!/^Workspace (\S+) and chat (\S+) were created, but its project root coverage is incomplete: workspace \1 root coverage mismatch: missing project root id\(s\): (root-worker|root-mode-multi-two)\.?$/.test(message)) process.exit(1);
NODE
pass "fm-playbot-lanes: mode-schema create_chat refuses a workspace that silently dropped a project root"

FIXTURE_ROOT="$FIXTURE_ROOT" node --no-warnings <<'NODE'
const path = require('node:path');
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(path.join(process.env.FIXTURE_ROOT, 'desktop', 'playbot.db'));
db.prepare('DELETE FROM project_roots WHERE id = ?').run('root-mode-multi-two');
db.close();
NODE

printf 'unknown\n' > "$FIXTURE_ROOT/ipc-mode"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_workspace\",\"arguments\":{\"project\":$worker_json}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "unknown workspace schema did not refuse before creation"
const fs = require('node:fs');
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (calls.length !== 1 || calls[0].channel !== 'threads:launch') process.exit(1);
if (!JSON.parse(process.env.OUT).error?.message.includes('unknown workspace schema; refusing to guess')) process.exit(1);
NODE
printf 'modern\n' > "$FIXTURE_ROOT/ipc-mode"
pass "fm-playbot-lanes: unknown workspace launch schemas refuse without creating anything"

# The shared node resolver must name what it rejected.
#
# An explicit FM_TEST_NODE stays authoritative and never falls back to another
# runtime, so when it names something unusable the refusal has to point at that
# path - naming FM_TEST_NODE alone points the operator at the variable they
# just set. Driven through fm_test_require_node in a child shell, because it
# exits the shell it refuses in.
# ---------------------------------------------------------------------------

node_probe_refusal() {
  FM_TEST_NODE="$1" bash -c '. "$1"; fm_test_require_node "probe suite"' _ "$ROOT/tests/lib.sh" 2>&1
}

not_a_runtime="$TMP_ROOT/not-a-node"
printf '#!/bin/sh\nexit 0\n' > "$not_a_runtime"
chmod +x "$not_a_runtime"
refusal=$(node_probe_refusal "$not_a_runtime") && fail "an FM_TEST_NODE that is not a Node runtime was accepted"
case "$refusal" in
  *"$not_a_runtime"*"not a Node runtime"*) ;;
  *) fail "the FM_TEST_NODE refusal did not name the rejected path and why: $refusal" ;;
esac

# An executable that is not Node but still prints something: `node -p ...` run
# against `echo` echoes the probe's own arguments back, and a runtime accepted on
# that basis cannot run a single check in this suite.
noisy_runtime="$TMP_ROOT/noisy-not-node"
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$noisy_runtime"
chmod +x "$noisy_runtime"
refusal=$(node_probe_refusal "$noisy_runtime") && fail "an FM_TEST_NODE that printed non-version output was accepted as a Node runtime"
case "$refusal" in
  *"$noisy_runtime"*"not a Node runtime"*) ;;
  *) fail "the non-version FM_TEST_NODE refusal did not name the rejected path and why: $refusal" ;;
esac

old_runtime="$TMP_ROOT/old-node"
printf '#!/bin/sh\nprintf "18.20.4\\n"\n' > "$old_runtime"
chmod +x "$old_runtime"
refusal=$(node_probe_refusal "$old_runtime") && fail "an FM_TEST_NODE older than the minimum was accepted"
case "$refusal" in
  *"$old_runtime"*"18.20.4"*) ;;
  *) fail "the too-old FM_TEST_NODE refusal did not name the path and the version it reported: $refusal" ;;
esac
pass "fm-playbot-lanes: an unusable FM_TEST_NODE is refused by path and reason"

# Adopt an existing Playbot PR through the real lane identity and PR poll
# helpers. The source chat is the sole original chat in this workspace.
adopt_home="$FIXTURE_ROOT/adopt-home"
adopt_tree="$FIXTURE_ROOT/worker-adopt"
mkdir -p "$adopt_home/state" "$adopt_home/data" "$adopt_home/config" "$FIXTURE_ROOT/adopt-bin"
: > "$adopt_home/data/backlog.md"
git -C "$FIXTURE_ROOT/worker" worktree add -b fix/adopt "$adopt_tree" main >/dev/null || fail "could not stage adoption worktree"
adopt_head=$(git -C "$adopt_tree" rev-parse HEAD)
ADOPT_TREE="$adopt_tree" PLAYBOT_DESKTOP_DIR="$PLAYBOT_DESKTOP_DIR" node --no-warnings <<'NODE'
const path=require('node:path');const {DatabaseSync}=require('node:sqlite');
const d=new DatabaseSync(path.join(process.env.PLAYBOT_DESKTOP_DIR,'playbot.db'));
d.exec('ALTER TABLE workspace_roots ADD COLUMN pull_request_number INTEGER');
d.prepare('INSERT INTO workspaces VALUES (?,?,?,?,?,?,?,?)').run('ws-adopt','project-worker','adopt','worktree',0,'active','','');
d.prepare('INSERT INTO workspace_roots (workspace_id,project_root_id,path,branch,pull_request_number) VALUES (?,?,?,?,?)').run('ws-adopt','root-worker',process.env.ADOPT_TREE,'fix/adopt',41);
d.prepare(`INSERT INTO workspace_threads (id,workspace_id,title,position,is_active,session_id,approval_mode,plan_mode,ephemeral,draft_input,pending_queue_json,agent_status,has_unread,last_user_activity_at,created_at,updated_at,archived) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)`)
 .run('chat-adopt','ws-adopt','ET-725 original chat',0,1,null,'full-access',0,0,'',null,'ready',0,'','','',0);
NODE
cat > "$FIXTURE_ROOT/adopt-bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$ADOPT_HEAD"
SH
cat > "$FIXTURE_ROOT/adopt-bin/gh-axi" <<'SH'
#!/usr/bin/env node
const value={merged:true,html_url:'https://github.com/Lila-Games-Github/frogpile/pull/41'};
process.stdout.write('api_response:\n  body: '+Buffer.from(JSON.stringify(value)).toString('base64')+'\n  truncated: false\n');
SH
chmod +x "$FIXTURE_ROOT/adopt-bin/gh" "$FIXTURE_ROOT/adopt-bin/gh-axi"
adopt_args=$(ADOPT_HEAD="$adopt_head" node -p 'JSON.stringify({project:"project-worker",workspace:"ws-adopt",pullRequestNumber:41,url:"https://github.com/Lila-Games-Github/frogpile/pull/41",ticketId:"ET-725",expectedBranch:"fix/adopt",expectedHead:process.env.ADOPT_HEAD})')
adopt_out=$(ADOPT_HEAD="$adopt_head" PATH="$FIXTURE_ROOT/adopt-bin:$PATH" PLAYBOT_LANES_CONTROLLER_ROOT="$adopt_home" FM_HOME="$adopt_home" node --no-warnings "$SCRIPT" call adopt_pr "$adopt_args") || fail "adopt_pr failed"
ADOPT_OUT="$adopt_out" node --no-warnings <<'NODE' || fail "adopt_pr did not bind the original chat"
const v=JSON.parse(process.env.ADOPT_OUT).structuredContent;
if(v.taskId!=='frogpile-playbot-pr-41'||v.thread.id!=='chat-adopt'||v.workspaceId!=='ws-adopt'||!v.adopted)process.exit(1);
NODE
grep -q '^playbot_thread=chat-adopt$' "$adopt_home/state/frogpile-playbot-pr-41.meta" || fail "adoption lost original chat"
grep -q '^pr=https://github.com/Lila-Games-Github/frogpile/pull/41$' "$adopt_home/state/frogpile-playbot-pr-41.meta" || fail "adoption did not arm canonical PR"
[ -f "$adopt_home/state/frogpile-playbot-pr-41.check.sh" ] || fail "adoption did not arm merge poll"
pass "fm-playbot-lanes: adoption creates a supported task with original chat and PR poll"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
fix_args=$(ADOPT_HEAD="$adopt_head" node -p 'JSON.stringify({project:"project-worker",workspace:"ws-adopt",pullRequestNumber:41,expectedBranch:"fix/adopt",expectedHead:process.env.ADOPT_HEAD})')
fix_out=$(PLAYBOT_LANES_CONTROLLER_ROOT="$adopt_home" node --no-warnings "$SCRIPT" call launch_fix_checks "$fix_args") || fail "launch_fix_checks failed"
FIX_OUT="$fix_out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "Fix CI checks did not use Playbot quick-action IPC"
const fs=require('node:fs'),v=JSON.parse(process.env.FIX_OUT).structuredContent,calls=fs.readFileSync(process.env.CALLS,'utf8').trim().split('\n').map(JSON.parse);
if(v.mechanism!=='git-actions:launch'||v.thread.id!=='chat-fix-action'||!v.thread.ephemeral||v.thread.model!=='gpt-6.2-sol'||v.thread.reasoningEffort!=='medium')process.exit(1);
if(calls.length!==1||calls[0].channel!=='git-actions:launch'||calls[0].payload.action!=='fix-checks'||calls[0].payload.activate!==false)process.exit(1);
NODE
pass "fm-playbot-lanes: Fix CI checks invokes Playbot quick action and verifies model"

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
post_args='{"taskId":"frogpile-playbot-pr-41","url":"https://github.com/Lila-Games-Github/frogpile/pull/41","ticketId":"ET-725"}'
post_out=$(PATH="$FIXTURE_ROOT/adopt-bin:$PATH" PLAYBOT_LANES_CONTROLLER_ROOT="$adopt_home" FM_HOME="$adopt_home" node --no-warnings "$SCRIPT" call post_merge_ticket "$post_args") || fail "post_merge_ticket failed"
POST_OUT="$post_out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "post-merge command did not send the fixed ticket instruction"
const fs=require('node:fs'),v=JSON.parse(process.env.POST_OUT).structuredContent,calls=fs.readFileSync(process.env.CALLS,'utf8').trim().split('\n').map(JSON.parse);
const sent=calls.filter(x=>x.channel==='threads:send');
if(!v.sent||v.threadId!=='chat-adopt'||sent.length!==1||sent[0].payload.threadId!=='chat-adopt'||sent[0].payload.text!=='The pull request https://github.com/Lila-Games-Github/frogpile/pull/41 has merged. Move Rocketboard ticket ET-725 to Done, then report the result.')process.exit(1);
NODE
post_again=$(PATH="$FIXTURE_ROOT/adopt-bin:$PATH" PLAYBOT_LANES_CONTROLLER_ROOT="$adopt_home" FM_HOME="$adopt_home" node --no-warnings "$SCRIPT" call post_merge_ticket "$post_args") || fail "post_merge_ticket retry failed"
POST_AGAIN="$post_again" node --no-warnings -e 'if(JSON.parse(process.env.POST_AGAIN).structuredContent.sent)process.exit(1)' || fail "post-merge command sent twice"
pass "fm-playbot-lanes: post-merge ticket command sends once to original chat"

# Playbot 0.163 rejects unscoped mcpServers calls inside the renderer, so the
# rejection arrives as a stack description rather than the bare message.
printf 'computer-stack\n' > "$FIXTURE_ROOT/ipc-mode"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "stack-described computer rejection did not retry with the computer selector"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse)
  .filter(call => call.channel === 'mcpServers:list');
if (value.renderer !== true) process.exit(1);
if (calls.length < 2 || calls[0].computer !== undefined || calls[1].computer?.computer !== 'this') process.exit(1);
NODE
pass "fm-playbot-lanes: 0.163 stack-described computer rejection retries with the computer selector"

# Playbot 1.7.42 routes machine IPC through the invocation's third argument.
# The first rejection is exact, and the follow-up must still identify a known
# launch schema before creating a workspace.
printf 'computer\n' > "$FIXTURE_ROOT/ipc-mode"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(node --no-warnings "$SCRIPT" doctor)
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "computer-scoped launch API was not detected"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse)
  .filter(call => call.channel.startsWith('threads:'));
if (value.chatCreation !== 'launchTask') process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:launchTask') process.exit(1);
if (calls[0].computer !== undefined || calls[1].computer?.computer !== 'this' || calls[2].computer?.computer !== 'this') process.exit(1);
NODE

rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{\"baseBranch\":\"main\"},\"title\":\"Computer scoped chat\",\"model\":\"gpt-6-astra\",\"reasoningEffort\":\"xhigh\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "computer-scoped create_chat did not persist its workspace and model"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result?.structuredContent?.thread;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (!value?.workspaceId || value.model !== 'gpt-6-astra' || value.reasoningEffort !== 'xhigh') process.exit(1);
if (calls.map(call => call.channel).join(',') !== 'threads:launch,threads:launch,threads:launchTask,workspace:planNewChat,threads:launchTask') process.exit(1);
if (calls.slice(1).some(call => call.computer?.computer !== 'this')) process.exit(1);
if (calls[4].payload.destination.kind !== 'new-chat' || calls[4].payload.title !== 'Computer scoped chat') process.exit(1);
NODE
pass "fm-playbot-lanes: 1.7.42 computer-scoped launch creates a workspace and persists the requested profile"

computer_thread=$(OUT="$out" node --no-warnings -e 'process.stdout.write(JSON.parse(process.env.OUT).result.structuredContent.thread.id)')
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"archive_chat\",\"arguments\":{\"project\":$worker_json,\"thread\":\"$computer_thread\",\"confirm\":true}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "computer-scoped archive did not complete in a fresh process"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT).result?.structuredContent;
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (!value?.archived || calls.map(call => call.channel).join(',') !== 'threads:archiveThread,threads:archiveThread,threads:launch,threads:launchTask,threads:archive') process.exit(1);
if (calls[0].computer !== undefined || calls.slice(1).some(call => call.computer?.computer !== 'this')) process.exit(1);
NODE
pass "fm-playbot-lanes: computer-scoped archive retries the local selector in a fresh process"

printf 'computer-unknown\n' > "$FIXTURE_ROOT/ipc-mode"
rm -f "$FIXTURE_ROOT/ipc-calls.jsonl"
out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"create_chat\",\"arguments\":{\"project\":$worker_json,\"newWorkspace\":{},\"title\":\"Unknown computer schema\"}}}")
OUT="$out" CALLS="$FIXTURE_ROOT/ipc-calls.jsonl" node --no-warnings <<'NODE' || fail "unknown computer-scoped schema was accepted"
const fs = require('node:fs');
const value = JSON.parse(process.env.OUT);
const calls = fs.readFileSync(process.env.CALLS, 'utf8').trim().split('\n').map(JSON.parse);
if (!value.error?.message.includes('unknown workspace schema') || !value.error.message.includes('refusing to guess')) process.exit(1);
if (calls.some(call => call.channel === 'workspace:planNewChat')) process.exit(1);
NODE
pass "fm-playbot-lanes: unknown computer-scoped launch schema refuses before creation"
