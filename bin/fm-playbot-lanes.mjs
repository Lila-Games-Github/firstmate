#!/usr/bin/env node
// Playbot chat lanes controllable from a Playbot controller chat or a normal
// terminal. A caller with a fresh PreToolUse marker is a Playbot chat that
// must belong to the configured controller project to operate across
// projects; it gets durable lanes with routed Stop-hook wake delivery. A
// caller without one is an external terminal that dispatches without a lane
// and supervises by polling.
//
// This executable has sixteen entry points:
//   serve             Run the stdio MCP server.
//   call              Invoke one MCP tool from a terminal and print the same
//                     result object the stdio transport returns.
//   install           Register the MCP server and inert global Playbot hooks.
//   hook-pretool      Capture the exact Codex session invoking one MCP tool.
//   hook-stop         Wake a routed controller after a worker turn completes.
//   supervision-poll  Report one dispatched worker's persisted state as the
//                     firstmate watcher check that dispatch armed for it.
//   channel-poll      Read new channel posts for a registered Firstmate watch
//                     and repeat wakes until its posts are acknowledged.
//   lane-task-state   Read a lane metadata record's persisted worker state.
//   board-lanes       Read current, trusted Playbot lanes for the crew board.
//   lane-task-retirable  Refuse local record cleanup while its worker or queue
//                     is active or unreadable; prove archived or unconfirmed
//                     work against the project clone and landing branch.
//                     Never changes Playbot state.
//   setup             Install, reload, and verify the complete integration.
//   doctor            Print bounded local integration diagnostics.
//   tracked-churn-allowlist
//                     Print the tracked-churn allowlist this file owns, one
//                     path per line, so other tools read it here instead of
//                     keeping a copy. Starts no server and touches no state.
//   lane-import       Operator-owned Godot companion import; JSON contract in
//                     fm-playbot-lane-import.mjs. Never an LLM/MCP engine tool.
//   addon-guard       Preserve injected addons around local Git mutations, or
//                     verify complete bytes and product-commit exclusion.
//   lane-task-branch  Resolve the exact recorded branch of one lane workspace.
//
// The server talks to Playbot through its local Electron DevTools socket and
// invokes Playbot's own IPC handlers: threads:launch on prior supported builds,
// threads:launchTask on 0.157, or the detected pre-0.94 threads:openThread
// and workspace:create fallback. The 0.157 path creates workspaces through a
// project-bearing new-chat intent and honors a named branch by renaming the
// generated one after provisioning. All launch paths retain catalog-validated
// linked planning and execution model profiles where supported. Playbot 0.157
// uses threads:sendMessage and threads:archive; earlier builds use threads:send
// and threads:archiveThread. Send delivery is read from a thread snapshot, not
// inferred from the IPC response. An explicit forced send promotes that exact
// held message through threads:steerMessage into the active turn without
// interrupting it. Guarded workspace retirement uses Playbot's own
// workspace:delete channel only after a fresh landing, Git, thread-state, and
// firstmate task-record inspection, removes an inventoried orphaned directory
// that Playbot cannot find through Git, then verifies every Playbot,
// filesystem, and Git-worktree removal.
// It reads
// Playbot's SQLite state only for discovery, exact session-to-chat identity,
// and completed-turn deduplication. It never writes either Playbot database
// directly.
// get_engine_readiness uses app:metadata and the engine:listWorkspaceProjects
// reader to inspect existing sessions without activation, classifying that
// channel's contract by capability rather than by an app-version allowlist.
// Dispatch requires confirmed engine readiness unless its caller explicitly
// declares file-only work with engineDependent=false, refuses engine-dependent
// newWorkspace dispatch before creating anything, and refuses a task that
// requires rendered editor capture when the routed session is headless.
// addon-guard reads only app:metadata and the packaged bundle.
// bin/fm-playbot-engine-readiness.mjs owns packaged-bundle discovery mechanics.
//
// The question-card and pending-queue tools use four more of Playbot's own
// channels - app:metadata, threads:getSnapshot, threads:respondToUserInput, and
// threads:recallMessage - and every one of them is INTERNAL Playbot IPC rather
// than a published API, verified against the versions VERIFIED_PLAYBOT_VERSIONS
// names. A renamed channel or a changed snapshot shape refuses and names what is
// missing instead of guessing. Reading a snapshot RESUMES a chat that has not
// been resumed since Playbot started, exactly as opening it in the Playbot
// window does, and starts no agent turn; list_parked_threads is the persisted,
// non-resuming detector that keeps that cost off the fleet-wide poll.
//
// Durable private state defaults to ~/.playbot/mcp/project-chat. Routes are one
// file each so independent Stop hooks do not contend on one shared JSON blob.
// A global hook is silent unless a route names the stopping chat as its worker.
//
// Requires Node.js 22.5 or newer for node:sqlite.

import { spawn, spawnSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import process from "node:process";
import { DatabaseSync } from "node:sqlite";
import { addonPreservationReport, engineBundle, engineReadinessReport } from "./fm-playbot-engine-readiness.mjs";
import { guardAddon } from "./fm-playbot-addon-guard.mjs";

const SERVER_NAME = "playbot_lanes";
const SERVER_VERSION = "0.10.0";
const MCP_SCHEMA_VERSION = SERVER_VERSION;
const CALLER_MAX_AGE_MS = 15_000;
const WAKE_PREFIX = "[PLAYBOT_LANE_WAKE v1]";
const DEFAULT_REMOTE_GIT_TIMEOUT_MS = 15_000;
const MAX_REMOTE_GIT_TIMEOUT_MS = 300_000;

// Playbot can make a just-created workspace row readable before it has
// committed that workspace's workspace_roots rows, so the first freshness read
// of a workspace THIS call created can report incomplete root coverage for a
// workspace that is in fact fine. The default budget is deliberately short: the
// rows land within a moment of creation, and a caller that is holding a real
// dispatch open must not be made to wait on a workspace whose registration is
// genuinely wrong rather than merely late.
const DEFAULT_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS = 30_000;
const MAX_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS = 300_000;
const WORKSPACE_ROOTS_SETTLE_POLL_INTERVAL_MS = 150;

// Single owner of tracked Playbot churn, shared with the lane base check.
// A trailing slash is a literal repository-relative directory prefix; other
// entries are exact paths. These rules never classify untracked files as churn.
const PLAYBOT_TRACKED_CHURN_PATHS = Object.freeze([
  "prototype-game/addons/playbot/",
  "prototype-game/project.godot",
]);
function isTrackedPlaybotChurn(file) {
  return PLAYBOT_TRACKED_CHURN_PATHS.some((entry) => entry.endsWith("/")
    ? file.startsWith(entry)
    : file === entry);
}

// Git-ignored build output that Godot, Python, and task tooling regenerate on
// demand, plus the host-specific native addon tree Playbot injects into every
// workspace, is disposable during retirement. A path qualifies only when Git
// itself reports it ignored and one of its exact path segments names a cache
// directory, or it lies under Playbot's native addon tree; every other ignored
// path blocks. Elsewhere in Playbot's addon directory, an untracked or ignored
// file is disposable only at an exact known injected path or when it is
// byte-identical to the main clone's copy. Tracked modifications continue to
// use the exact tracked-churn allowlist. Orphans lack Git ignore evidence and
// always need an inventory and explicit discard authorization when any file
// remains, including apparent caches.
const DISCARDABLE_IGNORED_CACHE_SEGMENTS = new Set([".godot", ".import", "__pycache__", ".task_tmp", "Builds"]);
const PLAYBOT_ADDON_PREFIX = "prototype-game/addons/playbot/";
const PLAYBOT_NATIVE_ADDON_PREFIX = "prototype-game/addons/playbot/native/";
const PLAYBOT_INJECTED_ADDON_PATHS = Object.freeze([
  "prototype-game/addons/playbot/playbot_common.gd",
  "prototype-game/addons/playbot/playbot_common.gd.uid",
  "prototype-game/addons/playbot/playbot_export_plugin.gd",
  "prototype-game/addons/playbot/playbot_export_plugin.gd.uid",
  "prototype-game/addons/playbot/playbot_log_capture.gd",
  "prototype-game/addons/playbot/playbot_log_capture.gd.source",
  "prototype-game/addons/playbot/playbot_log_capture.gd.uid",
  "prototype-game/addons/playbot/playbot_runtime_bridge.gd",
  "prototype-game/addons/playbot/playbot_runtime_bridge.gd.uid",
  "prototype-game/addons/playbot/playbot_runtime_debugger.gd",
  "prototype-game/addons/playbot/playbot_runtime_debugger.gd.uid",
  "prototype-game/addons/playbot/plugin.cfg",
  "prototype-game/addons/playbot/plugin.gd",
  "prototype-game/addons/playbot/plugin.gd.uid",
]);
const PLAYBOT_INJECTED_ADDON_SET = new Set(PLAYBOT_INJECTED_ADDON_PATHS);

// The blocker codes an explicit, recorded captain authorization may discard for
// one confirmed workspace. Every other blocker - active or uncertain chats, the
// Local workspace, a live firstmate task record, unreadable evidence - is never
// discardable. unlanded-commits and prune-would-drop-unlanded-head additionally
// require every exact commit id they would drop.
const DISCARDABLE_LOCAL_CHANGE_CODES = Object.freeze([
  "tracked-modifications",
  "untracked-files",
  "ignored-files",
  "orphaned-files",
  "unlanded-commits",
  "prune-would-drop-unlanded-head",
]);
const DISCARDABLE_LOCAL_CHANGE_SET = new Set(DISCARDABLE_LOCAL_CHANGE_CODES);
const COMMIT_NAMING_DISCARD_CODES = new Set(["unlanded-commits", "prune-would-drop-unlanded-head"]);

function blockerDroppedCommits(blocker) {
  return COMMIT_NAMING_DISCARD_CODES.has(blocker.code) ? (blocker.commits ?? []) : [];
}

function desktopDir() {
  if (process.env.PLAYBOT_DESKTOP_DIR) return path.resolve(process.env.PLAYBOT_DESKTOP_DIR);
  if (process.platform === "win32") return path.join(process.env.APPDATA ?? "", "@playbot", "desktop");
  if (process.platform === "darwin") return path.join(os.homedir(), "Library", "Application Support", "@playbot", "desktop");
  return path.join(os.homedir(), ".config", "@playbot", "desktop");
}

function harnessDir() {
  return path.resolve(process.env.PLAYBOT_HARNESS_HOME ?? path.join(os.homedir(), ".playbot", "harness"));
}

function modelCatalogPath() {
  return path.join(harnessDir(), "playbot-model-catalog.json");
}

function stateDir() {
  return path.resolve(process.env.PLAYBOT_LANES_STATE_DIR ?? path.join(os.homedir(), ".playbot", "mcp", "project-chat"));
}

function channelBindingsDir() {
  return path.join(stateDir(), "channel-bindings");
}

function channelBindingPath(id) {
  if (typeof id !== "string" || !/^[a-f0-9-]{36}$/i.test(id)) throw new Error("channel must be an exact UUID");
  return path.join(channelBindingsDir(), `${id}.json`);
}

function channelBinding(id) {
  return readJson(channelBindingPath(id));
}

function requireChannelBinding(project, id) {
  const binding = channelBinding(id);
  if (!binding || binding.projectId !== project.id || binding.channelId !== id) {
    throw new Error(`Channel ${id} has no local binding to Playbot project ${project.id}`);
  }
  return binding;
}

function channelRecord(value) {
  if (!value || typeof value !== "object" || typeof value.id !== "string" || value.kind !== "channel" || typeof value.name !== "string") {
    throw new Error("Playbot returned an unreadable channel record");
  }
  return value;
}

async function playbotChannels() {
  const rows = await playbotInvoke("conversations:channels", undefined);
  if (!Array.isArray(rows)) throw new Error("Playbot returned an unreadable channel list");
  return rows.map(channelRecord);
}

async function boundChannel(project, id) {
  requireChannelBinding(project, id);
  const channel = (await playbotChannels()).find((item) => item.id === id);
  if (!channel) throw new Error(`Channel ${id} is absent from Playbot`);
  return channel;
}

function channelText(body, links = []) {
  if (typeof body !== "string" || !body.trim()) throw new Error("body must be nonempty text");
  if (!Array.isArray(links) || !links.every((url) => typeof url === "string" && /^https?:\/\/[^\s]+$/i.test(url))) {
    throw new Error("links must be HTTP or HTTPS URLs");
  }
  if (links.some((link) => {
    const parsed = new URL(link);
    return parsed.username || parsed.password;
  })) throw new Error("Channel post refused: a link contains URL credentials");
  const text = [body.trim(), ...links].join("\n");
  const secret = /-----BEGIN (?:[A-Z ]*PRIVATE KEY|OPENSSH PRIVATE KEY)-----|\b(?:sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{12,}|AKIA[0-9A-Z]{16})\b|\b(?:password|passwd|secret|token|api[_-]?key|access[_-]?token|auth[_-]?token)\s*[:=]\s*\S+|\bBearer\s+[A-Za-z0-9._~-]{12,}|\b(?:obfuscation|redaction)\s+map\b/i;
  if (secret.test(text)) throw new Error("Channel post refused: text or links appear to contain a secret or obfuscation map");
  if (text.length > 20000) throw new Error("Channel post is too long");
  return text;
}

function channelMessages(value) {
  if (!value || !Array.isArray(value.messages) || typeof value.hasMore !== "boolean") throw new Error("Playbot returned an unreadable channel message page");
  for (const item of value.messages) {
    if (!item || typeof item.id !== "string" || !Number.isInteger(item.seq) || item.seq < 1 || typeof item.kind !== "string") throw new Error("Playbot returned an unreadable channel message");
  }
  return value;
}

async function readChannelMessages(id, options = {}) {
  return channelMessages(await playbotInvoke("conversations:read", { conversationId: id, ...options }));
}

function channelWatchFile(state, taskId) {
  if (!supervisionTaskIdValid(taskId)) throw new Error("Invalid channel watch task id");
  return path.join(state, `${taskId}.channel-poll.json`);
}

function channelWatchState(state, taskId) {
  const value = readJson(channelWatchFile(state, taskId));
  if (!value || value.version !== 1 || !Number.isInteger(value.cursor) || value.cursor < 0 || !Array.isArray(value.pending)) throw new Error(`Channel watch ${taskId} has unreadable state`);
  return value;
}

function channelWatchSave(state, taskId, value) {
  supervisionPublish(state, `${taskId}.channel-poll.json`, `${JSON.stringify(value)}\n`, 0o600);
}

async function channelWatchPoll(state, taskId) {
  const watch = channelWatchState(state, taskId);
  let cursor = watch.cursor;
  for (let pageNumber = 0; pageNumber < 100; pageNumber += 1) {
    const before = cursor;
    const page = await playbotInvoke("conversations:messages", { conversationId: watch.channelId, after: cursor, limit: 40, withChanges: true });
    if (!page || !Array.isArray(page.messages) || typeof page.hasMore !== "boolean" || !Number.isInteger(page.head)) throw new Error("Playbot returned an unreadable channel poll page");
    for (const message of page.messages) {
      if (!message || !Number.isInteger(message.seq) || typeof message.id !== "string" || !Array.isArray(message.mentions)) throw new Error("Playbot returned an unreadable channel poll message");
      if (message.seq <= cursor) continue;
      if (watch.allActivity || message.mentions.some((mention) => watch.addressed.some((target) => mention.type === target.type && mention.id === target.id))) {
        if (!watch.pending.some((item) => item.id === message.id)) watch.pending.push({ id: message.id, seq: message.seq, parentMessageId: message.parentMessageId ?? null });
      }
      cursor = message.seq;
    }
    if (cursor >= page.head && !page.hasMore) {
      watch.cursor = cursor;
      channelWatchSave(state, taskId, watch);
      if (watch.pending.length) console.log(`check: Playbot channel ${watch.channelId} has ${watch.pending.length} unacknowledged ${watch.allActivity ? "new" : "addressed"} post(s); list_channel_watch then read and ack for task ${taskId}`);
      return;
    }
    if (cursor === before) {
      if (page.hasMore) throw new Error("Playbot channel poll did not advance while more messages remain");
      watch.cursor = page.head;
      channelWatchSave(state, taskId, watch);
      if (watch.pending.length) console.log(`check: Playbot channel ${watch.channelId} has ${watch.pending.length} unacknowledged ${watch.allActivity ? "new" : "addressed"} post(s); list_channel_watch then read and ack for task ${taskId}`);
      return;
    }
  }
  throw new Error("Playbot channel poll exceeded 100 pages; no cursor was advanced");
}

async function armChannelWatch(project, args) {
  const channel = await boundChannel(project, args.channel);
  if (!supervisionTaskIdValid(args.taskId)) throw new Error("taskId must be a valid Firstmate task id");
  const addressed = [{ type: "user", id: args.ownerId }, ...(args.firstmateAgentId ? [{ type: "agent", id: args.firstmateAgentId }] : [])];
  const participants = await playbotInvoke("conversations:participants", { conversationId: channel.id });
  if (!Array.isArray(participants?.participants) || !addressed.every((target) => participants.participants.some((item) => item.type === target.type && item.id === target.id))) throw new Error("Every watched person or agent id must be a channel participant");
  const page = await playbotInvoke("conversations:messages", { conversationId: channel.id, after: 0, limit: 1 });
  if (!Number.isInteger(page?.head) || page.head < 0) throw new Error("Playbot returned an unreadable channel head");
  const state = supervisionStateDir();
  const check = path.join(state, `${args.taskId}.check.sh`);
  const watchFile = channelWatchFile(state, args.taskId);
  if (fs.existsSync(check) || fs.existsSync(watchFile)) throw new Error(`Watcher check or channel watch state already exists for ${args.taskId}`);
  const script = `#!/usr/bin/env bash\n# Registered Playbot channel mention poll; generated by fm-playbot-lanes.mjs.\nset -u\nexport PLAYBOT_DESKTOP_DIR=${shellQuote(desktopDir())}\nexec ${shellQuote(process.execPath)} ${shellQuote(supervisionSelfScript())} channel-poll --state ${shellQuote(state)} --task ${shellQuote(args.taskId)}\n`;
  channelWatchSave(state, args.taskId, { version: 1, projectId: project.id, channelId: channel.id, addressed, allActivity: !args.firstmateAgentId, cursor: page.head, pending: [] });
  try {
    supervisionWriteCheck(state, args.taskId, script);
    const register = supervisionRegister(args.taskId, path.join(path.dirname(supervisionSelfScript()), "fm-check-register.sh"));
    if (!register.ok) throw new Error(register.detail);
  } catch (error) {
    fs.rmSync(check, { force: true });
    fs.rmSync(watchFile, { force: true });
    throw error;
  }
  return { taskId: args.taskId, channel: channel.id, cursor: page.head, check, armed: true, mode: args.firstmateAgentId ? "addressed" : "all-activity" };
}

function controllerRoot() {
  return canonicalPath(process.env.PLAYBOT_LANES_CONTROLLER_ROOT ?? process.cwd());
}

function laneRoutingVerdict(taskId, args, worker, workerProfile) {
  const root = controllerRoot();
  const config = path.join(root, "config", "crew-dispatch.json");
  try { fs.lstatSync(config); }
  catch (error) {
    if (error?.code === "ENOENT") return null;
    throw error;
  }
  const model = worker ? worker.execution_model : workerProfile?.executionModel;
  const effort = worker ? worker.execution_reasoning_level : workerProfile?.executionReasoningLevel;
  const command = [path.join(path.dirname(supervisionSelfScript()), "fm-routing-decision.py"), "launch",
    "--home", root, "--task", taskId, "--brief", path.join(root, "data", taskId, "brief.md"),
    "--config", config, "--record", path.join(root, "data", taskId, "routing-decision.json"), "--surface", "playbot"];
  if (model) command.push("--model", model);
  if (effort) command.push("--effort", effort);
  if (args.routingProvider) command.push("--provider", args.routingProvider);
  if (args.routingRule) command.push("--routing-rule", args.routingRule);
  if (args.routingCategory) command.push("--override-category", args.routingCategory);
  if (args.routingReason) command.push("--override-reason", args.routingReason);
  if (args.routingApproval) command.push("--approval-reason", args.routingApproval);
  const result = spawnSync("python3", command, { encoding: "utf8", timeout: 1000 });
  if (result.error || result.signal || result.status !== 0) {
    throw new Error(`firstmate task '${taskId}' routing launch refused: ${(result.stdout || result.stderr || result.error?.message || "validator failed").trim()}`);
  }
  const outcome = result.stdout.trim().replace(/^pass: /, "");
  const reason = outcome === "recorded-fallback"
    ? String(JSON.parse(fs.readFileSync(path.join(root, "data", taskId, "routing-decision.json"), "utf8")).selection_reason ?? "recorded resolver outcome").replace(/[\r\n\t]/g, " ")
    : null;
  return { outcome, reason };
}

function freshReaderCheck(message, overrideReason) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "fm-fresh-reader-"));
  const brief = path.join(dir, "brief.md");
  try {
    fs.writeFileSync(brief, message, { mode: 0o600 });
    const args = [path.join(path.dirname(supervisionSelfScript()), "fm-fresh-reader.py"), brief];
    if (overrideReason !== undefined) args.push("--override-reason", overrideReason);
    const result = spawnSync("python3", args, { env: { ...process.env, FM_HOME: controllerRoot() }, encoding: "utf8", timeout: 15_000 });
    if (result.status !== 0) throw new Error((result.stderr || result.error?.message || "fresh-reader check failed").trim());
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

function appDbPath() {
  return path.join(desktopDir(), "playbot.db");
}

function codexDbPath() {
  return path.join(harnessDir(), "state_5.sqlite");
}

function routesDir() {
  return path.join(stateDir(), "routes");
}

function callersDir() {
  return path.join(stateDir(), "callers");
}

function ensurePrivateDirs() {
  fs.mkdirSync(routesDir(), { recursive: true });
  fs.mkdirSync(callersDir(), { recursive: true });
}

function canonicalPath(value) {
  if (!value) return "";
  let result = path.resolve(String(value).replace(/^\\\\\?\\/, ""));
  try {
    result = fs.realpathSync.native(result);
  } catch {
    // Missing worktrees remain selectable by their persisted absolute path.
  }
  result = result.replace(/[\\/]+$/, "");
  return process.platform === "win32" ? result.toLowerCase() : result;
}

function nowIso() {
  return new Date().toISOString();
}

function safeId(value) {
  return String(value).replace(/[^A-Za-z0-9_.-]/g, "_").slice(0, 180);
}

function atomicWriteJson(file, value) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`;
  fs.writeFileSync(tmp, `${JSON.stringify(value, null, 2)}\n`, { encoding: "utf8", mode: 0o600 });
  fs.rmSync(file, { force: true });
  fs.renameSync(tmp, file);
}

function readJson(file, fallback = null) {
  try {
    return JSON.parse(fs.readFileSync(file, "utf8"));
  } catch {
    return fallback;
  }
}

const ROUTE_LOCK_WAIT = new Int32Array(new SharedArrayBuffer(4));
const ROUTE_LOCK_INCOMPLETE_MS = 2_000;
const RETIRABLE_THREAD_STATES = new Set(["ready"]);

function processStartIdentity(pid) {
  if (!Number.isSafeInteger(pid) || pid <= 0) return null;
  if (process.platform === "linux") {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, "utf8");
      const fields = stat.slice(stat.lastIndexOf(") ") + 2).trim().split(/\s+/);
      const started = fields[19];
      const boot = fs.readFileSync("/proc/sys/kernel/random/boot_id", "utf8").trim();
      return started && boot ? `linux:${boot}:${started}` : null;
    } catch {
      return null;
    }
  }
  if (process.platform !== "win32") {
    const command = process.platform === "darwin" ? "/bin/ps" : "ps";
    const result = spawnSync(command, ["-o", "lstart=", "-p", String(pid)], {
      encoding: "utf8",
      timeout: 1_000,
      env: { ...process.env, LC_ALL: "C", LANG: "C", TZ: "UTC" },
    });
    const started = result.status === 0 ? String(result.stdout ?? "").trim() : "";
    return started ? `${process.platform}-utc-c:${started}` : null;
  }
  const command = `(Get-Process -Id ${pid} -ErrorAction Stop).StartTime.ToUniversalTime().Ticks`;
  const result = spawnSync("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", command], { encoding: "utf8", timeout: 3_000, windowsHide: true });
  const started = result.status === 0 ? String(result.stdout ?? "").trim() : "";
  return /^\d+$/.test(started) ? `win32:${started}` : null;
}

function processStartIdentityProvesReuse(recorded, current) {
  if (!recorded || !current) return false;
  const recordedSeparator = recorded.indexOf(":");
  const currentSeparator = current.indexOf(":");
  if (recordedSeparator <= 0 || currentSeparator <= 0) return false;
  const recordedKind = recorded.slice(0, recordedSeparator);
  const currentKind = current.slice(0, currentSeparator);
  return recordedKind === currentKind && recorded !== current;
}

const ROUTE_PROCESS_START_IDENTITY = processStartIdentity(process.pid);

function processIsAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    if (error?.code === "ESRCH") return false;
    if (error?.code === "EPERM") return true;
    throw error;
  }
}

function routeLockOwnerName(owner) {
  const identity = Buffer.from(owner.identity ?? "unavailable", "utf8").toString("base64url");
  return `owner-${owner.pid}-${identity}-${owner.token}.json`;
}

function parseRouteLockOwner(name) {
  const match = String(name).match(/^owner-([1-9]\d*)-([A-Za-z0-9_-]+)-([0-9a-f]{32})\.json$/);
  if (!match) return null;
  const pid = Number(match[1]);
  if (!Number.isSafeInteger(pid)) return null;
  const encodedIdentity = Buffer.from(match[2], "base64url").toString("utf8");
  return { pid, identity: encodedIdentity === "unavailable" ? null : encodedIdentity, token: match[3], name };
}

function fsyncDirectory(directory) {
  if (process.platform === "win32") return;
  const descriptor = fs.openSync(directory, "r");
  try {
    fs.fsyncSync(descriptor);
  } finally {
    fs.closeSync(descriptor);
  }
}

function writeBufferFully(descriptor, buffer, position = null) {
  let offset = 0;
  while (offset < buffer.length) {
    const written = fs.writeSync(descriptor, buffer, offset, buffer.length - offset, position === null ? null : position + offset);
    if (!Number.isSafeInteger(written) || written <= 0) throw new Error("Durable write made no forward progress");
    offset += written;
  }
}

function createRouteLock(lock) {
  const owner = {
    pid: process.pid,
    identity: ROUTE_PROCESS_START_IDENTITY,
    token: crypto.randomBytes(16).toString("hex"),
  };
  owner.name = routeLockOwnerName(owner);
  const pendingPath = `${lock}.pending-${owner.token}`;
  const encoded = Buffer.from(`${JSON.stringify({ pid: owner.pid, identity: owner.identity, token: owner.token })}\n`, "utf8");
  let descriptor = null;
  try {
    descriptor = fs.openSync(pendingPath, "wx", 0o600);
    writeBufferFully(descriptor, encoded);
    fs.fsyncSync(descriptor);
    fs.closeSync(descriptor);
    descriptor = null;
    if (!fs.readFileSync(pendingPath).equals(encoded)) throw new Error("Durable lane route lock owner record could not be verified");
    fs.linkSync(pendingPath, lock);
    fs.unlinkSync(pendingPath);
    fsyncDirectory(path.dirname(lock));
    return { ...owner, lock };
  } catch (error) {
    if (descriptor !== null) fs.closeSync(descriptor);
    try {
      fs.unlinkSync(pendingPath);
    } catch (unlinkError) {
      if (unlinkError?.code !== "ENOENT") throw unlinkError;
    }
    throw error;
  }
}

function routeLockAcquisitionDbPath() {
  return path.join(stateDir(), ".routes-write-acquisition.sqlite");
}

function openRouteLockAcquisitionDb() {
  ensurePrivateDirs();
  const file = routeLockAcquisitionDbPath();
  const created = !fs.existsSync(file);
  const db = new DatabaseSync(file);
  try {
    db.exec("PRAGMA busy_timeout = 1000");
    db.exec("PRAGMA synchronous = FULL");
    db.exec(`
      CREATE TABLE IF NOT EXISTS route_lock_acquisition (
        name TEXT PRIMARY KEY,
        pid INTEGER NOT NULL,
        identity TEXT,
        token TEXT NOT NULL
      )
    `);
    fs.chmodSync(file, 0o600);
    if (created) fsyncDirectory(path.dirname(file));
    return db;
  } catch (error) {
    db.close();
    throw error;
  }
}

function routeLockOwnerIsRecoverable(owner) {
  if (!processIsAlive(owner.pid)) return true;
  return processStartIdentityProvesReuse(owner.identity, processStartIdentity(owner.pid));
}

function rollbackRouteLockAcquisition(db) {
  try {
    db.exec("ROLLBACK");
  } catch {
  }
}

function acquireRouteLockAcquisition(deadline) {
  const owner = {
    name: "routes",
    pid: process.pid,
    identity: ROUTE_PROCESS_START_IDENTITY,
    token: crypto.randomBytes(16).toString("hex"),
  };
  const db = openRouteLockAcquisitionDb();
  while (true) {
    let transaction = false;
    try {
      db.exec("BEGIN IMMEDIATE");
      transaction = true;
      const current = queryOne(db, "SELECT name, pid, identity, token FROM route_lock_acquisition WHERE name = ?", [owner.name]);
      if (current && !routeLockOwnerIsRecoverable(current)) {
        db.exec("ROLLBACK");
        transaction = false;
      } else {
        if (current) {
          const deleted = db.prepare(`
            DELETE FROM route_lock_acquisition
            WHERE name = ? AND pid = ? AND identity IS ? AND token = ?
          `).run(current.name, current.pid, current.identity, current.token);
          if (deleted.changes !== 1) {
            db.exec("ROLLBACK");
            transaction = false;
          }
        }
        if (transaction) {
          db.prepare("INSERT INTO route_lock_acquisition (name, pid, identity, token) VALUES (?, ?, ?, ?)")
            .run(owner.name, owner.pid, owner.identity, owner.token);
          db.exec("COMMIT");
          db.close();
          return owner;
        }
      }
    } catch (error) {
      if (transaction) rollbackRouteLockAcquisition(db);
      if (!String(error?.message ?? error).includes("database is locked")) {
        db.close();
        throw error;
      }
    }
    if (Date.now() >= deadline) {
      db.close();
      throw new Error(`Timed out waiting for durable lane route lock acquisition at ${routeLockAcquisitionDbPath()}`);
    }
    Atomics.wait(ROUTE_LOCK_WAIT, 0, 0, 20);
  }
}

function releaseRouteLockAcquisition(owner, deadline) {
  const db = openRouteLockAcquisitionDb();
  while (true) {
    let transaction = false;
    try {
      db.exec("BEGIN IMMEDIATE");
      transaction = true;
      const deleted = db.prepare(`
        DELETE FROM route_lock_acquisition
        WHERE name = ? AND pid = ? AND identity IS ? AND token = ?
      `).run(owner.name, owner.pid, owner.identity, owner.token);
      if (deleted.changes !== 1) throw new Error("Durable lane route acquisition ownership changed before release");
      db.exec("COMMIT");
      db.close();
      return;
    } catch (error) {
      if (transaction) rollbackRouteLockAcquisition(db);
      if (!String(error?.message ?? error).includes("database is locked") || Date.now() >= deadline) {
        db.close();
        throw error;
      }
    }
    Atomics.wait(ROUTE_LOCK_WAIT, 0, 0, 20);
  }
}

function withRouteLockAcquisition(deadline, action) {
  const owner = acquireRouteLockAcquisition(deadline);
  try {
    return action();
  } finally {
    releaseRouteLockAcquisition(owner, deadline);
  }
}

function parseRouteLockRecord(raw) {
  const legacy = raw.match(/^([1-9]\d*)\s*$/);
  if (legacy) return { pid: Number(legacy[1]), identity: null, token: null, legacy: true };
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!Number.isSafeInteger(parsed?.pid) || parsed.pid <= 0
    || (parsed.identity !== null && typeof parsed.identity !== "string")
    || !/^[0-9a-f]{32}$/.test(parsed?.token)) return null;
  return { pid: parsed.pid, identity: parsed.identity, token: parsed.token, legacy: false };
}

function recoverRouteLock(lock) {
  let stat;
  try {
    stat = fs.lstatSync(lock);
  } catch (error) {
    if (error?.code === "ENOENT") return true;
    throw error;
  }
  if (!stat.isDirectory()) {
    const raw = fs.readFileSync(lock, "utf8");
    const owner = parseRouteLockRecord(raw);
    if (!owner) throw new Error(`Durable lane route lock is unreadable: ${lock}`);
    if (processIsAlive(owner.pid)) {
      if (owner.legacy) return false;
      const identity = processStartIdentity(owner.pid);
      if (!processStartIdentityProvesReuse(owner.identity, identity)) return false;
    }
    if (fs.readFileSync(lock, "utf8") !== raw) return false;
    fs.unlinkSync(lock);
    return true;
  }
  const entries = fs.readdirSync(lock).sort();
  if (entries.length === 0) {
    if (Date.now() - stat.mtimeMs < ROUTE_LOCK_INCOMPLETE_MS) return false;
    try {
      fs.rmdirSync(lock);
      return true;
    } catch (error) {
      if (error?.code === "ENOENT") return true;
      if (error?.code === "ENOTEMPTY") return false;
      throw error;
    }
  }
  if (entries.length !== 1) throw new Error(`Durable lane route lock has ambiguous ownership: ${lock}`);
  const owner = parseRouteLockOwner(entries[0]);
  if (!owner) throw new Error(`Durable lane route lock has unreadable ownership: ${lock}`);
  if (processIsAlive(owner.pid)) {
    const identity = processStartIdentity(owner.pid);
    if (!processStartIdentityProvesReuse(owner.identity, identity)) return false;
  }
  if (fs.readdirSync(lock).join("\n") !== owner.name) return false;
  fs.unlinkSync(path.join(lock, owner.name));
  try {
    fs.rmdirSync(lock);
    return true;
  } catch (error) {
    if (error?.code === "ENOENT") return true;
    if (error?.code === "ENOTEMPTY") return false;
    throw error;
  }
}

function releaseRouteLock(owner) {
  let raw;
  try {
    raw = fs.readFileSync(owner.lock, "utf8");
  } catch (error) {
    if (error?.code === "ENOENT") throw new Error(`Durable lane route lock ownership disappeared before release: ${owner.lock}`);
    throw error;
  }
  const current = parseRouteLockRecord(raw);
  if (!current
    || current.pid !== owner.pid
    || current.identity !== owner.identity
    || current.token !== owner.token) {
    throw new Error(`Durable lane route lock ownership changed before release: ${owner.lock}`);
  }
  fs.unlinkSync(owner.lock);
}

function withRoutesLock(action) {
  ensurePrivateDirs();
  const lock = path.join(stateDir(), ".routes-write.lock");
  const deadline = Date.now() + 10_000;
  let owner = null;
  while (owner === null) {
    owner = withRouteLockAcquisition(deadline, () => {
      try {
        return createRouteLock(lock);
      } catch (error) {
        if (error?.code !== "EEXIST") throw error;
        if (!recoverRouteLock(lock)) return null;
        return createRouteLock(lock);
      }
    });
    if (owner === null) {
      if (Date.now() >= deadline) throw new Error(`Timed out waiting for durable lane route writes at ${lock}`);
      Atomics.wait(ROUTE_LOCK_WAIT, 0, 0, 20);
    }
  }
  try {
    return action();
  } finally {
    withRouteLockAcquisition(Date.now() + 10_000, () => releaseRouteLock(owner));
  }
}

function updateRouteFile(file, allowMissing, update) {
  return withRoutesLock(() => {
    const current = readJson(file);
    if (!current && !allowMissing) throw new Error(`Lane route is missing or unreadable: ${path.basename(file)}`);
    const next = update(current);
    if (next) atomicWriteJson(file, next);
    return next ?? current;
  });
}

function openDb(file) {
  if (!fs.existsSync(file)) throw new Error(`Playbot database not found: ${file}`);
  return new DatabaseSync(file, { readOnly: true });
}

function queryAll(db, sql, params = []) {
  return db.prepare(sql).all(...params);
}

function queryOne(db, sql, params = []) {
  return db.prepare(sql).get(...params) ?? null;
}

function threadRows() {
  const db = openDb(appDbPath());
  try {
    const columns = new Set(queryAll(db, "PRAGMA table_info(workspace_threads)").map((column) => column.name));
    const executionModel = columns.has("execution_model") ? "t.execution_model" : "NULL";
    const executionReasoningLevel = columns.has("execution_reasoning_level") ? "t.execution_reasoning_level" : "NULL";
    const ephemeral = columns.has("ephemeral") ? "t.ephemeral" : "0";
    return queryAll(db, `
      SELECT
        t.id AS thread_id,
        t.title,
        t.workspace_id,
        t.session_id,
        t.agent_status,
        t.pending_queue_json,
        t.has_unread,
        t.is_active,
        t.archived,
        t.approval_mode,
        t.plan_mode,
        ${ephemeral} AS ephemeral,
        ${executionModel} AS execution_model,
        ${executionReasoningLevel} AS execution_reasoning_level,
        t.last_user_activity_at,
        t.created_at,
        t.updated_at,
        w.project_id,
        w.name AS workspace_name,
        w.kind AS workspace_kind,
        w.is_selected AS workspace_selected,
        w.archive_state,
        p.name AS project_name
      FROM workspace_threads t
      JOIN workspaces w ON w.id = t.workspace_id
      JOIN projects p ON p.id = w.project_id
      ORDER BY t.updated_at DESC, t.position ASC, t.id ASC
    `);
  } finally {
    db.close();
  }
}

function topology() {
  const db = openDb(appDbPath());
  try {
    const projects = queryAll(db, `
      SELECT id, name, default_working_root_id, deletion_state, created_at, updated_at
      FROM projects
      WHERE deletion_state = 'active'
      ORDER BY updated_at DESC, id ASC
    `);
    const roots = queryAll(db, `
      SELECT
        pr.id AS project_root_id,
        pr.project_id,
        pr.position,
        r.id AS repository_id,
        r.name AS repository_name,
        r.path AS repository_path,
        r.default_branch
      FROM project_roots pr
      JOIN repositories r ON r.id = pr.repository_id
      ORDER BY pr.position ASC, pr.id ASC
    `);
    const workspaces = queryAll(db, `
      SELECT id, project_id, name, kind, is_selected, archive_state, created_at, updated_at
      FROM workspaces
      ORDER BY updated_at DESC, id ASC
    `);
    const workspaceRoots = queryAll(db, `
      SELECT workspace_id, project_root_id, path, branch
      FROM workspace_roots
      ORDER BY workspace_id ASC, project_root_id ASC
    `);
    return projects.map((project) => ({
      id: project.id,
      name: project.name,
      defaultWorkingRootId: project.default_working_root_id,
      roots: roots.filter((root) => root.project_id === project.id).map((root) => ({
        id: root.project_root_id,
        repositoryId: root.repository_id,
        repository: root.repository_name,
        path: root.repository_path,
        defaultBranch: root.default_branch,
      })),
      workspaces: workspaces.filter((workspace) => workspace.project_id === project.id).map((workspace) => ({
        id: workspace.id,
        name: workspace.name || (workspace.kind === "local" ? "Main" : workspace.id),
        kind: workspace.kind,
        selected: Boolean(workspace.is_selected),
        archiveState: workspace.archive_state,
        roots: workspaceRoots.filter((root) => root.workspace_id === workspace.id).map((root) => ({
          projectRootId: root.project_root_id,
          path: root.path,
          branch: root.branch,
        })),
      })),
    }));
  } finally {
    db.close();
  }
}

function projectPaths(project) {
  return new Set([
    ...project.roots.map((root) => canonicalPath(root.path)),
    ...project.workspaces.flatMap((workspace) => workspace.roots.map((root) => canonicalPath(root.path))),
  ].filter(Boolean));
}

function resolveProject(selector, projects = topology()) {
  if (!selector) throw new Error("project is required; use list_projects to choose an exact id, path, or unique name");
  const raw = String(selector).trim();
  const byId = projects.filter((project) => project.id === raw);
  if (byId.length === 1) return byId[0];
  const normalized = canonicalPath(raw);
  const byPath = projects.filter((project) => projectPaths(project).has(normalized));
  if (byPath.length === 1) return byPath[0];
  const byName = projects.filter((project) => project.name.toLowerCase() === raw.toLowerCase());
  if (byName.length === 1) return byName[0];
  if (byName.length > 1 || byPath.length > 1) {
    const matches = [...new Set([...byName, ...byPath].map((project) => `${project.id} (${[...projectPaths(project)][0] ?? "no path"})`))];
    throw new Error(`Ambiguous Playbot project '${raw}': ${matches.join(", ")}`);
  }
  throw new Error(`Playbot project not found: ${raw}`);
}

function resolveWorkspace(project, selector) {
  const active = project.workspaces.filter((workspace) => workspace.archiveState === "active");
  if (selector) {
    const raw = String(selector).trim();
    const normalized = canonicalPath(raw);
    const matches = active.filter((workspace) => workspace.id === raw
      || workspace.name.toLowerCase() === raw.toLowerCase()
      || workspace.roots.some((root) => canonicalPath(root.path) === normalized));
    if (matches.length === 1) return matches[0];
    if (matches.length > 1) throw new Error(`Ambiguous workspace '${raw}' in ${project.id}`);
    throw new Error(`Workspace not found in ${project.id}: ${raw}`);
  }
  if (active.length === 1) return active[0];
  const selected = active.filter((workspace) => workspace.selected);
  if (selected.length === 1) return selected[0];
  throw new Error(`Project ${project.id} has multiple active workspaces; provide workspace id or path`);
}

function resolveRetirementWorkspace(project, workspaceId) {
  const workspace = project.workspaces.find((candidate) => (
    candidate.archiveState === "active" && candidate.id === workspaceId
  ));
  if (workspace) return workspace;
  throw new Error(`retire_workspace requires an exact active workspace id returned by list_retirable_workspaces; no active workspace id matches '${workspaceId}'`);
}

function gitEnvironment() {
  const env = { ...process.env };
  const overrides = [
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_COMMON_DIR",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_NAMESPACE",
    "GIT_SHALLOW_FILE",
    "GIT_REPLACE_REF_BASE",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
  ];
  for (const name of overrides) delete env[name];
  for (const name of Object.keys(env)) {
    if (/^GIT_CONFIG_(?:KEY|VALUE)_\d+$/.test(name)) delete env[name];
  }
  return {
    ...env,
    GIT_GRAFT_FILE: process.platform === "win32" ? "NUL" : "/dev/null",
    GIT_NO_REPLACE_OBJECTS: "1",
    GIT_TERMINAL_PROMPT: "0",
  };
}

function git(root, args, options = {}) {
  const encoding = options.encoding ?? "utf8";
  const timeout = options.timeout;
  const result = spawnSync("git", ["-C", root, ...args], {
    encoding,
    env: options.env ?? gitEnvironment(),
    input: options.input,
    maxBuffer: 16 * 1024 * 1024,
    ...(timeout === undefined ? {} : { timeout }),
  });
  if (result.error?.code === "ETIMEDOUT") {
    throw new Error(`git ${args[0] ?? "operation"} timed out after ${timeout}ms`);
  }
  if (result.error) throw new Error(result.error.message);
  if (result.status !== 0) {
    const stderr = Buffer.isBuffer(result.stderr) ? result.stderr.toString("utf8") : String(result.stderr ?? "");
    const stdout = Buffer.isBuffer(result.stdout) ? result.stdout.toString("utf8") : String(result.stdout ?? "");
    throw new Error((stderr || stdout || `git exited ${result.status}`).trim());
  }
  return result.stdout;
}

// Every freshness Git call runs with lazy fetching disabled so a partial or
// promisor clone can never turn a read into an on-demand object download;
// a missing object is reported as the explicit remote-tip-absent result
// instead. Together with ls-remote as the only remote command, this keeps
// the freshness surface free of writes to any workspace repository.
function freshnessGitEnvironment() {
  return { ...gitEnvironment(), GIT_NO_LAZY_FETCH: "1" };
}

function freshnessGit(root, args, options = {}) {
  return git(root, args, { ...options, env: freshnessGitEnvironment() });
}

let resolvedRemoteGitTimeoutMs = null;

function remoteGitTimeoutMs() {
  if (resolvedRemoteGitTimeoutMs !== null) return resolvedRemoteGitTimeoutMs;
  const configured = process.env.PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS;
  let timeout = DEFAULT_REMOTE_GIT_TIMEOUT_MS;
  if (configured !== undefined) {
    if (!/^[1-9]\d*$/.test(configured)) {
      throw new Error("configuration error: PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS must be a positive integer");
    }
    timeout = Number(configured);
    if (!Number.isSafeInteger(timeout) || timeout > MAX_REMOTE_GIT_TIMEOUT_MS) {
      throw new Error(`configuration error: PLAYBOT_LANES_REMOTE_GIT_TIMEOUT_MS must not exceed ${MAX_REMOTE_GIT_TIMEOUT_MS}`);
    }
  }
  resolvedRemoteGitTimeoutMs = timeout;
  return timeout;
}

function redactUrlUserinfo(value) {
  return String(value).replace(/\b([a-z][a-z0-9+.-]*:\/\/)[^\s/@]+@/gi, "$1[redacted]@");
}

function remoteGit(root, args, options = {}) {
  try {
    return git(root, args, { ...options, env: freshnessGitEnvironment(), timeout: remoteGitTimeoutMs() });
  } catch (error) {
    throw new Error(redactUrlUserinfo(error instanceof Error ? error.message : String(error)));
  }
}

class LandingBranchUnresolvableError extends Error {
  constructor(cause) {
    super(cause instanceof Error ? cause.message : String(cause));
    this.name = "LandingBranchUnresolvableError";
  }
}

function freshnessBlockerCode(error) {
  return error instanceof LandingBranchUnresolvableError ? "landing-branch-unresolvable" : "freshness-unreadable";
}

function gitPathIdentity(value) {
  return process.platform === "win32" ? String(value).replaceAll("\\", "/") : String(value);
}

function stripTerminalLineEnding(value) {
  const text = String(value);
  if (text.endsWith("\r\n")) return text.slice(0, -2);
  return text.endsWith("\n") ? text.slice(0, -1) : text;
}

function pathPresence(value) {
  try {
    fs.lstatSync(value);
    return true;
  } catch (error) {
    if (error?.code === "ENOENT") return false;
    throw error;
  }
}

function prefixGitPath(prefix, value) {
  return prefix ? `${prefix}/${value}` : value;
}

function assertNoGitAncestryOverrides(root, runGit = git) {
  const commonDir = stripTerminalLineEnding(runGit(root, ["rev-parse", "--path-format=absolute", "--git-common-dir"]));
  const grafts = path.join(commonDir, "info", "grafts");
  if (pathPresence(grafts)) throw new Error(`Git graft metadata blocks retirement evidence: ${grafts}`);
  const replacementRefs = String(runGit(root, ["for-each-ref", "--format=%(refname)", "refs/replace/"]))
    .split(/\r?\n/)
    .filter(Boolean)
    .sort();
  if (replacementRefs.length > 0) {
    throw new Error(`Git replacement refs block retirement evidence: ${replacementRefs.join(", ")}`);
  }
}

function gitIndexWorktreeChanges(root) {
  const raw = git(root, ["ls-files", "--stage", "-z", "--"], { encoding: "buffer" });
  const changed = new Set();
  const filteredFiles = [];
  for (const record of raw.toString("utf8").split("\0")) {
    if (!record) continue;
    const separator = record.indexOf("\t");
    if (separator < 0) throw new Error("Git returned unreadable index-to-worktree evidence");
    const [mode, object, stage] = record.slice(0, separator).split(" ");
    if (!mode || !/^[0-9a-f]{40,64}$/i.test(object) || stage === undefined) throw new Error("Git returned unreadable index-to-worktree evidence");
    const file = gitPathIdentity(record.slice(separator + 1));
    if (stage !== "0") {
      changed.add(file);
      continue;
    }
    const worktreePath = path.join(root, file);
    let stat;
    try {
      stat = fs.lstatSync(worktreePath);
    } catch (error) {
      if (error?.code === "ENOENT") {
        if (mode !== "160000") changed.add(file);
        continue;
      }
      throw error;
    }
    if (mode === "100644" || mode === "100755") {
      if (!stat.isFile()) {
        changed.add(file);
        continue;
      }
      if (process.platform !== "win32" && ((stat.mode & 0o100) !== 0) !== (mode === "100755")) changed.add(file);
      filteredFiles.push({ file, object, worktreePath });
      continue;
    }
    if (mode === "120000") {
      let input;
      if (stat.isSymbolicLink()) input = fs.readlinkSync(worktreePath, { encoding: "buffer" });
      else if (stat.isFile()) input = fs.readFileSync(worktreePath);
      else {
        changed.add(file);
        continue;
      }
      const worktreeObject = stripTerminalLineEnding(git(root, ["hash-object", "--stdin"], { input }));
      if (worktreeObject !== object) changed.add(file);
      continue;
    }
    if (mode === "160000") {
      if (!stat.isDirectory()) {
        changed.add(file);
        continue;
      }
      if (fs.readdirSync(worktreePath).length === 0) continue;
      const worktreeObject = stripTerminalLineEnding(git(worktreePath, ["rev-parse", "--verify", "HEAD^{commit}"]));
      if (worktreeObject !== object) changed.add(file);
      continue;
    }
    throw new Error(`Git returned unsupported tracked mode ${mode} for ${file}`);
  }
  const ordinary = filteredFiles.filter((entry) => /^[A-Za-z0-9._/ -]+$/.test(entry.file));
  const ordinaryPaths = new Set(ordinary.map((entry) => entry.file));
  if (ordinary.length > 0) {
    const output = String(git(root, ["hash-object", "--filters", "--stdin-paths"], {
      input: `${ordinary.map((entry) => entry.file).join("\n")}\n`,
    })).trim().split(/\r?\n/);
    if (output.length !== ordinary.length || output.some((object) => !/^[0-9a-f]{40,64}$/i.test(object))) {
      throw new Error("Git returned unreadable filtered worktree-object evidence");
    }
    ordinary.forEach((entry, index) => {
      if (output[index] !== entry.object) changed.add(entry.file);
    });
  }
  for (const entry of filteredFiles.filter((candidate) => !ordinaryPaths.has(candidate.file))) {
    const input = fs.readFileSync(entry.worktreePath);
    const worktreeObject = stripTerminalLineEnding(git(root, ["hash-object", "--filters", `--path=${entry.file}`, "--stdin"], { input }));
    if (worktreeObject !== entry.object) changed.add(entry.file);
  }
  return [...changed].sort();
}

function shallowGitStatus(root) {
  const raw = git(root, [
    "-c", "core.untrackedCache=false",
    "-c", "core.fsmonitor=false",
    "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=traditional", "--ignore-submodules=none",
  ], { encoding: "buffer" });
  const records = raw.toString("utf8").split("\0");
  const tracked = new Set();
  const untracked = new Set();
  const ignored = new Set();
  for (let index = 0; index < records.length; index += 1) {
    const record = records[index];
    if (!record) continue;
    const status = record.slice(0, 2);
    const file = gitPathIdentity(record.slice(3));
    if (status === "??") {
      untracked.add(file);
      continue;
    }
    if (status === "!!") {
      ignored.add(file);
      continue;
    }
    tracked.add(file);
    if (status.includes("R") || status.includes("C")) {
      const prior = records[index + 1];
      if (prior) tracked.add(gitPathIdentity(prior));
      index += 1;
    }
  }
  gitIndexWorktreeChanges(root).forEach((file) => tracked.add(file));
  const trackedPaths = [...tracked].sort();
  return {
    trackedPaths,
    allowedTrackedChurnPaths: trackedPaths.filter((file) => isTrackedPlaybotChurn(file)),
    blockingTrackedPaths: trackedPaths.filter((file) => !isTrackedPlaybotChurn(file)),
    untrackedPaths: [...untracked].sort(),
    ignoredPaths: [...ignored].sort(),
  };
}

function gitIndexFlags(root) {
  const raw = git(root, ["ls-files", "-v", "-z", "--"], { encoding: "buffer" });
  const flagged = [];
  for (const record of raw.toString("utf8").split("\0")) {
    if (!record) continue;
    if (record.length < 3 || record[1] !== " ") throw new Error("Git returned unreadable index-flag evidence");
    const flag = record[0];
    const assumeUnchanged = /^[a-z]$/.test(flag);
    const skipWorktree = flag.toUpperCase() === "S";
    if (assumeUnchanged || skipWorktree) {
      flagged.push({
        path: gitPathIdentity(record.slice(2)),
        assumeUnchanged,
        skipWorktree,
      });
    }
  }
  return flagged.sort((left, right) => left.path.localeCompare(right.path));
}

function gitOperationState(root) {
  const markers = [
    { operation: "merge", marker: "MERGE_HEAD" },
    { operation: "rebase", marker: "rebase-merge" },
    { operation: "rebase", marker: "rebase-apply" },
    { operation: "cherry-pick", marker: "CHERRY_PICK_HEAD" },
    { operation: "cherry-pick-or-revert-sequence", marker: "sequencer" },
    { operation: "revert", marker: "REVERT_HEAD" },
  ];
  const active = [];
  for (const candidate of markers) {
    const markerPath = stripTerminalLineEnding(git(root, ["rev-parse", "--path-format=absolute", "--git-path", candidate.marker]));
    if (pathPresence(markerPath)) active.push(candidate);
  }
  return active;
}

function gitSubmodulePaths(root) {
  const raw = git(root, ["ls-files", "--stage", "-z", "--"], { encoding: "buffer" });
  const paths = [];
  for (const record of raw.toString("utf8").split("\0")) {
    if (!record) continue;
    const separator = record.indexOf("\t");
    if (separator < 0) throw new Error("Git returned unreadable staged-path evidence");
    const [mode, object, stage] = record.slice(0, separator).split(" ");
    if (!mode || !object || stage === undefined) throw new Error("Git returned unreadable staged-path evidence");
    if (mode === "160000" && stage === "0") paths.push(gitPathIdentity(record.slice(separator + 1)));
  }
  return [...new Set(paths)].sort();
}

function exactCommitSubject(root, commit, runGit = git) {
  const raw = runGit(root, ["show", "-s", "--encoding=UTF-8", "--format=format:%B%x00", commit], { encoding: "buffer" });
  if (raw.length === 0 || raw.at(-1) !== 0 || raw.subarray(0, -1).includes(0)) {
    throw new Error(`Git returned unreadable commit-subject evidence for ${commit}`);
  }
  const message = raw.subarray(0, -1);
  const lineEnd = message.indexOf(0x0a);
  return message.subarray(0, lineEnd < 0 ? message.length : lineEnd).toString("utf8");
}

function commitRecords(root, raw, label, runGit = git) {
  const commits = raw.toString("utf8").split("\0").filter(Boolean);
  if (commits.some((commit) => !/^[0-9a-f]{40,64}$/i.test(commit))) {
    throw new Error(`Git returned unreadable ${label} evidence`);
  }
  return commits.map((commit) => ({ commit, subject: exactCommitSubject(root, commit, runGit) }));
}

function repositoryPseudoObjectRecords(root) {
  const gitDir = stripTerminalLineEnding(git(root, ["rev-parse", "--path-format=absolute", "--git-dir"]));
  const records = [];
  for (const entry of fs.readdirSync(gitDir, { withFileTypes: true }).sort((left, right) => left.name.localeCompare(right.name))) {
    if (!entry.isFile() || entry.name === "HEAD" || entry.name === "FETCH_HEAD") continue;
    const raw = fs.readFileSync(path.join(gitDir, entry.name), "utf8");
    const objects = raw.split(/\r?\n/);
    if (objects.at(-1) === "") objects.pop();
    const strictPseudoObject = entry.name === "AUTO_MERGE" || /(?:^|_)(?:HEAD|AUTOSTASH)$/.test(entry.name);
    if (objects.length === 0 || objects.some((object) => !/^[0-9a-f]{40,64}$/i.test(object))) {
      if (strictPseudoObject) throw new Error(`Git returned unreadable persisted submodule ${entry.name} object evidence`);
      continue;
    }
    for (const object of objects) {
      const type = stripTerminalLineEnding(git(root, ["cat-file", "-t", object]));
      if (!new Set(["blob", "commit", "tag", "tree"]).has(type)) {
        throw new Error(`Git returned unreadable persisted submodule ${entry.name} object evidence`);
      }
      records.push({
        ref: entry.name,
        object,
        type,
        ...(type === "commit" ? { commit: object, subject: exactCommitSubject(root, object) } : {}),
      });
    }
  }
  const fetchHead = path.join(gitDir, "FETCH_HEAD");
  if (pathPresence(fetchHead)) {
    const rows = fs.readFileSync(fetchHead, "utf8").split(/\r?\n/);
    if (rows.at(-1) === "") rows.pop();
    if (rows.length === 0 || rows.some((row) => row.length === 0)) {
      throw new Error("Git returned unreadable persisted submodule FETCH_HEAD evidence");
    }
    for (const row of rows) {
      const firstTab = row.indexOf("\t");
      const secondTab = firstTab < 0 ? -1 : row.indexOf("\t", firstTab + 1);
      const candidate = firstTab < 0 ? "" : row.slice(0, firstTab);
      const disposition = secondTab < 0 ? null : row.slice(firstTab + 1, secondTab);
      if (!/^[0-9a-f]{40,64}$/i.test(candidate)
        || (disposition !== "" && disposition !== "not-for-merge")) {
        throw new Error("Git returned unreadable persisted submodule FETCH_HEAD evidence");
      }
      const commit = stripTerminalLineEnding(git(root, ["rev-parse", "--verify", `${candidate}^{commit}`]));
      records.push({ ref: "FETCH_HEAD", object: commit, type: "commit", commit, subject: exactCommitSubject(root, commit) });
    }
  }
  return [...new Map(records.map((entry) => [`${entry.ref}\0${entry.object}`, entry])).values()]
    .sort((left, right) => left.ref.localeCompare(right.ref) || left.object.localeCompare(right.object));
}

function persistedSubmoduleGitDirs(root) {
  const gitDir = stripTerminalLineEnding(git(root, ["rev-parse", "--path-format=absolute", "--git-dir"]));
  const modulesRoot = path.join(gitDir, "modules");
  if (!pathPresence(modulesRoot)) return { repositories: [], unreadable: [] };
  const repositories = [];
  const unreadable = [];
  const scan = (directory, logicalPrefix = "") => {
    let entries;
    try {
      entries = fs.readdirSync(directory, { withFileTypes: true });
    } catch (error) {
      unreadable.push({ path: logicalPrefix || ".", gitDir: directory, error: error instanceof Error ? error.message : String(error) });
      return;
    }
    for (const entry of entries) {
      const entryPath = path.join(directory, entry.name);
      const logicalPath = prefixGitPath(logicalPrefix, gitPathIdentity(entry.name));
      if (!entry.isDirectory()) {
        unreadable.push({ path: logicalPath, gitDir: entryPath, error: "unexpected non-directory entry in persisted submodule storage" });
        continue;
      }
      let isRepository;
      try {
        isRepository = pathPresence(path.join(entryPath, "HEAD"))
          && pathPresence(path.join(entryPath, "config"))
          && pathPresence(path.join(entryPath, "objects"));
      } catch (error) {
        unreadable.push({ path: logicalPath, gitDir: entryPath, error: error instanceof Error ? error.message : String(error) });
        continue;
      }
      if (!isRepository) {
        scan(entryPath, logicalPath);
        continue;
      }
      repositories.push({ path: logicalPath, gitDir: entryPath });
      const nestedModules = path.join(entryPath, "modules");
      try {
        if (pathPresence(nestedModules)) scan(nestedModules, logicalPath);
      } catch (error) {
        unreadable.push({ path: logicalPath, gitDir: nestedModules, error: error instanceof Error ? error.message : String(error) });
      }
    }
  };
  scan(modulesRoot);
  return { repositories, unreadable };
}

function remoteRefRows(root, remote) {
  const rows = String(git(root, ["ls-remote", "--refs", remote])).split(/\r?\n/).filter(Boolean).map((row) => {
    const separator = row.indexOf("\t");
    const object = separator < 0 ? "" : row.slice(0, separator);
    const ref = separator < 0 ? "" : row.slice(separator + 1);
    if (!/^[0-9a-f]{40,64}$/i.test(object) || !ref.startsWith("refs/") || ref.includes("\t")) {
      throw new Error(`remote ${remote} returned unreadable ref evidence`);
    }
    return { ref, object };
  });
  return rows.sort((left, right) => left.ref.localeCompare(right.ref) || left.object.localeCompare(right.object));
}

function localDisposableRefRows(root) {
  const rows = String(git(root, [
    "for-each-ref",
    "--format=%(refname)%09%(objectname)%09%(symref)",
    "refs/",
  ])).split(/\r?\n/).filter(Boolean).map((row) => {
    const [ref, object, symbolicTarget, ...extra] = row.split("\t");
    if (!ref.startsWith("refs/")
      || !/^[0-9a-f]{40,64}$/i.test(object)
      || (symbolicTarget && !symbolicTarget.startsWith("refs/"))
      || extra.length > 0) {
      throw new Error("Git returned unreadable local submodule ref evidence");
    }
    return { ref, object, symbolicTarget: symbolicTarget || null };
  }).filter((entry) => !entry.ref.startsWith("refs/remotes/"));
  return rows.sort((left, right) => (
    left.ref.localeCompare(right.ref)
      || left.object.localeCompare(right.object)
      || String(left.symbolicTarget).localeCompare(String(right.symbolicTarget))
  ));
}

function gitIndexHeadChanges(root) {
  const raw = git(root, [
    "diff", "--cached", "--name-only", "--no-renames", "--ignore-submodules=none", "-z", "HEAD", "--",
  ], { encoding: "buffer" });
  return [...new Set(raw.toString("utf8").split("\0").filter(Boolean).map(gitPathIdentity))].sort();
}

function freshRemoteCommitTips(root, remote) {
  const before = remoteRefRows(root, remote);
  for (let index = 0; index < before.length; index += 64) {
    git(root, [
      "fetch",
      "--quiet",
      "--no-tags",
      "--no-write-fetch-head",
      remote,
      ...before.slice(index, index + 64).map((entry) => entry.ref),
    ]);
  }
  const after = remoteRefRows(root, remote);
  if (JSON.stringify(before) !== JSON.stringify(after)) {
    throw new Error(`remote ${remote} refs changed during persisted submodule inspection`);
  }
  const commits = new Set();
  for (const entry of after) {
    git(root, ["cat-file", "-e", entry.object]);
    try {
      commits.add(stripTerminalLineEnding(git(root, ["rev-parse", "--verify", `${entry.object}^{commit}`])));
    } catch {
      continue;
    }
  }
  return {
    remote,
    remoteUrl: String(git(root, ["remote", "get-url", remote])).trim(),
    observedAt: nowIso(),
    refCount: after.length,
    refs: after,
    commits: [...commits].sort(),
  };
}

function commitPublished(root, commit, remoteTips) {
  if (remoteTips.length === 0) return false;
  const remaining = String(git(root, ["rev-list", "--max-count=1", "--stdin"], {
    input: `${commit}\n--not\n${remoteTips.join("\n")}\n`,
  })).trim();
  return remaining === "";
}

function publishedRemoteObjects(root, remoteEvidence) {
  const objects = new Set(remoteEvidence.flatMap((entry) => entry.refs.map((item) => item.object)));
  const tips = [...new Set(remoteEvidence.flatMap((entry) => entry.commits))].sort();
  if (tips.length === 0) return objects;
  const raw = String(git(root, ["rev-list", "--objects", "--no-object-names", "--stdin"], { input: `${tips.join("\n")}\n` }));
  for (const object of raw.split(/\r?\n/).filter(Boolean)) {
    if (!/^[0-9a-f]{40,64}$/i.test(object)) throw new Error("Git returned unreadable remote object publication evidence");
    objects.add(object);
  }
  return objects;
}

function persistedSubmoduleState(root) {
  const discovered = persistedSubmoduleGitDirs(root);
  const repositories = [];
  const unreadable = [...discovered.unreadable];
  for (const repository of discovered.repositories) {
    try {
      assertNoGitAncestryOverrides(repository.gitDir);
      const head = {
        commit: stripTerminalLineEnding(git(repository.gitDir, ["rev-parse", "--verify", "HEAD^{commit}"])),
        subject: exactCommitSubject(repository.gitDir, "HEAD"),
      };
      const historyCandidates = commitRecords(
        repository.gitDir,
        git(repository.gitDir, ["log", "-z", "--format=%H", "--all", "--reflog", "HEAD"], { encoding: "buffer" }),
        "persisted submodule history",
      );
      const pseudoObjects = repositoryPseudoObjectRecords(repository.gitDir);
      const pseudoRefs = pseudoObjects.filter((entry) => entry.type === "commit");
      const candidates = [...new Map(
        [...historyCandidates, ...pseudoRefs].map((entry) => [entry.commit, { commit: entry.commit, subject: entry.subject }]),
      ).values()];
      let stashCommit = null;
      try {
        stashCommit = stripTerminalLineEnding(git(repository.gitDir, ["rev-parse", "--verify", "refs/stash^{commit}"]));
      } catch {
        stashCommit = null;
      }
      const remoteEvidence = [];
      const publicationProblems = [];
      const remotes = String(git(repository.gitDir, ["remote"])).split(/\r?\n/).map((item) => item.trim()).filter(Boolean);
      if (remotes.length === 0) publicationProblems.push("persisted submodule repository has no configured remote");
      for (const remote of remotes) {
        try {
          remoteEvidence.push(freshRemoteCommitTips(repository.gitDir, remote));
        } catch (error) {
          publicationProblems.push(`remote ${remote}: ${error instanceof Error ? error.message : String(error)}`);
        }
      }
      const remoteTips = [...new Set(remoteEvidence.flatMap((entry) => entry.commits))].sort();
      const remoteObjects = publishedRemoteObjects(repository.gitDir, remoteEvidence);
      const localOnlyCommits = candidates.filter((entry) => !commitPublished(repository.gitDir, entry.commit, remoteTips));
      const localOnlyPseudoRefs = pseudoRefs.filter((entry) => !commitPublished(repository.gitDir, entry.commit, remoteTips));
      const localOnlyPseudoObjects = pseudoObjects.filter((entry) => !remoteObjects.has(entry.object));
      const localRefs = localDisposableRefRows(repository.gitDir);
      const publishedRefs = new Set(remoteEvidence.flatMap((entry) => entry.refs.map((item) => `${item.ref}\0${item.object}`)));
      const localOnlyRefs = localRefs.filter((entry) => (
        entry.symbolicTarget !== null || !publishedRefs.has(`${entry.ref}\0${entry.object}`)
      ));
      const stagedPaths = gitIndexHeadChanges(repository.gitDir);
      const indexFlags = gitIndexFlags(repository.gitDir);
      const operations = gitOperationState(repository.gitDir);
      repositories.push({
        ...repository,
        head,
        stashCommit,
        localOnlyCommits,
        localOnlyPseudoRefs,
        localOnlyPseudoObjects,
        localOnlyRefs,
        stagedPaths,
        indexFlags,
        operations,
        publicationEvidence: {
          candidateCommitCount: candidates.length,
          excludedRefNamespaces: ["refs/remotes/"],
          localRefs,
          pseudoRefs,
          pseudoObjects,
          remoteTips,
          remotes: remoteEvidence,
          problems: publicationProblems,
        },
      });
    } catch (error) {
      unreadable.push({ ...repository, error: error instanceof Error ? error.message : String(error) });
    }
  }
  return { repositories, unreadable };
}

function workspaceGitStatus(root, prefix = "", visited = new Set()) {
  const canonicalRoot = canonicalPath(root);
  if (visited.has(canonicalRoot)) throw new Error(`recursive submodule path resolves to an already inspected repository: ${canonicalRoot}`);
  visited.add(canonicalRoot);
  assertNoGitAncestryOverrides(root);
  const shallow = shallowGitStatus(root);
  const tracked = new Set(shallow.trackedPaths.map((file) => prefixGitPath(prefix, file)));
  const untracked = new Set(shallow.untrackedPaths.map((file) => prefixGitPath(prefix, file)));
  const ignored = new Set(shallow.ignoredPaths.map((file) => prefixGitPath(prefix, file)));
  const indexFlags = gitIndexFlags(root).map((entry) => ({ ...entry, path: prefixGitPath(prefix, entry.path) }));
  const operations = gitOperationState(root).map((entry) => ({ ...entry, repositoryPath: prefix || "." }));
  const submodules = [];
  const unreadableSubmodules = [];
  const persistedSubmodules = persistedSubmoduleState(root);
  for (const relativePath of gitSubmodulePaths(root)) {
    const nestedPrefix = prefixGitPath(prefix, relativePath);
    const nestedRoot = path.resolve(root, relativePath);
    if (!pathPresence(nestedRoot)) continue;
    let entries;
    try {
      entries = fs.readdirSync(nestedRoot);
    } catch (error) {
      unreadableSubmodules.push({ path: nestedPrefix, error: error instanceof Error ? error.message : String(error) });
      continue;
    }
    if (entries.length === 0) continue;
    try {
      const nestedTop = canonicalPath(stripTerminalLineEnding(git(nestedRoot, ["rev-parse", "--show-toplevel"])));
      if (nestedTop !== canonicalPath(nestedRoot)) throw new Error(`path resolves inside Git worktree ${nestedTop} instead of naming it exactly`);
      const nested = workspaceGitStatus(nestedRoot, nestedPrefix, visited);
      nested.trackedPaths.forEach((file) => tracked.add(file));
      nested.untrackedPaths.forEach((file) => untracked.add(file));
      nested.ignoredPaths.forEach((file) => ignored.add(file));
      indexFlags.push(...nested.indexFlags);
      operations.push(...nested.operations);
      submodules.push({ path: nestedPrefix, inspected: true }, ...nested.submodules);
      unreadableSubmodules.push(...nested.unreadableSubmodules);
    } catch (error) {
      unreadableSubmodules.push({ path: nestedPrefix, error: error instanceof Error ? error.message : String(error) });
    }
  }
  visited.delete(canonicalRoot);
  const trackedPaths = [...tracked].sort();
  return {
    trackedPaths,
    allowedTrackedChurnPaths: trackedPaths.filter((file) => isTrackedPlaybotChurn(file)),
    blockingTrackedPaths: trackedPaths.filter((file) => !isTrackedPlaybotChurn(file)),
    untrackedPaths: [...untracked].sort(),
    ignoredPaths: [...ignored].sort(),
    indexFlags: indexFlags.sort((left, right) => left.path.localeCompare(right.path)),
    operations,
    submodules,
    persistedSubmodules: persistedSubmodules.repositories,
    unreadableSubmodules: [...unreadableSubmodules, ...persistedSubmodules.unreadable],
  };
}

// landingOptions.localLanding is set only for retirement of a project whose
// firstmate registry posture is local-only: such a project lands by advancing
// the landing branch in its configured main clone without pushing, so that
// local branch, not the lagging remote, is the landing evidence. An explicit
// refs/remotes/<remote>/<branch> name still selects remote evidence.
function landingRemote(root, landingBranch, landingOptions = {}) {
  const requested = String(landingBranch ?? "").trim();
  if (!requested) throw new Error("landingBranch is required and must name the branch this workspace lands on");
  const local = landingOptions.localLanding && !requested.startsWith("refs/remotes/");
  if (!local) remoteGitTimeoutMs();
  let tip;
  try {
    tip = local ? landingLocalTip(landingOptions, requested) : landingRemoteTip(root, requested);
  } catch (error) {
    throw new LandingBranchUnresolvableError(error);
  }
  const { commit } = tip;
  const localObject = stripTerminalLineEnding(freshnessGit(root, ["cat-file", "--batch-check=%(objectname) %(objecttype)"], { input: `${commit}\n` }));
  const presentLocally = localObject.toLowerCase() === `${commit.toLowerCase()} commit`;
  if (!presentLocally && localObject.toLowerCase() !== `${commit.toLowerCase()} missing`) {
    throw new Error(`local repository returned unreadable evidence for remote commit ${commit}`);
  }
  return { requested, ...tip, presentLocally };
}

function landingRemoteTip(root, requested) {
  const remotes = String(freshnessGit(root, ["remote"])).split(/\r?\n/).map((item) => item.trim()).filter(Boolean);
  let remote = null;
  let branch = requested.replace(/^refs\/heads\//, "");
  const remoteRefMatch = requested.match(/^refs\/remotes\/([^/]+)\/(.+)$/);
  if (remoteRefMatch) {
    if (!remotes.includes(remoteRefMatch[1])) {
      throw new Error(`landing branch ${requested} names unconfigured remote ${remoteRefMatch[1]}`);
    }
    [, remote, branch] = remoteRefMatch;
  } else {
    const slash = branch.indexOf("/");
    const prefix = slash > 0 ? branch.slice(0, slash) : "";
    if (prefix && remotes.includes(prefix)) {
      throw new Error(`landing branch ${requested} is ambiguous because ${prefix} is a configured remote; use refs/remotes/${prefix}/${branch.slice(slash + 1)} to name the remote branch explicitly`);
    }
  }
  freshnessGit(root, ["check-ref-format", "--branch", branch]);
  if (!remote) {
    const localRef = `refs/heads/${branch}`;
    const upstream = String(freshnessGit(root, [
      "for-each-ref",
      "--format=%(refname)%09%(upstream:remotename)%09%(upstream:remoteref)",
      localRef,
    ]))
      .split(/\r?\n/)
      .filter(Boolean)
      .map((row) => row.split("\t"))
      .find(([ref]) => ref === localRef);
    const upstreamRemote = upstream?.[1] ?? "";
    const upstreamRef = upstream?.[2] ?? "";
    if (upstreamRemote || upstreamRef) {
      if (!upstreamRemote || !upstreamRef?.startsWith("refs/heads/")) {
        throw new Error(`landing branch ${requested} has an unreadable upstream binding`);
      }
      if (!remotes.includes(upstreamRemote)) {
        throw new Error(`landing branch ${requested} has an upstream binding without a readable remote`);
      }
      remote = upstreamRemote;
    } else if (remotes.length === 1) {
      [remote] = remotes;
    } else if (remotes.length === 0) {
      throw new Error(`landing branch ${requested} has no remote from which to obtain current evidence`);
    } else {
      throw new Error(`landing branch ${requested} has no upstream and this repository has multiple remotes; name it as refs/remotes/<remote>/${branch}`);
    }
  }
  const remoteRef = `refs/heads/${branch}`;
  const observedAt = nowIso();
  // Freshness obtains remote evidence only through ls-remote and performs no repository writes.
  const rows = String(remoteGit(root, ["ls-remote", "--exit-code", remote, remoteRef])).trim().split(/\r?\n/).filter(Boolean);
  if (rows.length !== 1) throw new Error(`remote ${remote} did not resolve exactly one ${remoteRef}`);
  const [commit, resolvedRef] = rows[0].split(/\s+/);
  if (!/^[0-9a-f]{40,64}$/i.test(commit) || resolvedRef !== remoteRef) {
    throw new Error(`remote ${remote} returned unreadable evidence for ${remoteRef}`);
  }
  return { remote, branch, remoteRef, commit, observedAt };
}

function landingLocalTip(landingOptions, requested) {
  const mainClone = canonicalPath(landingOptions.mainClone ?? "");
  if (!mainClone) throw new Error(`landing branch ${requested} has no configured main clone from which to read local landing evidence`);
  const branch = requested.replace(/^refs\/heads\//, "");
  freshnessGit(mainClone, ["check-ref-format", "--branch", branch]);
  const localRef = `refs/heads/${branch}`;
  const observedAt = nowIso();
  let commit;
  try {
    commit = stripTerminalLineEnding(freshnessGit(mainClone, ["rev-parse", "--verify", "--end-of-options", `${localRef}^{commit}`]));
  } catch (error) {
    throw new Error(`local landing branch ${localRef} does not resolve in main clone ${mainClone}: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (!/^[0-9a-f]{40,64}$/i.test(commit)) throw new Error(`main clone ${mainClone} returned unreadable evidence for ${localRef}`);
  return {
    evidence: "local-branch",
    remote: null,
    branch,
    remoteRef: null,
    localRef,
    mainClone,
    registry: landingOptions.registry ?? null,
    commit,
    observedAt,
  };
}

function aheadCommits(root, landingCommit, headCommit) {
  const raw = freshnessGit(root, ["log", "-z", "--format=%H", `${landingCommit}..${headCommit}`], { encoding: "buffer" });
  return commitRecords(root, raw, "ahead-commit", freshnessGit);
}

// A FrogPile-style project squash-merges each feat/fix PR into its landing
// branch, so the workspace's own commits never become ancestors of it. A
// merged PR is then the landing evidence: GitHub lists the PRs containing the
// workspace HEAD, and one counts only when it merged into the requested
// landing branch of the remote's own repository and its final head is the
// workspace HEAD, or is present locally and contains HEAD, so no local commit
// follows what merged. Any lookup failure leaves the commits unlanded.
function githubRepository(url) {
  const match = /^(?:https:\/\/(?:[^@/]+@)?github\.com\/|ssh:\/\/git@github\.com\/|git@github\.com:)([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+?)(?:\.git)?\/?$/.exec(String(url ?? "").trim());
  return match ? `${match[1]}/${match[2]}` : null;
}

function remoteGithubRepository(root, remote) {
  if (!remote) return null;
  try {
    return githubRepository(stripTerminalLineEnding(freshnessGit(root, ["config", "--get", `remote.${remote}.url`])));
  } catch {
    return null;
  }
}

function pullRequestsContainingCommit(repository, commit) {
  const lookup = spawnSync("gh-axi", [
    "api", `repos/${repository}/commits/${commit}/pulls?per_page=100`,
    "--jq", "[.[]|{number,url:.html_url,mergedAt:.merged_at,base:.base.ref,baseRepository:.base.repo.full_name,head:.head.sha}]|@base64",
  ], { encoding: "utf8", timeout: remoteGitTimeoutMs() });
  if (lookup.error || lookup.status !== 0) {
    const detail = String(lookup.error?.message ?? `${lookup.stderr ?? ""}\n${lookup.stdout ?? ""}`).split(/\r?\n/).map((line) => line.trim()).find(Boolean);
    const unknownCommit = /validation error|no commit found/i.test(`${lookup.stdout ?? ""}\n${lookup.stderr ?? ""}`);
    throw new Error(`GitHub pull request lookup for HEAD ${commit} failed (${detail ?? "no output"}; exit ${lookup.status})${unknownCommit ? "; GitHub does not have this commit, so no pull request can contain it" : ""}`);
  }
  const encoded = /^  body: ([A-Za-z0-9+/=]+)$/m.exec(lookup.stdout ?? "")?.[1];
  if (!encoded || !/\n  truncated: false(?:\n|$)/.test(lookup.stdout)) throw new Error("GitHub returned incomplete pull request evidence");
  const pulls = JSON.parse(Buffer.from(encoded, "base64").toString("utf8"));
  if (!Array.isArray(pulls)) throw new Error("GitHub returned unreadable pull request evidence");
  return pulls;
}

function headContainedIn(root, headCommit, prHead) {
  try {
    const object = stripTerminalLineEnding(freshnessGit(root, ["cat-file", "--batch-check=%(objecttype)"], { input: `${prHead}\n` }));
    if (object !== "commit") return false;
    freshnessGit(root, ["merge-base", "--is-ancestor", headCommit, prHead]);
    return true;
  } catch {
    return false;
  }
}

function mergedPullRequestLanding(root, freshness, landingOptions = {}) {
  const landing = freshness.landingBranchTip;
  const headCommit = freshness.head.commit;
  let remote = landing.remote;
  if (!remote) {
    // A local-only registry posture reads a local branch that can lag origin;
    // when the project also lands through PRs, origin's branch is current.
    try {
      const originTip = landingRemoteTip(root, landing.requested);
      remote = originTip.remote;
      const present = stripTerminalLineEnding(freshnessGit(root, ["cat-file", "--batch-check=%(objecttype)"], { input: `${originTip.commit}\n` })) === "commit";
      if (present && aheadCommits(root, originTip.commit, headCommit).length === 0) {
        return { landed: true, evidence: "remote-branch", remote: originTip.remote, remoteRef: originTip.remoteRef, commit: originTip.commit, observedAt: originTip.observedAt };
      }
    } catch (error) {
      return { landed: false, reason: `origin's landing branch is unreadable: ${error instanceof Error ? error.message : String(error)}` };
    }
  }
  const repository = remoteGithubRepository(root, remote);
  if (!repository) return { landed: false, reason: `remote ${remote ?? "<none>"} is not a GitHub repository` };
  let pulls;
  try {
    pulls = pullRequestsContainingCommit(repository, headCommit);
  } catch (error) {
    return { landed: false, repository, reason: error instanceof Error ? error.message : String(error) };
  }
  const branch = landing.branch ?? landing.requested.replace(/^refs\/heads\//, "");
  const merged = pulls.filter((pull) => pull?.mergedAt && pull.base === branch
    && String(pull.baseRepository ?? "").toLowerCase() === repository.toLowerCase()
    && /^[0-9a-f]{40,64}$/i.test(String(pull.head ?? "")));
  for (const pull of merged) {
    const relation = pull.head.toLowerCase() === headCommit.toLowerCase() ? "head"
      : headContainedIn(root, headCommit, pull.head) ? "contained" : null;
    if (relation) {
      return {
        landed: true,
        evidence: "merged-pull-request",
        repository,
        pullRequest: { number: pull.number, url: pull.url, mergedAt: pull.mergedAt, base: pull.base, head: pull.head, relation },
        observedAt: nowIso(),
      };
    }
  }
  return {
    landed: false,
    repository,
    reason: merged.length > 0
      ? `merged pull request(s) ${merged.map((pull) => `#${pull.number}`).join(", ")} into ${branch} do not end at or locally contain HEAD ${headCommit}`
      : `no merged pull request into ${branch} contains HEAD ${headCommit}`,
  };
}

function explicitLandingBranch(tool, value) {
  const landingBranch = typeof value === "string" ? value.trim() : "";
  if (!landingBranch) throw new Error(`${tool} requires an explicit landingBranch`);
  return landingBranch;
}

// A lane's delivery mode decides which landing path owns it: fm-merge-local.sh
// only ever advances mode=local-only lanes, leaving no-mistakes and direct-PR
// lanes to their existing pipelines. There is no safe default to fall back to,
// so an absent or unrecognized mode refuses instead of guessing one.
const LANE_DELIVERY_MODES = ["no-mistakes", "direct-PR", "local-only"];

function explicitLaneMode(tool, value) {
  const mode = typeof value === "string" ? value.trim() : "";
  if (!mode) throw new Error(`${tool} requires an explicit mode (one of ${LANE_DELIVERY_MODES.join(", ")}) to record a firstmate lane task identity`);
  if (!LANE_DELIVERY_MODES.includes(mode)) throw new Error(`${tool} mode must be one of ${LANE_DELIVERY_MODES.join(", ")} (got '${mode}')`);
  return mode;
}

function parkedLandingTargets(args, projects) {
  const hasProject = args.project !== undefined;
  const hasLandingBranch = args.landingBranch !== undefined;
  const hasLandingBranches = args.landingBranches !== undefined;
  if (hasProject) {
    if (typeof args.project !== "string" || !args.project.trim()) {
      throw new Error("list_parked_threads project must be an explicit id, path, or unique name when provided");
    }
    if (hasLandingBranches) {
      throw new Error("list_parked_threads landingBranches is only valid when project is omitted");
    }
    const project = resolveProject(args.project, projects);
    return {
      project,
      landingBranches: new Map([[project.id, explicitLandingBranch("list_parked_threads", args.landingBranch)]]),
    };
  }
  if (hasLandingBranch) {
    throw new Error("list_parked_threads landingBranch is only valid with an explicit project; use landingBranches for global scope");
  }
  if (!hasLandingBranches) return { project: null, landingBranches: new Map() };
  if (!args.landingBranches || typeof args.landingBranches !== "object" || Array.isArray(args.landingBranches)) {
    throw new Error("list_parked_threads landingBranches must map project selectors to explicit landing branches");
  }
  const landingBranches = new Map();
  for (const [selector, value] of Object.entries(args.landingBranches)) {
    const project = resolveProject(selector, projects);
    if (landingBranches.has(project.id)) {
      throw new Error(`list_parked_threads landingBranches names project ${project.id} more than once`);
    }
    landingBranches.set(project.id, explicitLandingBranch(`list_parked_threads landingBranches.${selector}`, value));
  }
  return { project: null, landingBranches };
}

function explicitWorkspaceSelector(tool, value) {
  const workspace = String(value ?? "").trim();
  if (!workspace) throw new Error(`${tool} requires an explicit workspace selector by id, path, or name`);
  return workspace;
}

function projectAwareWorkspaceRoot(project, workspaceRoot, runGit = git) {
  const worktreePath = canonicalPath(workspaceRoot.path);
  if (!worktreePath) throw new Error("workspace root path is empty");
  if (!pathPresence(worktreePath)) throw new Error(`workspace root is missing: ${worktreePath}`);
  const top = canonicalPath(stripTerminalLineEnding(runGit(worktreePath, ["rev-parse", "--show-toplevel"])));
  if (top !== worktreePath) throw new Error(`path resolves inside Git worktree ${top} instead of naming it exactly`);
  const projectRoot = project.roots.find((candidate) => candidate.id === workspaceRoot.projectRootId);
  if (!projectRoot?.path) throw new Error(`project root ${workspaceRoot.projectRootId} is missing`);
  const workspaceCommonDir = canonicalPath(stripTerminalLineEnding(runGit(worktreePath, ["rev-parse", "--path-format=absolute", "--git-common-dir"])));
  const projectCommonDir = canonicalPath(stripTerminalLineEnding(runGit(projectRoot.path, ["rev-parse", "--path-format=absolute", "--git-common-dir"])));
  if (workspaceCommonDir !== projectCommonDir) {
    throw new Error(`workspace root repository does not match project root ${workspaceRoot.projectRootId}`);
  }
  return { worktreePath, projectRoot };
}

function rootFreshnessAtPath(worktreePath, landingBranch, landingOptions = {}, recordedHead = null) {
  const shallow = stripTerminalLineEnding(freshnessGit(worktreePath, ["rev-parse", "--is-shallow-repository"]));
  if (shallow === "true") throw new Error("repository is shallow; complete ancestry is required for workspace freshness");
  if (shallow !== "false") throw new Error("Git returned unreadable shallow-repository evidence");
  const headCommit = String(freshnessGit(worktreePath, ["rev-parse", "--verify", `${recordedHead ?? "HEAD"}^{commit}`])).trim();
  const head = {
    commit: headCommit,
    subject: exactCommitSubject(worktreePath, headCommit, freshnessGit),
  };
  const landing = landingRemote(worktreePath, landingBranch, landingOptions);
  if (!landing.presentLocally) {
    return {
      worktreePath,
      head,
      landingBranch: landing.requested,
      landingBranchTip: landing,
      relation: "behind-or-diverged",
      distanceKnown: false,
      commitsAhead: null,
      commitsBehind: null,
      current: false,
      headIsCleanFastForwardOfLandingTip: false,
      unlandedCommits: null,
    };
  }
  assertNoGitAncestryOverrides(worktreePath, freshnessGit);
  const counts = String(freshnessGit(worktreePath, ["rev-list", "--left-right", "--count", `${landing.commit}...${head.commit}`])).trim().split(/\s+/);
  if (counts.length !== 2 || counts.some((count) => !/^\d+$/.test(count))) {
    throw new Error("Git returned unreadable ahead/behind counts");
  }
  const commitsBehind = Number(counts[0]);
  const commitsAhead = Number(counts[1]);
  const unlandedCommits = aheadCommits(worktreePath, landing.commit, headCommit);
  if (unlandedCommits.length !== commitsAhead) {
    throw new Error(`Git returned ${commitsAhead} ahead commit(s) but ${unlandedCommits.length} unlanded commit record(s)`);
  }
  return {
    worktreePath,
    head,
    landingBranch: landing.requested,
    landingBranchTip: landing,
    relation: commitsBehind === 0 ? (commitsAhead === 0 ? "equal" : "ahead") : (commitsAhead === 0 ? "behind" : "diverged"),
    distanceKnown: true,
    commitsAhead,
    commitsBehind,
    current: commitsBehind === 0,
    headIsCleanFastForwardOfLandingTip: commitsBehind === 0,
    unlandedCommits,
  };
}

function rootFreshness(project, workspaceRoot, landingBranch, landingOptions = {}) {
  const { worktreePath, projectRoot } = projectAwareWorkspaceRoot(project, workspaceRoot, freshnessGit);
  return rootFreshnessAtPath(worktreePath, landingBranch, { ...landingOptions, mainClone: projectRoot.path });
}

function workspaceFreshnessReading(project, workspace, landingBranch, roots) {
  return {
    workspace: {
      id: workspace.id,
      name: workspace.name,
      kind: workspace.kind,
      projectId: project.id,
      project: project.name,
    },
    landingBranch,
    current: roots.length > 0 && roots.every((root) => root?.current === true),
    roots,
  };
}

function workspaceRootCoverage(project, workspace) {
  const expected = new Set(project.roots.map((root) => root.id));
  const counts = new Map();
  for (const root of workspace.roots) {
    counts.set(root.projectRootId, (counts.get(root.projectRootId) ?? 0) + 1);
  }
  const missingProjectRootIds = [...expected].filter((id) => !counts.has(id)).sort();
  const extraProjectRootIds = [...counts.keys()].filter((id) => !expected.has(id)).sort();
  const duplicateProjectRootIds = [...counts.entries()]
    .filter(([, count]) => count > 1)
    .map(([id]) => id)
    .sort();
  const problems = [];
  if (missingProjectRootIds.length > 0) problems.push(`missing project root id(s): ${missingProjectRootIds.join(", ")}`);
  if (extraProjectRootIds.length > 0) problems.push(`extra project root id(s): ${extraProjectRootIds.join(", ")}`);
  if (duplicateProjectRootIds.length > 0) problems.push(`duplicate project root id(s): ${duplicateProjectRootIds.join(", ")}`);
  return {
    complete: problems.length === 0,
    missingProjectRootIds,
    extraProjectRootIds,
    duplicateProjectRootIds,
    message: problems.length === 0 ? null : `workspace ${workspace.id} root coverage mismatch: ${problems.join("; ")}`,
  };
}

function workspaceRootCoverageBlocker(coverage) {
  return {
    code: "workspace-root-mismatch",
    message: coverage.message,
    missingProjectRootIds: coverage.missingProjectRootIds,
    extraProjectRootIds: coverage.extraProjectRootIds,
    duplicateProjectRootIds: coverage.duplicateProjectRootIds,
  };
}

function workspaceFreshness(project, workspace, landingBranch, landingOptions = {}) {
  const coverage = workspaceRootCoverage(project, workspace);
  if (!coverage.complete) throw new Error(coverage.message);
  if (workspace.roots.length === 0) throw new Error(`workspace ${workspace.id} has no persisted workspace roots`);
  const roots = workspace.roots.map((root) => {
    try {
      return { projectRootId: root.projectRootId, ...rootFreshness(project, root, landingBranch, landingOptions) };
    } catch (error) {
      const message = `freshness is unreadable for workspace ${workspace.id} root ${root.projectRootId}: ${error instanceof Error ? error.message : String(error)}`;
      throw error instanceof LandingBranchUnresolvableError ? new LandingBranchUnresolvableError(message) : new Error(message);
    }
  });
  return workspaceFreshnessReading(project, workspace, landingBranch, roots);
}

let resolvedWorkspaceRootsSettleTimeoutMs = null;

function workspaceRootsSettleTimeoutMs() {
  if (resolvedWorkspaceRootsSettleTimeoutMs !== null) return resolvedWorkspaceRootsSettleTimeoutMs;
  const configured = process.env.PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS;
  let timeout = DEFAULT_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS;
  if (configured !== undefined) {
    if (!/^[1-9]\d*$/.test(configured)) {
      throw new Error("configuration error: PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS must be a positive integer");
    }
    timeout = Number(configured);
    if (!Number.isSafeInteger(timeout) || timeout > MAX_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS) {
      throw new Error(`configuration error: PLAYBOT_LANES_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS must not exceed ${MAX_WORKSPACE_ROOTS_SETTLE_TIMEOUT_MS}`);
    }
  }
  resolvedWorkspaceRootsSettleTimeoutMs = timeout;
  return timeout;
}

// The one shape unpersisted roots can take: rows that have not arrived yet.
// An extra or duplicated project root is registered evidence that disagrees
// with the project, and no amount of waiting turns that into a pass.
function workspaceRootsNotRegisteredYet(coverage) {
  return coverage.missingProjectRootIds.length > 0
    && coverage.extraProjectRootIds.length === 0
    && coverage.duplicateProjectRootIds.length === 0;
}

function settlePause(ms) {
  return new Promise((resolve) => { setTimeout(resolve, ms); });
}

// A settle record exists only when a re-read was actually attempted, so its
// absence is what says the first read answered and nothing waited. The gate is
// attempts rather than completed reads because an attempt that throws while
// resolving is still a wait the caller has to be told about; reads stays the
// reported count of readings that produced a verdict.
function settleRecord(attempts, reads, startedAt, timeoutMs, outcome) {
  if (attempts < 2) return null;
  return { reads, waitedMs: Date.now() - startedAt, timeoutMs, outcome };
}

// Shared bounded re-read for a workspace THIS call just created. Every verdict
// returned here comes from a real topology read; the loop decides only whether
// to read again, never what the answer is. Nothing but the not-yet-registered
// coverage shape is retried, and the caller-supplied-workspace paths never come
// through here at all, so an existing workspace is never waited on.
async function createdWorkspaceRootsRead(projectId, workspaceId, timeoutMs) {
  const startedAt = Date.now();
  let attempts = 0;
  let reads = 0;
  for (;;) {
    let project;
    let workspace;
    let coverage;
    attempts += 1;
    try {
      project = resolveProject(projectId, topology());
      workspace = resolveWorkspace(project, workspaceId);
      reads += 1;
      coverage = workspaceRootCoverage(project, workspace);
    } catch (error) {
      return {
        project: null,
        workspace: null,
        coverage: null,
        error: error instanceof Error ? error.message : String(error),
        settle: settleRecord(attempts, reads, startedAt, timeoutMs, "unreadable"),
      };
    }
    const waitedMs = Date.now() - startedAt;
    const unregistered = workspaceRootsNotRegisteredYet(coverage);
    if (unregistered && waitedMs < timeoutMs) {
      await settlePause(WORKSPACE_ROOTS_SETTLE_POLL_INTERVAL_MS);
      continue;
    }
    return {
      project,
      workspace,
      coverage,
      error: null,
      settle: settleRecord(attempts, reads, startedAt, timeoutMs, unregistered ? "unregistered" : "registered"),
    };
  }
}

// Freshness for a workspace THIS call just created, built on the shared settle
// read above.
async function createdWorkspaceFreshness(projectId, workspaceId, landingBranch, timeoutMs) {
  const read = await createdWorkspaceRootsRead(projectId, workspaceId, timeoutMs);
  if (read.error) return { ok: false, error: read.error, settle: read.settle };
  try {
    return { ok: true, freshness: workspaceFreshness(read.project, read.workspace, landingBranch), settle: read.settle };
  } catch (error) {
    return { ok: false, error: error instanceof Error ? error.message : String(error), settle: read.settle };
  }
}

// Playbot's new mode/from launch schema is documented only as the quick
// strategy's single-root provisioning, so a workspace it creates for a
// multi-root project is confirmed to cover every project root exactly once
// rather than trusted on name alone - independent of Playbot version, and not
// gated to the verified engine-readiness check.
async function verifyCreatedWorkspaceRootCoverage(projectId, workspaceId, timeoutMs, { threadId } = {}) {
  const read = await createdWorkspaceRootsRead(projectId, workspaceId, timeoutMs);
  const createdDescription = threadId
    ? `Workspace ${workspaceId} and chat ${threadId} were created`
    : `Workspace ${workspaceId} was created`;
  if (read.error) {
    throw new Error(`${createdDescription}, but its project root coverage could not be confirmed: ${read.error}`);
  }
  if (!read.coverage.complete) {
    throw new Error(`${createdDescription}, but its project root coverage is incomplete: ${read.coverage.message}`);
  }
}

function createdWorkspaceSettleReport(settle) {
  return {
    waitedMs: settle.waitedMs,
    reads: settle.reads,
    timeoutMs: settle.timeoutMs,
    outcome: settle.outcome,
    note: "Playbot had not registered the created workspace's roots on the first read; dispatch re-read until they appeared.",
  };
}

function gitWorktreePaths(projectRootPath) {
  return git(projectRootPath, ["worktree", "list", "--porcelain", "-z"], { encoding: "buffer" })
    .toString("utf8")
    .split("\0")
    .filter((field) => field.startsWith("worktree "))
    .map((field) => canonicalPath(field.slice("worktree ".length)));
}

function gitWorktreeEntries(projectRootPath) {
  const entries = [];
  let current = null;
  for (const field of git(projectRootPath, ["worktree", "list", "--porcelain", "-z"], { encoding: "buffer" }).toString("utf8").split("\0")) {
    if (field.startsWith("worktree ")) {
      current = { path: canonicalPath(field.slice("worktree ".length)), head: null, branch: null, detached: false };
      entries.push(current);
    } else if (current && field.startsWith("HEAD ")) {
      current.head = field.slice("HEAD ".length);
    } else if (current && field.startsWith("branch ")) {
      current.branch = field.slice("branch ".length);
    } else if (current && field === "detached") {
      current.detached = true;
    }
  }
  return entries;
}

function playbotAddonPath(file) {
  return String(file).startsWith(PLAYBOT_ADDON_PREFIX);
}

function discardableIgnoredKind(file) {
  if (String(file).startsWith(PLAYBOT_NATIVE_ADDON_PREFIX)) return "playbot-native-addon";
  return String(file).split("/").slice(0, -1).some((segment) => DISCARDABLE_IGNORED_CACHE_SEGMENTS.has(segment)) ? "build-cache" : null;
}

const FILE_SHA256_CACHE_LIMIT = 4096;
const fileSha256Cache = new Map();

function fileSha256(file) {
  const stat = fs.statSync(file, { bigint: true });
  const key = `${file}\0${stat.dev}\0${stat.ino}\0${stat.size}\0${stat.mtimeNs}\0${stat.ctimeNs}`;
  const cached = fileSha256Cache.get(key);
  if (cached) return cached;
  const digest = crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex");
  if (fileSha256Cache.size >= FILE_SHA256_CACHE_LIMIT) fileSha256Cache.clear();
  fileSha256Cache.set(key, digest);
  return digest;
}

// Playbot injects the same addon files into every workspace of a project,
// including the configured main clone, so a workspace copy that is byte-identical
// to the main clone's copy is proven to be Playbot's own injection.
function nativeAddonIdentity(worktreePath, mainCloneTop, file) {
  if (file.endsWith("/")) return "directory-entry";
  if (!mainCloneTop) return "main-clone-unavailable";
  try {
    const workspaceStat = fs.lstatSync(path.join(worktreePath, file));
    const mainPath = path.join(mainCloneTop, file);
    if (!pathPresence(mainPath)) return "absent-from-main-clone";
    const mainStat = fs.lstatSync(mainPath);
    if (!workspaceStat.isFile() || !mainStat.isFile()) return "not-a-regular-file";
    if (workspaceStat.size !== mainStat.size) return "differs-from-main-clone";
    return fileSha256(path.join(worktreePath, file)) === fileSha256(mainPath) ? "matches-main-clone" : "differs-from-main-clone";
  } catch (error) {
    return `unreadable: ${error instanceof Error ? error.message : String(error)}`;
  }
}

function injectedAddonEntry(worktreePath, mainCloneTop, file) {
  if (!playbotAddonPath(file)) return null;
  const identity = nativeAddonIdentity(worktreePath, mainCloneTop, file);
  return PLAYBOT_INJECTED_ADDON_SET.has(file) || identity === "matches-main-clone"
    ? { path: file, kind: "playbot-addon", identity }
    : null;
}

function classifyUntrackedPaths(worktreePath, mainCloneTop, untrackedPaths) {
  const discardable = [];
  const blocking = [];
  for (const file of untrackedPaths) {
    const injected = injectedAddonEntry(worktreePath, mainCloneTop, file);
    if (injected) discardable.push(injected);
    else blocking.push(file);
  }
  return { discardable, blocking };
}

function classifyIgnoredPaths(worktreePath, mainCloneTop, ignoredPaths) {
  const discardable = [];
  const blocking = [];
  for (const file of ignoredPaths) {
    const kind = discardableIgnoredKind(file);
    if (kind === "playbot-native-addon") {
      discardable.push({ path: file, kind, identity: nativeAddonIdentity(worktreePath, mainCloneTop, file) });
      continue;
    }
    if (kind) {
      discardable.push({ path: file, kind });
      continue;
    }
    const injected = injectedAddonEntry(worktreePath, mainCloneTop, file);
    if (injected) discardable.push(injected);
    else blocking.push(file);
  }
  return { discardable, blocking };
}

function playbotWorktreeStorage() {
  return canonicalPath(path.join(desktopDir(), "worktrees"));
}

function pathStrictlyInside(parent, child) {
  const relative = path.relative(parent, child);
  return relative !== "" && !relative.startsWith("..") && !path.isAbsolute(relative);
}

// An orphaned workspace root is a directory whose Git metadata is gone: its
// .git entry is absent or a gitdir file naming a directory that no longer
// exists, and Git itself finds no repository there. A real .git directory, a
// live gitdir target, or an enclosing repository is never an orphan.
function orphanGitMetadata(rootPath) {
  const dotGit = path.join(rootPath, ".git");
  let metadata;
  let stat = null;
  try {
    stat = fs.lstatSync(dotGit);
  } catch (error) {
    if (error?.code !== "ENOENT") throw error;
  }
  if (!stat) {
    metadata = { kind: "absent" };
  } else if (stat.isFile()) {
    const firstLine = fs.readFileSync(dotGit, "utf8").split(/\r?\n/, 1)[0];
    const match = firstLine.match(/^gitdir: (.+)$/);
    if (!match) return null;
    const target = path.resolve(rootPath, match[1]);
    if (pathPresence(target)) return null;
    metadata = { kind: "dangling-gitdir-file", target };
  } else {
    return null;
  }
  try {
    git(rootPath, ["rev-parse", "--git-dir"]);
    return null;
  } catch {
    return metadata;
  }
}

// A deterministic inventory of an orphaned directory's contents. Symlinks are
// recorded, never followed. Public responses sample these entries and retain
// the complete path list in private evidence. The fingerprint binds the root and every entry's
// type, path, inode, size, and change and modification times so replacement or
// mutation between inspection and deletion is refused.
function orphanDirectoryInventory(rootPath) {
  const rootStat = fs.lstatSync(rootPath, { bigint: true });
  const entries = [];
  const walk = (directory, prefix) => {
    const children = fs.readdirSync(directory, { withFileTypes: true }).sort((left, right) => (left.name < right.name ? -1 : left.name > right.name ? 1 : 0));
    for (const child of children) {
      const relative = prefix ? `${prefix}/${child.name}` : child.name;
      const absolute = path.join(directory, child.name);
      const stat = fs.lstatSync(absolute, { bigint: true });
      if (stat.isDirectory()) {
        entries.push({ path: `${relative}/`, type: "directory", dev: stat.dev, ino: stat.ino, size: 0n, ctimeNs: stat.ctimeNs, mtimeNs: stat.mtimeNs });
        walk(absolute, relative);
      } else {
        entries.push({ path: relative, type: stat.isSymbolicLink() ? "symlink" : stat.isFile() ? "file" : "other", dev: stat.dev, ino: stat.ino, size: stat.size, ctimeNs: stat.ctimeNs, mtimeNs: stat.mtimeNs });
      }
    }
  };
  walk(rootPath, "");
  const hash = crypto.createHash("sha256");
  hash.update(`root\0${rootStat.dev}\0${rootStat.ino}\0${rootStat.ctimeNs}\0${rootStat.mtimeNs}\n`);
  for (const entry of entries) hash.update(`${entry.type}\0${entry.path}\0${entry.dev}\0${entry.ino}\0${entry.size}\0${entry.ctimeNs}\0${entry.mtimeNs}\n`);
  const content = entries.filter((entry) => entry.type !== "directory" && entry.path !== ".git");
  const cachePaths = content.filter((entry) => discardableIgnoredKind(entry.path)).map((entry) => entry.path);
  const otherPaths = content.filter((entry) => !discardableIgnoredKind(entry.path)).map((entry) => entry.path);
  return {
    fingerprint: `sha256:${hash.digest("hex")}`,
    entryCount: entries.length,
    fileCount: content.length,
    byteCount: Number(content.reduce((total, entry) => total + entry.size, 0n)),
    cachePaths,
    otherPaths,
    entries: entries.map((entry) => ({ path: entry.path, type: entry.type, bytes: Number(entry.size) })),
  };
}

const RETIREMENT_PATH_SAMPLE_LIMIT = 50;
const RETIREMENT_INVENTORY_BUFFER_BYTES = 64 * 1024;

// Full path evidence lives in a private, content-addressed JSONL file. Responses
// carry counts and samples, while the destructive recheck hashes the entire
// freshly derived sorted inventory and verifies the saved file before IPC.
function retirementPathInventory(root) {
  const paths = [...new Set([
    ...(root.orphan?.inventory?.entries?.map((entry) => entry.path) ?? []),
    ...(root.tracked?.paths ?? []), ...(root.untrackedPaths ?? []), ...(root.ignoredPaths ?? []),
  ])].sort();
  const hash = crypto.createHash("sha256");
  for (const file of paths) hash.update(`${JSON.stringify(file)}\n`);
  const sha256 = hash.digest("hex");
  const rootKey = crypto.createHash("sha256").update(root.path).digest("hex");
  const directory = path.join(stateDir(), "retirement-inventories");
  return { paths, sha256, directory, file: path.join(directory, `${rootKey}-${sha256}.jsonl`), receipt: path.join(directory, `${rootKey}.json`) };
}

function retirementPathInventoryFileMatches(file, sha256) {
  let stat;
  try {
    stat = fs.lstatSync(file);
  } catch (error) {
    if (error?.code === "ENOENT") return false;
    throw error;
  }
  if (!stat.isFile() || stat.isSymbolicLink()) throw new Error(`path inventory evidence is not a regular file: ${file}`);
  const fd = fs.openSync(file, "r");
  const hash = crypto.createHash("sha256");
  const buffer = Buffer.alloc(RETIREMENT_INVENTORY_BUFFER_BYTES);
  try {
    let length;
    while ((length = fs.readSync(fd, buffer, 0, buffer.length, null)) > 0) hash.update(buffer.subarray(0, length));
  } finally {
    fs.closeSync(fd);
  }
  return hash.digest("hex") === sha256;
}

function writeRetirementPathInventoryFile(inventory) {
  fs.mkdirSync(inventory.directory, { recursive: true, mode: 0o700 });
  if (retirementPathInventoryFileMatches(inventory.file, inventory.sha256)) return false;
  const temporary = `${inventory.file}.${process.pid}.${crypto.randomBytes(8).toString("hex")}.tmp`;
  const fd = fs.openSync(temporary, "wx", 0o600);
  try {
    const chunks = [];
    let pending = 0;
    for (const file of inventory.paths) {
      const line = Buffer.from(`${JSON.stringify(file)}\n`, "utf8");
      chunks.push(line);
      pending += line.length;
      if (pending >= RETIREMENT_INVENTORY_BUFFER_BYTES) {
        writeBufferFully(fd, Buffer.concat(chunks, pending));
        chunks.length = 0;
        pending = 0;
      }
    }
    if (pending > 0) writeBufferFully(fd, Buffer.concat(chunks, pending));
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
  fs.renameSync(temporary, inventory.file);
  return true;
}

function referencedRetirementInventories(value, found = new Set()) {
  if (Array.isArray(value)) {
    for (const entry of value) referencedRetirementInventories(entry, found);
  } else if (value && typeof value === "object") {
    for (const [name, entry] of Object.entries(value)) {
      if (name === "pathEvidence" && typeof entry?.file === "string") found.add(path.basename(entry.file));
      referencedRetirementInventories(entry, found);
    }
  }
  return found;
}

const RETIREMENT_INVENTORY_FILE = /^[0-9a-f]{64}-[0-9a-f]{64}\.jsonl$/;
const RETIREMENT_RECEIPT_FILE = /^[0-9a-f]{64}\.json$/;

// Superseded inventories are removed only when neither a latest per-root
// receipt nor any retirement audit record names them. An unreadable receipt or
// audit keeps every inventory.
function pruneRetirementPathInventories() {
  return withRoutesLock(() => {
    const directory = path.join(stateDir(), "retirement-inventories");
    let names;
    try {
      names = fs.readdirSync(directory);
    } catch (error) {
      if (error?.code === "ENOENT") return [];
      throw error;
    }
    const referenced = new Set();
    for (const name of names.filter((entry) => RETIREMENT_RECEIPT_FILE.test(entry))) {
      const receipt = readJson(path.join(directory, name));
      if (!receipt || typeof receipt.file !== "string") return [];
      referenced.add(path.basename(receipt.file));
    }
    let audit = "";
    try {
      audit = fs.readFileSync(retirementAuditPath(), "utf8");
    } catch (error) {
      if (error?.code !== "ENOENT") return [];
    }
    if (audit && !audit.endsWith("\n")) return [];
    for (const line of audit.split("\n").slice(0, -1)) {
      try {
        referencedRetirementInventories(JSON.parse(line), referenced);
      } catch {
        return [];
      }
    }
    const removed = [];
    for (const name of names) {
      if (!RETIREMENT_INVENTORY_FILE.test(name) || referenced.has(name)) continue;
      const file = path.join(directory, name);
      const stat = fs.lstatSync(file, { throwIfNoEntry: false });
      if (!stat?.isFile() || stat.isSymbolicLink()) continue;
      fs.rmSync(file, { force: true });
      removed.push(file);
    }
    return removed;
  });
}

// A concurrent listing may prune an inventory between its publication and the
// audit append, so every audited inventory is re-verified or rewritten after it.
function retainAuditedPathInventories(inspection) {
  const problems = [];
  for (const root of inspection.roots) {
    try {
      withRoutesLock(() => writeRetirementPathInventoryFile(retirementPathInventory(root)));
    } catch (error) {
      problems.push(`Audited path inventory for ${root.path} could not be retained: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  return problems;
}

function publishRetirementPathInventory(root) {
  const inventory = retirementPathInventory(root);
  const evidence = {
    root: root.path, file: inventory.file, sha256: inventory.sha256, pathCount: inventory.paths.length,
    counts: {
      tracked: root.tracked?.paths?.length ?? 0,
      trackedChurn: root.tracked?.allowedChurnPaths?.length ?? 0,
      blockingTracked: root.tracked?.blockingPaths?.length ?? 0,
      playbotAddon: [...(root.untrackedPaths ?? []), ...(root.ignoredPaths ?? [])].filter(playbotAddonPath).length,
      untracked: root.untrackedPaths?.length ?? 0,
      ignored: root.ignoredPaths?.length ?? 0,
      discardableUntracked: root.discardableUntrackedPaths?.length ?? 0,
      blockingUntracked: root.blockingUntrackedPaths?.length ?? 0,
      orphanFiles: root.orphan?.inventory?.fileCount ?? 0,
      orphanBuildCaches: root.orphan?.inventory?.buildCacheFileCount ?? 0,
      orphanOtherFiles: root.orphan?.inventory?.otherFileCount ?? 0,
    },
    sample: inventory.paths.slice(0, RETIREMENT_PATH_SAMPLE_LIMIT),
    truncated: inventory.paths.length > RETIREMENT_PATH_SAMPLE_LIMIT,
    fingerprint: root.orphan?.inventory?.fingerprint ?? null,
  };
  return withRoutesLock(() => {
    writeRetirementPathInventoryFile(inventory);
    atomicWriteJson(inventory.receipt, evidence);
    return evidence;
  });
}

function verifyRetirementPathInventory(root) {
  const inventory = retirementPathInventory(root);
  const receipt = readJson(inventory.receipt);
  if (!receipt && !root.orphan?.directoryPresent && inventory.paths.length <= RETIREMENT_PATH_SAMPLE_LIMIT) return;
  if (!receipt || receipt.root !== root.path || receipt.sha256 !== inventory.sha256 || receipt.file !== inventory.file
    || receipt.fingerprint !== (root.orphan?.inventory?.fingerprint ?? null)) {
    throw new Error(`complete path inventory changed or is unavailable for ${root.path}; run list_retirable_workspaces again`);
  }
  if (!retirementPathInventoryFileMatches(inventory.file, inventory.sha256)) {
    throw new Error(`complete path inventory evidence was modified: ${inventory.file}`);
  }
}

function boundedRetirementPaths(value, key = "") {
  if (Array.isArray(value)) {
    const paths = key === "paths" || key === "entries" || /Paths$/.test(key) || key === "removedFiles";
    return (paths ? value.slice(0, RETIREMENT_PATH_SAMPLE_LIMIT) : value).map((entry) => boundedRetirementPaths(entry));
  }
  if (!value || typeof value !== "object") return value;
  return Object.fromEntries(Object.entries(value).map(([name, entry]) => [name, boundedRetirementPaths(entry, name)]));
}

function publicRetirementEvidence(inspection) {
  const roots = inspection.roots.map((root) => ({ ...root, pathEvidence: publishRetirementPathInventory(root) }));
  const pathSummary = { pathCount: 0, counts: {} };
  for (const root of roots) {
    pathSummary.pathCount += root.pathEvidence.pathCount;
    for (const [kind, count] of Object.entries(root.pathEvidence.counts)) pathSummary.counts[kind] = (pathSummary.counts[kind] ?? 0) + count;
  }
  return boundedRetirementPaths({ ...inspection, roots, pathSummary });
}

function publicOrphanInventory(inventory) {
  return {
    fingerprint: inventory.fingerprint,
    entries: inventory.entries,
    entryCount: inventory.entryCount,
    fileCount: inventory.fileCount,
    byteCount: inventory.byteCount,
    buildCacheFileCount: inventory.cachePaths.length,
    otherFileCount: inventory.otherPaths.length,
    paths: [...inventory.cachePaths, ...inventory.otherPaths].sort(),
    buildCachePaths: inventory.cachePaths,
    otherPaths: inventory.otherPaths,
    otherPathsSample: inventory.otherPaths.slice(0, 50),
    otherPathsSampleTruncated: inventory.otherPaths.length > 50,
  };
}

// Playbot's own workspace:delete removes a worktree by looking up the root's
// BRANCH in the repository's worktree list, not by path. For an orphaned root
// that lookup must find nothing, or Playbot would force-remove whichever other
// worktree has that branch checked out. A missing directory Git still
// registers keeps its recorded HEAD reachable until Playbot prunes it, so that
// HEAD must be proven landed or its ahead commits named like any other root's.
function inspectOrphanedRoot(result, projectRoot, rootPath, workspaceRoot, directoryPresent, metadata, landingBranch, readFreshness, landingOptions) {
  const entries = gitWorktreeEntries(projectRoot.path);
  const registration = entries.find((entry) => entry.path === rootPath);
  const registered = Boolean(registration);
  result.gitRegistration = { projectRootPath: canonicalPath(projectRoot.path), registered };
  result.orphan = { directoryPresent, gitMetadata: metadata, registered, recordedHead: null, inventory: null, storage: null };
  if (directoryPresent) result.orphan.inventory = publicOrphanInventory(orphanDirectoryInventory(rootPath));
  if (directoryPresent && registered) {
    result.blockers.push({ code: "git-unreadable", message: `Workspace root ${rootPath} has no readable Git metadata but is still registered as a Git worktree` });
    return result;
  }
  const branchRef = workspaceRoot.branch ? `refs/heads/${workspaceRoot.branch}` : null;
  const owners = branchRef ? entries.filter((entry) => entry.path !== rootPath && entry.branch === branchRef).map((entry) => entry.path) : [];
  if (owners.length > 0) {
    result.blockers.push({
      code: "orphan-branch-checked-out",
      message: `Orphaned root branch ${workspaceRoot.branch} is checked out in another worktree that Playbot's branch-keyed deletion would remove: ${owners.join(", ")}`,
      worktrees: owners,
    });
  }
  if (readFreshness) prunableRegistrationBlockers(result, projectRoot, entries, rootPath, landingBranch, landingOptions);
  if (!directoryPresent) {
    if (registered && readFreshness) inspectRegisteredMissingHead(result, projectRoot, registration, landingBranch, landingOptions);
    return result;
  }
  const storage = playbotWorktreeStorage();
  result.orphan.storage = { root: storage, inside: pathStrictlyInside(storage, rootPath) };
  if (!result.orphan.storage.inside) {
    result.blockers.push({
      code: "orphan-outside-playbot-storage",
      message: `Orphaned directory ${rootPath} is outside Playbot's worktree storage ${storage}, so retirement will not remove it`,
    });
    return result;
  }
  const inventory = result.orphan.inventory;
  if (inventory.fileCount > 0) {
    result.blockers.push({
      code: "orphaned-files",
      message: `Orphaned directory ${rootPath} holds ${inventory.fileCount} file(s) that Git can no longer account for; discarding them needs an explicit recorded authorization`,
      directory: rootPath,
      inventory: result.orphan.inventory,
    });
  }
  return result;
}

// When Playbot cannot find an orphaned root through Git it prunes the whole
// repository's stale registrations, which drops every other missing detached
// worktree's recorded HEAD. Each must be proven landed first.
function prunableRegistrationBlockers(result, projectRoot, entries, rootPath, landingBranch, landingOptions) {
  const mainClone = canonicalPath(projectRoot.path);
  const unproven = [];
  for (const entry of entries) {
    if (entry.path === rootPath || !entry.detached || pathPresence(entry.path)) continue;
    try {
      if (!/^[0-9a-f]{40,64}$/i.test(entry.head ?? "")) throw new Error("Git records no readable HEAD");
      const reading = rootFreshnessAtPath(mainClone, landingBranch, { ...landingOptions, mainClone }, entry.head);
      if (!reading.distanceKnown) {
        unproven.push({ path: entry.path, head: entry.head, reason: `landing tip ${reading.landingBranchTip.commit} is not present locally` });
      } else if (reading.unlandedCommits.length > 0) {
        unproven.push({ path: entry.path, head: entry.head, reason: `${reading.unlandedCommits.length} commit(s) are ahead of ${landingBranch}`, commits: reading.unlandedCommits });
      }
    } catch (error) {
      unproven.push({ path: entry.path, head: entry.head, reason: error instanceof Error ? error.message : String(error) });
    }
  }
  result.prunableRegistrations = unproven;
  if (unproven.length > 0) {
    const discardable = unproven.every((entry) => Array.isArray(entry.commits));
    result.blockers.push({
      code: "prune-would-drop-unlanded-head",
      message: `Retiring this orphaned root lets Playbot prune ${unproven.length} other missing detached worktree registration(s) whose recorded HEAD is not proven landed; retire those workspaces first${discardable ? " or name every commit they hold in the discard authorization" : ""}: ${unproven.map((entry) => `${entry.path} (${entry.reason})`).join("; ")}`,
      worktrees: unproven,
      commits: unproven.flatMap((entry) => entry.commits ?? []),
      discardable,
    });
  }
}

function inspectRegisteredMissingHead(result, projectRoot, registration, landingBranch, landingOptions) {
  const mainClone = canonicalPath(projectRoot.path);
  try {
    if (!/^[0-9a-f]{40,64}$/i.test(registration.head ?? "")) {
      throw new Error(`Git records no readable HEAD for registered worktree ${registration.path}`);
    }
    const reading = rootFreshnessAtPath(mainClone, landingBranch, { ...landingOptions, mainClone }, registration.head);
    result.head = reading.head;
    result.landing = reading.landingBranchTip;
    result.commitsAhead = reading.unlandedCommits;
    result.commitsBehind = reading.commitsBehind;
    result.orphan.recordedHead = { commit: registration.head, branch: registration.branch, detached: registration.detached };
    if (!reading.distanceKnown) {
      result.blockers.push({
        code: "landing-tip-not-present-locally",
        message: `Landing branch ${landingBranch} tip ${reading.landingBranchTip.commit} is not present locally, so the missing worktree's recorded HEAD ${registration.head} cannot be proven landed`,
      });
    } else if (reading.unlandedCommits.length > 0) {
      result.blockers.push({
        code: "unlanded-commits",
        message: `${reading.unlandedCommits.length} commit(s) reachable from the missing worktree's recorded HEAD are ahead of ${landingBranch}`,
        commits: reading.unlandedCommits,
      });
    }
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    const code = freshnessBlockerCode(error);
    result.blockers.push({
      code,
      message: code === "landing-branch-unresolvable"
        ? `Landing branch ${landingBranch} cannot be verified for the missing worktree ${registration.path}: ${message}`
        : `The missing worktree ${registration.path} is still registered and its recorded HEAD cannot be proven landed: ${message}`,
    });
  }
}

function inspectWorkspaceRoot(project, workspaceRoot, landingBranch, readFreshness = true, landingOptions = {}) {
  let rootPath = canonicalPath(workspaceRoot.path);
  let projectRoot = null;
  const result = {
    projectRootId: workspaceRoot.projectRootId,
    path: rootPath,
    branch: workspaceRoot.branch,
    head: null,
    landing: null,
    commitsAhead: [],
    commitsBehind: null,
    freshness: null,
    pullRequestLanding: null,
    tracked: {
      paths: [],
      allowedChurnPaths: [],
      blockingPaths: [],
      allowlist: PLAYBOT_TRACKED_CHURN_PATHS,
    },
    untrackedPaths: [],
    blockingUntrackedPaths: [],
    discardableUntrackedPaths: [],
    ignoredPaths: [],
    ignoredPathCount: 0,
    discardableIgnoredPaths: [],
    blockingIgnoredPaths: [],
    indexFlags: [],
    operations: [],
    submodules: { inspected: [], persisted: [], unreadable: [] },
    gitRegistration: null,
    orphan: null,
    prunableRegistrations: [],
    blockers: [],
  };
  let rootPresent;
  try {
    rootPresent = rootPath ? pathPresence(rootPath) : false;
  } catch (error) {
    result.blockers.push({ code: "git-unreadable", message: `Workspace root cannot be checked at ${rootPath}: ${error instanceof Error ? error.message : String(error)}` });
    return result;
  }
  const orphanProjectRoot = project.roots.find((candidate) => candidate.id === workspaceRoot.projectRootId);
  if (!rootPresent) {
    if (!workspaceRoot.path || !orphanProjectRoot?.path) {
      result.blockers.push({ code: "missing-root", message: `Workspace root is missing: ${workspaceRoot.path || "<empty>"}` });
      return result;
    }
    try {
      return inspectOrphanedRoot(result, orphanProjectRoot, rootPath, workspaceRoot, false, { kind: "missing-directory" }, landingBranch, readFreshness, landingOptions);
    } catch (error) {
      result.blockers.push({ code: "missing-root", message: `Workspace root is missing and its orphan cleanup cannot be verified: ${error instanceof Error ? error.message : String(error)}` });
      return result;
    }
  }
  try {
    ({ worktreePath: rootPath, projectRoot } = projectAwareWorkspaceRoot(project, workspaceRoot));
    const headCommit = String(git(rootPath, ["rev-parse", "--verify", "HEAD^{commit}"])).trim();
    result.head = {
      commit: headCommit,
      subject: exactCommitSubject(rootPath, headCommit),
    };
  } catch (error) {
    const message = `Git state is unreadable at ${rootPath}: ${error instanceof Error ? error.message : String(error)}`;
    let metadata = null;
    try {
      metadata = orphanProjectRoot?.path && fs.lstatSync(rootPath).isDirectory() ? orphanGitMetadata(rootPath) : null;
    } catch {
      metadata = null;
    }
    if (!metadata) {
      result.blockers.push({ code: "git-unreadable", message });
      return result;
    }
    try {
      return inspectOrphanedRoot(result, orphanProjectRoot, rootPath, workspaceRoot, true, metadata, landingBranch, readFreshness, landingOptions);
    } catch (orphanError) {
      result.blockers.push({ code: "git-unreadable", message: `${message}; orphan inspection failed: ${orphanError instanceof Error ? orphanError.message : String(orphanError)}` });
      return result;
    }
  }
  if (readFreshness) {
    try {
      result.freshness = {
        projectRootId: workspaceRoot.projectRootId,
        ...rootFreshnessAtPath(rootPath, landingBranch, { ...landingOptions, mainClone: projectRoot.path }),
      };
      result.head = result.freshness.head;
      result.landing = result.freshness.landingBranchTip;
      result.commitsAhead = result.freshness.unlandedCommits;
      result.commitsBehind = result.freshness.commitsBehind;
      if (!result.freshness.distanceKnown || result.commitsAhead.length > 0) {
        result.pullRequestLanding = mergedPullRequestLanding(rootPath, result.freshness, landingOptions);
      }
      if (!result.freshness.distanceKnown && !result.pullRequestLanding?.landed) {
        result.blockers.push({
          code: "landing-tip-not-present-locally",
          message: `Landing branch ${landingBranch} tip ${result.landing.commit} is not present locally, so its exact distance from the workspace head is unknown`,
        });
      }
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      const code = freshnessBlockerCode(error);
      result.blockers.push({
        code,
        message: code === "landing-branch-unresolvable"
          ? `Landing branch ${landingBranch} cannot be verified from current remote evidence at ${rootPath}: ${message}`
          : `Workspace freshness is unreadable at ${rootPath}: ${message}`,
      });
    }
  }
  try {
    const status = workspaceGitStatus(rootPath);
    result.tracked.paths = status.trackedPaths;
    result.tracked.allowedChurnPaths = status.allowedTrackedChurnPaths;
    result.tracked.blockingPaths = status.blockingTrackedPaths;
    result.untrackedPaths = status.untrackedPaths;
    result.ignoredPaths = status.ignoredPaths;
    result.ignoredPathCount = status.ignoredPaths.length;
    let mainCloneTop = null;
    try {
      mainCloneTop = canonicalPath(stripTerminalLineEnding(git(projectRoot.path, ["rev-parse", "--show-toplevel"])));
    } catch {
      mainCloneTop = null;
    }
    const untracked = classifyUntrackedPaths(rootPath, mainCloneTop, status.untrackedPaths);
    result.blockingUntrackedPaths = untracked.blocking;
    result.discardableUntrackedPaths = untracked.discardable;
    const ignored = classifyIgnoredPaths(rootPath, mainCloneTop, status.ignoredPaths);
    result.discardableIgnoredPaths = ignored.discardable;
    result.blockingIgnoredPaths = ignored.blocking;
    result.indexFlags = status.indexFlags;
    result.operations = status.operations;
    result.submodules.inspected = status.submodules;
    result.submodules.persisted = status.persistedSubmodules;
    result.submodules.unreadable = status.unreadableSubmodules;
    result.gitRegistration = {
      projectRootPath: canonicalPath(projectRoot.path),
      registered: gitWorktreePaths(projectRoot.path).includes(rootPath),
    };
  } catch (error) {
    result.blockers.push({ code: "git-unreadable", message: `Git state is unreadable at ${rootPath}: ${error instanceof Error ? error.message : String(error)}` });
    return result;
  }
  if (Array.isArray(result.commitsAhead) && result.commitsAhead.length > 0 && !result.pullRequestLanding?.landed) {
    result.blockers.push({
      code: "unlanded-commits",
      message: `${result.commitsAhead.length} commit(s) are ahead of ${landingBranch}${result.pullRequestLanding?.reason ? `, and ${result.pullRequestLanding.reason}` : ""}`,
      commits: result.commitsAhead,
    });
  }
  if (result.tracked.blockingPaths.length > 0) {
    result.blockers.push({
      code: "tracked-modifications",
      message: `${result.tracked.blockingPaths.length} tracked path(s) fall outside Playbot's tracked churn allowlist`,
      paths: result.tracked.blockingPaths,
    });
  }
  if (result.indexFlags.length > 0) {
    result.blockers.push({
      code: "index-flags",
      message: `${result.indexFlags.length} tracked path(s) have assume-unchanged or skip-worktree index flags and cannot be proven clean`,
      paths: result.indexFlags.map((entry) => entry.path),
      entries: result.indexFlags,
    });
  }
  if (result.operations.length > 0) {
    result.blockers.push({
      code: "git-operation-in-progress",
      message: `${result.operations.length} in-progress Git operation marker(s) prevent a complete clean-workspace verdict`,
      operations: result.operations,
    });
  }
  if (result.submodules.unreadable.length > 0) {
    result.blockers.push({
      code: "submodule-unreadable",
      message: `${result.submodules.unreadable.length} populated submodule path(s) cannot be completely inspected`,
      submodules: result.submodules.unreadable,
    });
  }
  const submoduleLocalHistory = result.submodules.persisted.filter((entry) => (
    entry.stashCommit
      || entry.localOnlyCommits.length > 0
      || entry.localOnlyPseudoObjects.length > 0
      || entry.localOnlyRefs.length > 0
      || entry.stagedPaths.length > 0
      || entry.indexFlags.length > 0
      || entry.operations.length > 0
  ));
  if (submoduleLocalHistory.length > 0) {
    result.blockers.push({
      code: "submodule-local-history",
      message: `${submoduleLocalHistory.length} persisted submodule Git director${submoduleLocalHistory.length === 1 ? "y contains" : "ies contain"} stashed history, unpushed commits, unpublished refs or pseudoref objects, staged index state, index flags, or in-progress operations that workspace deletion would remove`,
      submodules: submoduleLocalHistory,
    });
  }
  if (result.blockingUntrackedPaths.length > 0) {
    result.blockers.push({
      code: "untracked-files",
      message: `${result.blockingUntrackedPaths.length} untracked path(s) outside Playbot's exact or byte-identified injected addon files would be deleted`,
      paths: result.blockingUntrackedPaths,
    });
  }
  if (result.blockingIgnoredPaths.length > 0) {
    result.blockers.push({
      code: "ignored-files",
      message: `${result.blockingIgnoredPaths.length} ignored path(s) outside regenerable build output, Playbot's native addon tree, and its exact or byte-identified injected addon files would be deleted`,
      paths: result.blockingIgnoredPaths,
    });
  }
  return result;
}

function retirementWorkspaceRecord(project, workspace) {
  return {
    id: workspace.id,
    name: workspace.name,
    kind: workspace.kind,
    selected: workspace.selected,
    archiveState: workspace.archiveState,
    projectId: project.id,
    project: project.name,
  };
}

function retirementThreadEvidence(workspace, discardTaskId = null) {
  const unarchivedThreads = threadRows()
    .filter((row) => row.workspace_id === workspace.id && !row.archived)
    .map((row) => ({ id: row.thread_id, title: row.title, status: row.agent_status, updatedAt: row.updated_at }));
  const blockingThreads = unarchivedThreads.filter((thread) => thread.status === "working" || thread.status === "pending_input");
  const acceptable = discardTaskId ? new Set([...RETIRABLE_THREAD_STATES, "error", "stopped"]) : RETIRABLE_THREAD_STATES;
  const uncertainThreads = unarchivedThreads.filter((thread) => !acceptable.has(thread.status) && !blockingThreads.includes(thread));
  return { unarchivedThreads, blockingThreads, uncertainThreads };
}

function retirementThreadBlockers(blockingThreads, uncertainThreads) {
  const blockers = [];
  if (blockingThreads.length > 0) {
    blockers.push({
      code: "active-threads",
      message: `${blockingThreads.length} unarchived chat(s) are working or pending input`,
      threads: blockingThreads,
    });
  }
  if (uncertainThreads.length > 0) {
    blockers.push({
      code: "thread-state-uncertain",
      message: `${uncertainThreads.length} unarchived chat(s) have missing or unrecognized persisted states`,
      threads: uncertainThreads,
    });
  }
  return blockers;
}

// A workspace a live firstmate task still names is in flight even when its
// chats read idle, so retirement refuses it. The records are the controller
// home's state/<task>.meta, .lane-poll, and .check.sh files: a record keyed on
// the workspace id, a metadata value equal to the workspace id or a path at or
// inside one of its roots, or an armed lane poll naming one of its chats. A
// controller root without a state directory is not a firstmate home and holds
// no task records; any other unreadable record blocks.
function liveTaskRecordEvidence(workspace) {
  const state = path.join(controllerRoot(), "state");
  let names;
  try {
    names = fs.readdirSync(state);
  } catch (error) {
    if (error?.code === "ENOENT") return { checked: false, stateDir: state, reason: "controller root has no state directory", records: [], unreadable: [] };
    return { checked: false, stateDir: state, reason: null, records: [], unreadable: [{ file: state, error: error instanceof Error ? error.message : String(error) }] };
  }
  const rootPaths = workspace.roots.map((root) => canonicalPath(root.path)).filter(Boolean);
  const threadIds = new Set(threadRows().filter((row) => row.workspace_id === workspace.id).map((row) => row.thread_id));
  const records = [];
  const unreadable = [];
  for (const name of names.sort()) {
    const match = name.match(/^(.+)\.(meta|lane-poll|check\.sh)$/);
    if (!match) continue;
    const [, taskId, kind] = match;
    if (taskId === workspace.id) {
      records.push({ file: name, taskId, reason: "task record is keyed on the workspace id" });
      continue;
    }
    if (kind === "lane-poll") continue;
    let text;
    try {
      text = fs.readFileSync(path.join(state, name), "utf8");
    } catch (error) {
      unreadable.push({ file: name, error: error instanceof Error ? error.message : String(error) });
      continue;
    }
    if (kind === "meta") {
      for (const line of text.split(/\r?\n/)) {
        const separator = line.indexOf("=");
        if (separator < 0) continue;
        const key = line.slice(0, separator);
        const value = line.slice(separator + 1).trim();
        if (!value) continue;
        const named = value === workspace.id
          || (path.isAbsolute(value) && rootPaths.some((root) => {
            const candidate = canonicalPath(value);
            return candidate === root || pathStrictlyInside(root, candidate);
          }));
        if (named) {
          records.push({ file: name, taskId, reason: `metadata ${key} names this workspace` });
          break;
        }
      }
      continue;
    }
    if (!supervisionCheckIsOurs(text)) continue;
    const thread = text.match(/ --thread '([^']*)'/)?.[1];
    if (thread && threadIds.has(thread)) records.push({ file: name, taskId, reason: `armed lane poll supervises chat ${thread} in this workspace` });
  }
  return { checked: true, stateDir: state, reason: null, records, unreadable };
}

function liveTaskRecordBlockers(evidence) {
  const blockers = [];
  if (evidence.records.length > 0) {
    blockers.push({
      code: "live-task-record",
      message: `${evidence.records.length} live firstmate task record(s) name this workspace`,
      records: evidence.records,
    });
  }
  if (evidence.unreadable.length > 0) {
    blockers.push({
      code: "task-record-unreadable",
      message: `${evidence.unreadable.length} firstmate task record(s) could not be read, so a live task naming this workspace cannot be ruled out`,
      records: evidence.unreadable,
    });
  }
  return blockers;
}

// Which blockers an explicit discard authorization could clear. Advisory only:
// retire_workspace re-derives this from its own immediate inspection.
function discardSummary(blockers) {
  const clearable = (blocker) => DISCARDABLE_LOCAL_CHANGE_SET.has(blocker.code) && blocker.discardable !== false;
  const codes = [...new Set(blockers.map((blocker) => blocker.code))];
  const neverDiscardableCodes = [...new Set(blockers.filter((blocker) => !clearable(blocker)).map((blocker) => blocker.code))];
  return {
    possible: blockers.length > 0 && blockers.every(clearable),
    codes: codes.filter((code) => !neverDiscardableCodes.includes(code)),
    neverDiscardableCodes,
    unlandedCommits: [...new Set(blockers.flatMap((blocker) => blockerDroppedCommits(blocker).map((entry) => entry.commit)))],
  };
}

function localWorkspaceRetirementEvidence(project, workspace, landingBranch, landingOptions = {}) {
  const { unarchivedThreads, blockingThreads, uncertainThreads } = retirementThreadEvidence(workspace);
  const blockers = [
    { code: "local-workspace", message: "Local workspaces are never retirable" },
    ...retirementThreadBlockers(blockingThreads, uncertainThreads),
  ];
  let freshness = null;
  const coverage = workspaceRootCoverage(project, workspace);
  if (!coverage.complete) {
    blockers.push(workspaceRootCoverageBlocker(coverage));
  } else {
    try {
      freshness = workspaceFreshness(project, workspace, landingBranch, landingOptions);
    } catch (error) {
      blockers.push({ code: freshnessBlockerCode(error), message: error instanceof Error ? error.message : String(error) });
    }
  }
  return {
    workspace: retirementWorkspaceRecord(project, workspace),
    landingBranch: String(landingBranch ?? ""),
    threads: { unarchived: unarchivedThreads, blocking: blockingThreads, uncertain: uncertainThreads },
    roots: workspace.roots.map((root) => ({
      projectRootId: root.projectRootId,
      path: canonicalPath(root.path),
      branch: root.branch,
      inspection: "skipped because Local workspaces are never retirable",
    })),
    blockers,
    freshness,
    retirable: false,
    verdict: "blocked",
    discard: discardSummary(blockers),
  };
}

function inspectWorkspace(project, workspace, landingBranch, landingOptions = {}, discardTaskId = null) {
  const { unarchivedThreads, blockingThreads, uncertainThreads } = retirementThreadEvidence(workspace, discardTaskId);
  const coverage = workspaceRootCoverage(project, workspace);
  const taskRecords = liveTaskRecordEvidence(workspace);
  const evidence = {
    workspace: retirementWorkspaceRecord(project, workspace),
    landingBranch: String(landingBranch ?? ""),
    threads: { unarchived: unarchivedThreads, blocking: blockingThreads, uncertain: uncertainThreads },
    taskRecords,
    roots: [],
    blockers: [...retirementThreadBlockers(blockingThreads, uncertainThreads), ...liveTaskRecordBlockers({
      ...taskRecords,
      records: discardTaskId ? taskRecords.records.filter((record) => record.taskId !== discardTaskId) : taskRecords.records,
    })],
  };
  if (!coverage.complete) evidence.blockers.push(workspaceRootCoverageBlocker(coverage));
  if (workspace.roots.length === 0) {
    evidence.blockers.push({ code: "missing-root", message: "Workspace has no persisted workspace roots" });
  } else {
    evidence.roots = workspace.roots.map((root) => inspectWorkspaceRoot(project, root, landingBranch, coverage.complete, landingOptions));
    evidence.blockers.push(...evidence.roots.flatMap((root) => root.blockers));
  }
  const rootReadings = evidence.roots.map((root) => root.freshness);
  evidence.freshness = coverage.complete && rootReadings.every((reading) => reading !== null)
    ? workspaceFreshnessReading(project, workspace, landingBranch, rootReadings)
    : null;
  evidence.retirable = evidence.blockers.length === 0;
  evidence.verdict = evidence.roots.some((root) => root.orphan?.directoryPresent && root.orphan.inventory?.fileCount > 0)
    ? "orphaned" : evidence.retirable ? "retirable" : "blocked";
  evidence.discard = discardSummary(evidence.blockers);
  return evidence;
}

function workspaceRetirementEvidence(project, workspace, landingBranch, landingOptions = {}, discardTaskId = null) {
  return workspace.kind === "local"
    ? localWorkspaceRetirementEvidence(project, workspace, landingBranch, landingOptions)
    : inspectWorkspace(project, workspace, landingBranch, landingOptions, discardTaskId);
}

// The firstmate registry posture decides which landing evidence retirement
// reads. It is resolved through bin/fm-project-mode.sh, the registry's one
// mechanical parser, against the controller home, so a caller names the
// registered project but cannot choose the posture.
function registryLandingOptions(project, registryProject) {
  if (registryProject === undefined || registryProject === null) return { localLanding: false, registry: null };
  if (typeof registryProject !== "string" || !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(registryProject)) {
    throw new Error("registryProject must be the exact firstmate registry project name");
  }
  const script = path.join(path.dirname(supervisionSelfScript()), "fm-project-mode.sh");
  const env = { ...process.env, FM_HOME: controllerRoot() };
  delete env.FM_DATA_OVERRIDE;
  delete env.FM_ROOT_OVERRIDE;
  const result = spawnSync("bash", [script, registryProject], { env, encoding: "utf8", timeout: 20_000 });
  if (result.error || result.status !== 0) {
    throw new Error(`firstmate registry posture for ${registryProject} could not be read: ${(result.error?.message ?? result.stderr ?? "").trim() || `exit ${result.status}`}`);
  }
  const [mode, yolo, ...extra] = String(result.stdout).trim().split(/\s+/);
  if (!mode || !yolo || extra.length > 0) throw new Error(`firstmate registry posture for ${registryProject} was unreadable`);
  const warning = String(result.stderr ?? "").trim() || null;
  const registry = { project: registryProject, home: controllerRoot(), mode, yolo, warning };
  if (mode === "local-only" && warning === null) {
    const resolved = spawnSync("bash", [script, "--path", registryProject], { env, encoding: "utf8", timeout: 20_000 });
    const registeredPath = stripTerminalLineEnding(String(resolved.stdout ?? ""));
    if (resolved.error || resolved.status !== 0 || !path.isAbsolute(registeredPath) || /[\0\r\n]/.test(registeredPath)) {
      throw new Error(`firstmate registered clone path for ${registryProject} could not be read: ${resolved.error?.message ?? resolved.stderr ?? "invalid path"}`);
    }
    const registeredClone = canonicalPath(registeredPath);
    registry.path = registeredClone;
    let registeredTop = null;
    try {
      registeredTop = canonicalPath(stripTerminalLineEnding(freshnessGit(registeredClone, ["rev-parse", "--show-toplevel"])));
    } catch {
      // A missing or unreadable main clone cannot establish landing identity.
    }
    const matchingRoot = registeredTop === registeredClone && project.roots.some((root) => {
      try {
        return canonicalPath(stripTerminalLineEnding(freshnessGit(root.path, ["rev-parse", "--show-toplevel"]))) === registeredTop;
      } catch {
        return false;
      }
    });
    if (!matchingRoot) {
      throw new Error(`registryProject ${registryProject} is local-only but its registered main clone is not a root of Playbot project ${project.id}`);
    }
  }
  return { localLanding: mode === "local-only" && warning === null, registry };
}

function retirementAuditPath() {
  return path.join(stateDir(), "workspace-retirements.jsonl");
}

function appendRetirementAudit(record) {
  return withRoutesLock(() => {
    ensurePrivateDirs();
    const file = retirementAuditPath();
    const encoded = Buffer.from(`${JSON.stringify(boundedRetirementPaths(record))}\n`, "utf8");
    let descriptor;
    let created = false;
    try {
      descriptor = fs.openSync(file, "wx+", 0o600);
      created = true;
    } catch (error) {
      if (error?.code !== "EEXIST") throw error;
      descriptor = fs.openSync(file, "r+");
    }
    try {
      const existing = fs.readFileSync(descriptor);
      const lastNewline = existing.lastIndexOf(0x0a);
      const completeLength = lastNewline < 0 ? 0 : lastNewline + 1;
      const complete = existing.subarray(0, completeLength).toString("utf8");
      for (const line of complete.split("\n").slice(0, -1)) {
        if (!line) throw new Error("Durable retirement audit contains an empty record");
        try {
          JSON.parse(line);
        } catch {
          throw new Error("Durable retirement audit contains an unreadable completed record");
        }
      }
      if (completeLength !== existing.length) fs.ftruncateSync(descriptor, completeLength);
      writeBufferFully(descriptor, encoded, completeLength);
      fs.chmodSync(file, 0o600);
      fs.fsyncSync(descriptor);
    } finally {
      fs.closeSync(descriptor);
    }
    if (created) fsyncDirectory(path.dirname(file));
    return file;
  });
}

function validateRetirementRoute(route, name) {
  if (!route || typeof route !== "object" || Array.isArray(route)) throw new Error("route JSON is not an object");
  const failures = [];
  if (route.version !== 1) failures.push("version is not 1");
  if (typeof route.id !== "string" || !route.id.trim()) failures.push("id is missing");
  else if (`${safeId(route.id)}.json` !== name) failures.push("id does not match the route filename");
  if (typeof route.active !== "boolean") failures.push("active is not boolean");
  for (const endpoint of ["supervisor", "worker"]) {
    const value = route[endpoint];
    if (!value || typeof value !== "object" || Array.isArray(value)) {
      failures.push(`${endpoint} is missing`);
      continue;
    }
    if (typeof value.id !== "string" || !value.id.trim()) failures.push(`${endpoint}.id is missing`);
    if (typeof value.workspaceId !== "string" || !value.workspaceId.trim()) failures.push(`${endpoint}.workspaceId is missing`);
  }
  if (typeof route.createdAt !== "string" || !route.createdAt.trim()) failures.push("createdAt is missing");
  if (typeof route.updatedAt !== "string" || !route.updatedAt.trim()) failures.push("updatedAt is missing");
  if (failures.length > 0) throw new Error(`route schema is invalid: ${failures.join(", ")}`);
  return route;
}

function strictRouteInventory(workspaceId) {
  ensurePrivateDirs();
  const inventory = [];
  for (const name of fs.readdirSync(routesDir()).filter((entry) => entry.endsWith(".json")).sort()) {
    const file = path.join(routesDir(), name);
    let contentSha256 = null;
    try {
      const raw = fs.readFileSync(file);
      contentSha256 = crypto.createHash("sha256").update(raw).digest("hex");
      const route = validateRetirementRoute(JSON.parse(raw.toString("utf8")), name);
      inventory.push({
        file: name,
        id: route.id ?? null,
        contentSha256,
        readable: true,
        namesWorkspace: route.supervisor?.workspaceId === workspaceId || route.worker?.workspaceId === workspaceId,
        active: route.active === true,
        route,
      });
    } catch (error) {
      inventory.push({
        file: name,
        id: null,
        contentSha256,
        readable: false,
        namesWorkspace: null,
        active: null,
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }
  return inventory;
}

function publicRouteInventory(inventory) {
  return inventory.map(({ route: _route, ...entry }) => entry);
}

function routeInventoryProblems(inventory) {
  return inventory
    .filter((entry) => !entry.readable)
    .map((entry) => `Lane route ${entry.file} could not be read: ${entry.error}`);
}

function routeReconciliation(baseline, after, observationError = null) {
  if (after === null) {
    return {
      removedFiles: [],
      addedFiles: [],
      matchingBefore: baseline.filter((entry) => entry.namesWorkspace).map((entry) => entry.file),
      matchingAfter: [],
      changedFiles: [],
      remainingActive: [],
      uncertain: [
        ...baseline.filter((entry) => !entry.readable).map((entry) => `baseline ${entry.file}: ${entry.error}`),
        observationError ?? "post-action route inventory is unavailable",
      ],
    };
  }
  const beforeByFile = new Map(baseline.map((entry) => [entry.file, entry]));
  const afterByFile = new Map(after.map((entry) => [entry.file, entry]));
  return {
    removedFiles: baseline.filter((entry) => !afterByFile.has(entry.file)).map((entry) => entry.file),
    addedFiles: after.filter((entry) => !beforeByFile.has(entry.file)).map((entry) => entry.file),
    matchingBefore: baseline.filter((entry) => entry.namesWorkspace).map((entry) => entry.file),
    matchingAfter: after.filter((entry) => entry.namesWorkspace).map((entry) => entry.file),
    changedFiles: after.filter((entry) => beforeByFile.has(entry.file)
      && beforeByFile.get(entry.file).contentSha256 !== entry.contentSha256).map((entry) => entry.file),
    remainingActive: after.filter((entry) => entry.namesWorkspace && entry.active).map((entry) => entry.file),
    uncertain: [
      ...baseline.filter((entry) => !entry.readable).map((entry) => `baseline ${entry.file}: ${entry.error}`),
      ...after.filter((entry) => !entry.readable).map((entry) => `after ${entry.file}: ${entry.error}`),
    ],
  };
}

function captureWorkspaceRouteBaseline(workspaceId) {
  return withRoutesLock(() => publicRouteInventory(strictRouteInventory(workspaceId)));
}

function observeWorkspaceRoutes(workspaceId, baseline) {
  try {
    const after = withRoutesLock(() => publicRouteInventory(strictRouteInventory(workspaceId)));
    return {
      affected: [],
      baseline,
      after,
      reconciliation: routeReconciliation(baseline, after),
      problems: [...new Set([...routeInventoryProblems(baseline), ...routeInventoryProblems(after)])],
    };
  } catch (error) {
    const message = `Lane routes could not be reconciled: ${error instanceof Error ? error.message : String(error)}`;
    return {
      affected: [],
      baseline,
      after: null,
      reconciliation: routeReconciliation(baseline, null, message),
      problems: [message],
    };
  }
}

function deactivateWorkspaceRoutes(workspaceId, baseline) {
  const affected = [];
  const problems = [];
  let beforeDeactivation = [];
  let after = null;
  try {
    withRoutesLock(() => {
      problems.push(...routeInventoryProblems(baseline));
      const current = strictRouteInventory(workspaceId);
      beforeDeactivation = publicRouteInventory(current);
      problems.push(...routeInventoryProblems(current));
      for (const { file: name, route } of current.filter((item) => item.namesWorkspace)) {
        const file = path.join(routesDir(), name);
        const wasActive = route.active === true;
        route.active = false;
        route.updatedAt = nowIso();
        route.retiredWorkspace = workspaceId;
        route.retiredWorkspaceAt = route.updatedAt;
        try {
          atomicWriteJson(file, route);
          affected.push({ id: route.id ?? null, file: name, wasActive, deactivated: true });
        } catch (error) {
          affected.push({ id: route.id ?? null, file: name, wasActive, deactivated: false });
          problems.push(`Lane ${route.id ?? name} could not be deactivated: ${error instanceof Error ? error.message : String(error)}`);
        }
      }
      const verified = strictRouteInventory(workspaceId);
      after = publicRouteInventory(verified);
      problems.push(...routeInventoryProblems(verified));
      for (const route of verified.filter((item) => item.namesWorkspace && item.active)) {
        problems.push(`Lane ${route.id ?? route.file} still names retired workspace ${workspaceId} and remains active`);
      }
    });
  } catch (error) {
    problems.push(`Lane routes could not be deactivated and verified: ${error instanceof Error ? error.message : String(error)}`);
  }
  const observationError = after === null ? problems.at(-1) : null;
  return {
    affected,
    baseline,
    beforeDeactivation,
    after,
    reconciliation: routeReconciliation(baseline, after, observationError),
    problems: [...new Set(problems)],
  };
}

function verifyWorkspaceRetirement(project, inspection) {
  const workspaceId = inspection.workspace.id;
  const checks = {
    workspaceRowGone: false,
    workspaceRowCount: null,
    workspaceRootRowsGone: false,
    workspaceRootRowCount: null,
    workspaceRootRows: [],
    worktreeDirectoriesGone: [],
    gitRegistrationsGone: [],
  };
  const problems = [];
  try {
    const db = openDb(appDbPath());
    try {
      checks.workspaceRowCount = Number(queryOne(db, "SELECT COUNT(*) AS count FROM workspaces WHERE id = ?", [workspaceId])?.count ?? -1);
      checks.workspaceRootRows = queryAll(db, "SELECT project_root_id, path, branch FROM workspace_roots WHERE workspace_id = ? ORDER BY project_root_id, path", [workspaceId])
        .map((row) => ({ projectRootId: row.project_root_id, path: row.path, branch: row.branch }));
      checks.workspaceRootRowCount = checks.workspaceRootRows.length;
      checks.workspaceRowGone = checks.workspaceRowCount === 0;
      checks.workspaceRootRowsGone = checks.workspaceRootRowCount === 0;
    } finally {
      db.close();
    }
  } catch (error) {
    problems.push(`Playbot database verification failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (!checks.workspaceRowGone) problems.push(`Playbot workspaces row still exists for ${workspaceId}`);
  if (!checks.workspaceRootRowsGone) problems.push(`Playbot workspace_roots rows still exist for ${workspaceId}`);
  for (const root of inspection.roots) {
    try {
      const directoryGone = !pathPresence(root.path);
      checks.worktreeDirectoriesGone.push({ path: root.path, gone: directoryGone });
      if (!directoryGone) problems.push(`Worktree directory still exists: ${root.path}`);
    } catch (error) {
      checks.worktreeDirectoriesGone.push({ path: root.path, gone: false, error: error instanceof Error ? error.message : String(error) });
      problems.push(`Worktree directory removal cannot be verified for ${root.path}: ${error instanceof Error ? error.message : String(error)}`);
    }
    const projectRoot = project.roots.find((candidate) => candidate.id === root.projectRootId);
    if (!projectRoot?.path) {
      checks.gitRegistrationsGone.push({ path: root.path, gone: false, error: "project root path missing" });
      problems.push(`Git registration for ${root.path} cannot be checked because project root ${root.projectRootId} is missing`);
      continue;
    }
    try {
      if (typeof root.gitRegistration?.registered !== "boolean") throw new Error("pre-action Git registration evidence is missing");
      const registered = gitWorktreePaths(projectRoot.path);
      const gone = !registered.includes(canonicalPath(root.path));
      checks.gitRegistrationsGone.push({
        path: root.path,
        beforeRegistered: root.gitRegistration.registered,
        gone,
        removed: root.gitRegistration.registered && gone,
      });
      if (!gone) problems.push(`Git worktree registration still exists: ${root.path}`);
    } catch (error) {
      checks.gitRegistrationsGone.push({ path: root.path, gone: false, error: error instanceof Error ? error.message : String(error) });
      problems.push(`Git worktree registration verification failed for ${root.path}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  return { complete: problems.length === 0, checks, problems };
}

function rowMultisetDifference(left, right) {
  const available = new Map();
  for (const row of right) {
    const key = JSON.stringify([row.projectRootId, row.path, row.branch]);
    available.set(key, (available.get(key) ?? 0) + 1);
  }
  return left.filter((row) => {
    const key = JSON.stringify([row.projectRootId, row.path, row.branch]);
    const count = available.get(key) ?? 0;
    if (count === 0) return true;
    available.set(key, count - 1);
    return false;
  });
}

function retirementReconciliation(verification, baseline) {
  const directoryChecks = verification.checks.worktreeDirectoriesGone;
  const registrationChecks = verification.checks.gitRegistrationsGone;
  const rootRowsComparable = verification.checks.workspaceRootRowCount !== null
    && Array.isArray(baseline?.database?.workspaceRootRows);
  const removedRootRows = rootRowsComparable
    ? rowMultisetDifference(baseline.database.workspaceRootRows, verification.checks.workspaceRootRows)
    : [];
  const addedRootRows = rootRowsComparable
    ? rowMultisetDifference(verification.checks.workspaceRootRows, baseline.database.workspaceRootRows)
    : [];
  const removed = {
    workspaceRow: verification.checks.workspaceRowGone,
    workspaceRootRows: removedRootRows,
    directories: directoryChecks.filter((entry) => entry.gone).map((entry) => entry.path),
    gitRegistrations: registrationChecks.filter((entry) => entry.removed).map((entry) => entry.path),
  };
  const added = { workspaceRootRows: addedRootRows };
  const remaining = {
    workspaceRowCount: verification.checks.workspaceRowCount,
    workspaceRootRows: verification.checks.workspaceRootRows,
    directories: directoryChecks.filter((entry) => !entry.gone && !entry.error).map((entry) => entry.path),
    gitRegistrations: registrationChecks.filter((entry) => !entry.gone && !entry.error).map((entry) => entry.path),
    alreadyMissingGitRegistrations: registrationChecks.filter((entry) => entry.gone && entry.beforeRegistered === false).map((entry) => entry.path),
  };
  const uncertain = [
    ...(verification.checks.workspaceRowCount === null ? ["workspace row"] : []),
    ...(verification.checks.workspaceRootRowCount === null ? ["workspace root rows"] : []),
    ...directoryChecks.filter((entry) => entry.error).map((entry) => `directory ${entry.path}: ${entry.error}`),
    ...registrationChecks.filter((entry) => entry.error).map((entry) => `Git registration ${entry.path}: ${entry.error}`),
  ];
  return { removed, added, remaining, uncertain };
}

function retirementDeletionObserved(verification, reconciliation) {
  return verification.checks.workspaceRowGone
    || reconciliation.removed.workspaceRootRows.length > 0
    || verification.checks.worktreeDirectoriesGone.some((entry) => entry.gone)
    || verification.checks.gitRegistrationsGone.some((entry) => entry.removed);
}

function captureWorkspaceRetirementBaseline(project, workspace, inspection) {
  const db = openDb(appDbPath());
  let workspaceRows;
  let workspaceRootRows;
  try {
    workspaceRows = queryAll(db, `
      SELECT id, project_id, name, kind, is_selected, archive_state
      FROM workspaces WHERE id = ?
    `, [inspection.workspace.id]).map((row) => ({
      id: row.id,
      projectId: row.project_id,
      name: row.name || (row.kind === "local" ? "Main" : row.id),
      kind: row.kind,
      selected: Boolean(row.is_selected),
      archiveState: row.archive_state,
    }));
    workspaceRootRows = queryAll(db, `
      SELECT project_root_id, path, branch
      FROM workspace_roots WHERE workspace_id = ?
      ORDER BY project_root_id, path
    `, [inspection.workspace.id]).map((row) => ({
      projectRootId: row.project_root_id,
      path: row.path,
      branch: row.branch,
    }));
  } finally {
    db.close();
  }
  if (workspaceRows.length !== 1) throw new Error(`expected one workspace row and found ${workspaceRows.length}`);
  const inspectedWorkspace = {
    id: inspection.workspace.id,
    projectId: inspection.workspace.projectId,
    name: inspection.workspace.name,
    kind: inspection.workspace.kind,
    selected: inspection.workspace.selected,
    archiveState: inspection.workspace.archiveState,
  };
  if (JSON.stringify(workspaceRows[0]) !== JSON.stringify(inspectedWorkspace)) {
    throw new Error("workspace row changed after the immediate safety inspection");
  }
  const compareRoots = (left, right) => {
    const leftKey = `${left.projectRootId}\0${left.path}`;
    const rightKey = `${right.projectRootId}\0${right.path}`;
    return leftKey < rightKey ? -1 : leftKey > rightKey ? 1 : 0;
  };
  workspaceRootRows.sort(compareRoots);
  // Compare persisted rows with the exact topology snapshot inspected above.
  // Inspection paths are canonical filesystem identities, so an unchanged
  // stored path through a parent symlink can differ from the inspected path.
  const inspectedRoots = workspace.roots
    .map((root) => ({ projectRootId: root.projectRootId, path: root.path, branch: root.branch }))
    .sort(compareRoots);
  if (JSON.stringify(workspaceRootRows) !== JSON.stringify(inspectedRoots)) {
    throw new Error("workspace root rows changed after the immediate safety inspection");
  }
  const directories = inspection.roots.map((root) => ({
    path: root.path,
    present: pathPresence(root.path),
    expectedPresent: root.orphan ? root.orphan.directoryPresent : true,
  }));
  if (directories.some((entry) => entry.present !== entry.expectedPresent)) throw new Error("a workspace directory appeared or disappeared after the immediate safety inspection");
  const gitRegistrations = inspection.roots.map((root) => {
    const projectRoot = project.roots.find((candidate) => candidate.id === root.projectRootId);
    if (!projectRoot?.path) throw new Error(`project root ${root.projectRootId} is missing`);
    const registered = gitWorktreePaths(projectRoot.path).includes(canonicalPath(root.path));
    if (registered !== root.gitRegistration.registered) {
      throw new Error(`Git registration changed after the immediate safety inspection for ${root.path}`);
    }
    return {
      path: root.path,
      projectRootPath: canonicalPath(projectRoot.path),
      registered,
    };
  });
  return {
    database: { workspaceRows, workspaceRootRows },
    directories,
    gitRegistrations,
    routes: captureWorkspaceRouteBaseline(inspection.workspace.id),
  };
}

function validateDiscardAuthorization(value) {
  if (value === undefined || value === null) return null;
  if (typeof value !== "object" || Array.isArray(value)) throw new Error("discardLocalChanges must be an object");
  const unknown = Object.keys(value).filter((key) => !["authorization", "allow", "commits"].includes(key));
  if (unknown.length > 0) throw new Error(`discardLocalChanges has unknown field(s): ${unknown.join(", ")}`);
  const authorization = typeof value.authorization === "string" ? value.authorization : "";
  if (!authorization.trim()) throw new Error("discardLocalChanges.authorization must record the captain's authorizing words");
  if (!Array.isArray(value.allow) || value.allow.length === 0) throw new Error("discardLocalChanges.allow must name at least one discardable blocker code");
  const allow = [];
  for (const code of value.allow) {
    if (!DISCARDABLE_LOCAL_CHANGE_SET.has(code)) {
      throw new Error(`discardLocalChanges.allow names ${JSON.stringify(code)}, which is not discardable; allowed codes are ${DISCARDABLE_LOCAL_CHANGE_CODES.join(", ")}`);
    }
    if (allow.includes(code)) throw new Error(`discardLocalChanges.allow names ${code} more than once`);
    allow.push(code);
  }
  const hasCommits = value.commits !== undefined;
  if (allow.some((code) => COMMIT_NAMING_DISCARD_CODES.has(code)) !== hasCommits) {
    throw new Error("discardLocalChanges.commits is required exactly when allow includes unlanded-commits or prune-would-drop-unlanded-head");
  }
  let commits = [];
  if (hasCommits) {
    if (!Array.isArray(value.commits) || value.commits.length === 0) throw new Error("discardLocalChanges.commits must list every unlanded commit id");
    for (const commit of value.commits) {
      if (typeof commit !== "string" || !/^[0-9a-f]{40}([0-9a-f]{24})?$/i.test(commit)) {
        throw new Error(`discardLocalChanges.commits entry ${JSON.stringify(commit)} is not a full commit id`);
      }
    }
    commits = [...new Set(value.commits.map((commit) => commit.toLowerCase()))];
  }
  return { authorization, allow, commits };
}

// The authorization clears only the blocker codes it names. Every unlanded
// commit must be named exactly, and a named commit that is not currently
// unlanded refuses because the authorization no longer matches the evidence.
function discardPlan(inspection, authorization) {
  const uncovered = [];
  const unlanded = inspection.blockers.flatMap((blocker) => blockerDroppedCommits(blocker).map((entry) => entry.commit.toLowerCase()));
  for (const blocker of inspection.blockers) {
    if (!authorization.allow.includes(blocker.code) || blocker.discardable === false) {
      uncovered.push(blocker);
      continue;
    }
    if (COMMIT_NAMING_DISCARD_CODES.has(blocker.code)) {
      const missing = blocker.commits.filter((entry) => !authorization.commits.includes(entry.commit.toLowerCase()));
      if (missing.length > 0) {
        uncovered.push({ ...blocker, message: `${blocker.message}; the authorization does not name ${missing.map((entry) => entry.commit).join(", ")}` });
      }
    }
  }
  const stale = authorization.commits.filter((commit) => !unlanded.includes(commit));
  if (stale.length > 0) {
    uncovered.push({ code: "discard-authorization-stale", message: `the authorization names commit(s) that are not unlanded in this workspace: ${stale.join(", ")}` });
  }
  return { permitted: uncovered.length === 0, uncovered };
}

function discardRecord(inspection, authorization) {
  const allowed = new Set(authorization?.allow ?? []);
  return {
    authorization: authorization?.authorization ?? null,
    allow: authorization?.allow ?? [],
    commits: authorization?.commits ?? [],
    roots: inspection.roots.map((root) => ({
      projectRootId: root.projectRootId,
      path: root.path,
      pathEvidence: publishRetirementPathInventory(root),
      trackedPaths: allowed.has("tracked-modifications") ? root.tracked.blockingPaths : [],
      allowedChurnPaths: root.tracked.allowedChurnPaths,
      untrackedPaths: allowed.has("untracked-files") ? root.blockingUntrackedPaths : [],
      discardableUntrackedPaths: root.discardableUntrackedPaths,
      ignoredPaths: allowed.has("ignored-files") ? root.blockingIgnoredPaths : [],
      unlandedCommits: allowed.has("unlanded-commits") && Array.isArray(root.commitsAhead) ? root.commitsAhead : [],
      prunedRegistrations: allowed.has("prune-would-drop-unlanded-head") ? root.prunableRegistrations : [],
      discardableIgnoredPaths: root.discardableIgnoredPaths,
      orphanInventory: root.orphan?.inventory ?? null,
    })),
  };
}

// Playbot's workspace:delete cannot remove an orphaned directory, because it
// finds worktrees through Git and the orphan has no Git metadata left. After
// Playbot has verifiably removed the workspace rows, the tool removes each
// orphaned directory itself, but only when it is still an orphan, still inside
// Playbot's worktree storage, not a symlink, and exactly the directory the
// immediate inspection inventoried.
function removeOrphanedDirectories(project, inspection) {
  const results = [];
  const orphans = inspection.roots.filter((root) => root.orphan?.directoryPresent);
  if (orphans.length === 0) return results;
  let rowsGone = false;
  try {
    const db = openDb(appDbPath());
    try {
      rowsGone = Number(queryOne(db, "SELECT COUNT(*) AS count FROM workspaces WHERE id = ?", [inspection.workspace.id])?.count ?? -1) === 0
        && Number(queryOne(db, "SELECT COUNT(*) AS count FROM workspace_roots WHERE workspace_id = ?", [inspection.workspace.id])?.count ?? -1) === 0;
    } finally {
      db.close();
    }
  } catch (error) {
    return orphans.map((root) => ({ path: root.path, removed: false, error: `workspace rows could not be verified gone: ${error instanceof Error ? error.message : String(error)}` }));
  }
  for (const root of orphans) {
    if (!rowsGone) {
      results.push({ path: root.path, removed: false, error: "Playbot still holds workspace rows, so the orphaned directory was preserved" });
      continue;
    }
    try {
      const stat = fs.lstatSync(root.path);
      if (!stat.isDirectory() || stat.isSymbolicLink()) throw new Error("path is no longer a real directory");
      if (canonicalPath(root.path) !== root.path) throw new Error("path no longer resolves to the inspected directory");
      if (!pathStrictlyInside(playbotWorktreeStorage(), root.path)) throw new Error("path is outside Playbot's worktree storage");
      if (!orphanGitMetadata(root.path)) throw new Error("directory is no longer an orphan without Git metadata");
      const projectRoot = project.roots.find((candidate) => candidate.id === root.projectRootId);
      if (!projectRoot?.path || gitWorktreeEntries(projectRoot.path).some((entry) => entry.path === root.path)) {
        throw new Error("directory is registered as a Git worktree");
      }
      const inventory = orphanDirectoryInventory(root.path);
      if (inventory.fingerprint !== root.orphan.inventory?.fingerprint) throw new Error("directory contents changed after the immediate safety inspection");
      fs.rmSync(root.path, { recursive: true, force: false, maxRetries: 2 });
      results.push({
        path: root.path,
        removed: !pathPresence(root.path),
        fingerprint: inventory.fingerprint,
        removedFiles: [
          ...(root.orphan.gitMetadata.kind === "dangling-gitdir-file" ? [".git"] : []),
          ...inventory.otherPaths,
          ...inventory.cachePaths,
        ].sort().slice(0, RETIREMENT_PATH_SAMPLE_LIMIT),
        removedFileCount: inventory.fileCount + (root.orphan.gitMetadata.kind === "dangling-gitdir-file" ? 1 : 0),
        pathEvidence: readJson(retirementPathInventory(root).receipt),
      });
    } catch (error) {
      results.push({ path: root.path, removed: false, error: error instanceof Error ? error.message : String(error) });
    }
  }
  return results;
}

function verifiedLandingRecord(root) {
  if (!root.landing) return { projectRootId: root.projectRootId, orphan: Boolean(root.orphan), evidence: null };
  return {
    projectRootId: root.projectRootId,
    evidence: root.landing.evidence ?? "remote",
    remote: root.landing.remote,
    remoteRef: root.landing.remoteRef,
    ...(root.landing.localRef ? { localRef: root.landing.localRef, mainClone: root.landing.mainClone, registry: root.landing.registry } : {}),
    commit: root.landing.commit,
    observedAt: root.landing.observedAt,
    ...(root.pullRequestLanding?.landed ? { landedThrough: root.pullRequestLanding } : {}),
  };
}

function isFrogPileProject(project) {
  if (!project.roots.length) return false;
  return project.roots.every((root) => {
    try {
      const origin = String(git(root.path, ["remote", "get-url", "origin"])).trim();
      return /^(?:https:\/\/github\.com\/|git@github\.com:)Lila-Games-Github\/frogpile(?:\.git)?\/?$/i.test(origin);
    } catch {
      return false;
    }
  });
}

async function retireWorkspace(project, workspace, landingBranch, landingOptions = {}, authorization = null, discardTaskId = null) {
  const inspection = workspaceRetirementEvidence(project, workspace, landingBranch, landingOptions, discardTaskId);
  const plan = authorization ? discardPlan(inspection, authorization) : null;
  if (plan ? !plan.permitted : !inspection.retirable) {
    const refused = plan ? plan.uncovered : inspection.blockers;
    const summary = refused.map((blocker) => `${blocker.code}: ${blocker.message}`).join("; ");
    throw Object.assign(new Error(`Workspace ${workspace.id} failed its immediate retirement safety recheck${plan ? " beyond what the discard authorization covers" : ""}: ${summary}`), {
      data: { inspection: boundedRetirementPaths(inspection), ...(plan ? { uncoveredBlockers: boundedRetirementPaths(plan.uncovered) } : {}) },
    });
  }
  for (const root of inspection.roots) verifyRetirementPathInventory(root);
  const discard = discardRecord(inspection, authorization);
  let baseline;
  try {
    baseline = captureWorkspaceRetirementBaseline(project, workspace, inspection);
  } catch (error) {
    throw Object.assign(new Error(`Workspace ${workspace.id} failed its pre-action retirement baseline: ${error instanceof Error ? error.message : String(error)}`), {
      data: { inspection: boundedRetirementPaths(inspection) },
    });
  }
  const routeBaseline = baseline.routes;
  const ipcPayload = { workspaceId: workspace.id, preserveWorktrees: false };
  const gateValues = JSON.stringify({ system: "playbot-workspace", target: workspace.id });
  const standingLandedFrogPile = !authorization && isFrogPileProject(project)
    && inspection.landingBranch === "development" && inspection.retirable
    && inspection.roots.length > 0
    && inspection.roots.every((root) => root.landing?.remoteRef === "refs/heads/development");
  const gate = spawnSync("python3", [path.join(path.dirname(supervisionSelfScript()), "fm-one-way-gate.py"),
    "consume", "--kind", "deletion", "--values", gateValues,
    ...(standingLandedFrogPile ? ["--scope", "frogpile-landed-workspace"] : [])],
  { env: { ...process.env, FM_HOME: controllerRoot() }, encoding: "utf8", timeout: 10_000 });
  if (gate.status !== 0) {
    throw new Error(gate.stderr?.trim() || `Workspace ${workspace.id} retirement requires a recorded go`);
  }
  let ipcError = null;
  try {
    await playbotInvoke("workspace:delete", ipcPayload);
  } catch (error) {
    ipcError = error instanceof Error ? error.message : String(error);
  }

  if (ipcError) {
    const verification = verifyWorkspaceRetirement(project, inspection);
    const reconciliation = retirementReconciliation(verification, baseline);
    const deletionObserved = retirementDeletionObserved(verification, reconciliation);
    const routes = verification.complete
      ? deactivateWorkspaceRoutes(workspace.id, routeBaseline)
      : observeWorkspaceRoutes(workspace.id, routeBaseline);
    const retryWarning = "Do not retry workspace deletion blindly; inspect the workspace and this reconciliation evidence first.";
    const audit = {
      at: nowIso(),
      project: { id: project.id, name: project.name },
      workspace: inspection.workspace,
      workspacePaths: inspection.roots.map((root) => root.path),
      deletedPaths: reconciliation.removed.directories,
      remainingPaths: reconciliation.remaining.directories,
      heads: inspection.roots.map((root) => ({ projectRootId: root.projectRootId, path: root.path, ...root.head })),
      landingBranch: inspection.landingBranch,
      verifiedLandingCommits: inspection.roots.map(verifiedLandingRecord),
      discard,
      affectedLaneRoutes: routes.affected,
      ipc: { channel: "workspace:delete", payload: ipcPayload, succeeded: false, error: ipcError },
      baseline,
      verification,
      reconciliation,
      deletionObserved,
      retryWarning,
      routeProblems: routes.problems,
      routeAfter: routes.after,
      routeReconciliation: routes.reconciliation,
    };
    let auditResult;
    try {
      auditResult = { appended: true, path: appendRetirementAudit(audit) };
    } catch (error) {
      auditResult = { appended: false, path: retirementAuditPath(), error: error instanceof Error ? error.message : String(error) };
    }
    const inventoryProblems = retainAuditedPathInventories(inspection);
    const failure = {
      deleted: verification.complete,
      partialAction: deletionObserved && !verification.complete,
      workspace: inspection.workspace,
      landingBranch: inspection.landingBranch,
      discard,
      ipc: { channel: "workspace:delete", payload: ipcPayload, succeeded: false, error: ipcError },
      baseline,
      verification,
      reconciliation,
      routes,
      audit: auditResult,
      postActionComplete: false,
      retryWarning,
      problems: [
        `Playbot workspace:delete rejected: ${ipcError}`,
        ...verification.problems,
        ...routes.problems,
        ...(auditResult.appended ? [] : [`Audit record could not be appended: ${auditResult.error}`]),
        ...inventoryProblems,
      ],
    };
    const outcome = verification.complete ? "deletion occurred despite the rejection" : deletionObserved ? "partial deletion occurred" : "no removal was verified";
    throw Object.assign(new Error(`Playbot workspace:delete rejected for ${workspace.id}; ${outcome}. ${retryWarning}`), { data: failure });
  }

  const orphanCleanup = removeOrphanedDirectories(project, inspection);
  const verification = verifyWorkspaceRetirement(project, inspection);
  const reconciliation = retirementReconciliation(verification, baseline);
  const routes = verification.complete
    ? deactivateWorkspaceRoutes(workspace.id, routeBaseline)
    : observeWorkspaceRoutes(workspace.id, routeBaseline);
  const deletionObserved = retirementDeletionObserved(verification, reconciliation);
  const deletedPaths = reconciliation.removed.directories;
  const retryWarning = verification.complete
    ? null
    : "Do not retry workspace deletion blindly; inspect the workspace and this reconciliation evidence first.";
  const audit = {
    at: nowIso(),
    project: { id: project.id, name: project.name },
    workspace: inspection.workspace,
    workspacePaths: inspection.roots.map((root) => root.path),
    deletedPaths,
    remainingPaths: reconciliation.remaining.directories,
    heads: inspection.roots.map((root) => ({ projectRootId: root.projectRootId, path: root.path, ...root.head })),
    landingBranch: inspection.landingBranch,
    verifiedLandingCommits: inspection.roots.map(verifiedLandingRecord),
    discard,
    affectedLaneRoutes: routes.affected,
    ipc: { channel: "workspace:delete", payload: ipcPayload, succeeded: true },
    orphanCleanup,
    baseline,
    verification,
    reconciliation,
    deletionObserved,
    retryWarning,
    routeProblems: routes.problems,
    routeAfter: routes.after,
    routeReconciliation: routes.reconciliation,
  };
  let auditResult;
  try {
    auditResult = { appended: true, path: appendRetirementAudit(audit) };
  } catch (error) {
    auditResult = { appended: false, path: retirementAuditPath(), error: error instanceof Error ? error.message : String(error) };
  }
  const inventoryProblems = retainAuditedPathInventories(inspection);
  const problems = [
    ...orphanCleanup.filter((entry) => !entry.removed).map((entry) => `Orphaned directory ${entry.path} was not removed: ${entry.error ?? "still present"}`),
    ...verification.problems,
    ...routes.problems,
    ...(auditResult.appended ? [] : [`Audit record could not be appended: ${auditResult.error}`]),
    ...inventoryProblems,
  ];
  return {
    deleted: verification.complete,
    partialAction: !verification.complete,
    workspace: inspection.workspace,
    landingBranch: inspection.landingBranch,
    ipc: { channel: "workspace:delete", payload: ipcPayload, succeeded: true },
    discard,
    orphanCleanup,
    baseline,
    verification,
    reconciliation,
    deletionObserved,
    routes,
    audit: auditResult,
    postActionComplete: problems.length === 0,
    retryWarning,
    problems,
  };
}

// An explicit workspace selector is resolved against the project's ACTIVE
// workspaces, so the unscoped project-wide search applies the same filter: a
// chat in an archived workspace is out of scope, so it is neither addressable
// nor able to make an active chat's title ambiguous.
//
// This is the ONE place that owns which chats are in scope, and every reader
// that offers a chat to a caller goes through it - with a project id to scope to
// one project, or with null to serve every live project - so a chat one reader
// offers is by construction resolvable by another. Copying the scope rule per
// call site is what let the parked detector hand back candidates its own
// confirming read then refused. A reader that genuinely needs a wider scope asks
// for it explicitly against threadRows().
function threadsForProject(projectId = null, workspaceId = null, includeArchived = false) {
  const liveProjects = new Set(topology().map((project) => project.id));
  return threadRows().filter((row) => liveProjects.has(row.project_id)
    && (!projectId || row.project_id === projectId)
    && (workspaceId ? row.workspace_id === workspaceId : row.archive_state === "active")
    && (includeArchived || !row.archived));
}

function threadWorkspaces(project, selector, includeArchived = false) {
  const workspaces = selector
    ? [resolveWorkspace(project, selector)]
    : project.workspaces.filter((workspace) => workspace.archiveState === "active");
  const rows = threadsForProject(project.id, null, includeArchived);
  return workspaces.map((workspace) => ({
    ...workspace,
    threads: rows.filter((row) => row.workspace_id === workspace.id).map(publicThread),
  }));
}

// The explicit wider scope threadsForProject's note points at, and the ONE place
// that owns it: an exact thread id, wherever that chat lives. Selecting a chat
// out of a caller's request is resolution and belongs in the scoped accessor;
// this is for a chat that is already identified - a registered lane's supervisor
// or worker, or a row being re-read for fresh persisted state after it was
// resolved and acted on. Re-applying the resolution scope there would refuse a
// chat the caller was already acting on, and after a completed write it would
// report a failure for work that succeeded.
function threadRowById(threadId) {
  const rows = threadId ? threadRows().filter((row) => row.thread_id === threadId && !row.archived) : [];
  return rows.length === 1 ? rows[0] : null;
}

function refreshThread(row) {
  const fresh = threadRowById(row.thread_id);
  if (!fresh) throw new Error(`Thread ${row.thread_id} is no longer readable in Playbot state; use list_threads to see the chats its project holds`);
  return fresh;
}

function publicThread(row) {
  return {
    id: row.thread_id,
    title: row.title,
    projectId: row.project_id,
    project: row.project_name,
    workspaceId: row.workspace_id,
    workspace: row.workspace_name || (row.workspace_kind === "local" ? "Main" : row.workspace_id),
    sessionId: row.session_id,
    status: row.agent_status,
    model: row.execution_model ?? null,
    reasoningEffort: row.execution_reasoning_level ?? null,
    // Playbot holds undeliverable messages in a persisted queue the sender never
    // sees, so every chat view reports how many are still waiting.
    queuedCount: queuedMessageCount(row.pending_queue_json),
    hasUnread: Boolean(row.has_unread),
    isActive: Boolean(row.is_active),
    archived: Boolean(row.archived),
    ephemeral: Boolean(row.ephemeral),
    updatedAt: row.updated_at,
    url: `playbot://workspace/${row.workspace_id}/thread/${row.thread_id}`,
  };
}

function resolveThread(projectId, workspaceId, selector, includeArchived = false) {
  const rows = threadsForProject(projectId, workspaceId, includeArchived);
  if (!selector) throw new Error("thread is required; use list_threads or create_chat");
  const raw = String(selector).trim();
  const exact = rows.filter((row) => row.thread_id === raw || row.session_id === raw);
  if (exact.length === 1) return exact[0];
  if (exact.length > 1) throw new Error(`Ambiguous thread id '${raw}': ${exact.map((row) => row.thread_id).join(", ")}`);
  const byTitle = rows.filter((row) => row.title.toLowerCase() === raw.toLowerCase());
  if (byTitle.length === 1) return byTitle[0];
  if (byTitle.length > 1) throw new Error(`Ambiguous thread title '${raw}': ${byTitle.map((row) => row.thread_id).join(", ")}`);
  const scope = workspaceId ? `workspace ${workspaceId}` : `project ${projectId}`;
  throw new Error(`Thread not found in ${scope}: ${raw}; use list_threads to see the chats it holds`);
}

// A thread selector already identifies one chat, so the workspace it lives in
// is derived from the matched row rather than guessed. Resolving the workspace
// first made every request without an explicit workspace fall back to whichever
// workspace happened to be selected in the Playbot UI, and then scoped the
// thread lookup to that one workspace - so a chat anywhere else reported
// "Thread not found" even though the caller had named it exactly. An explicit
// workspace selector still narrows the lookup and still fails closed when it
// does not match.
function resolveThreadInProject(project, workspaceSelector, threadSelector, includeArchived = false) {
  const workspaceId = workspaceSelector ? resolveWorkspace(project, workspaceSelector).id : null;
  return resolveThread(project.id, workspaceId, threadSelector, includeArchived);
}

class CdpClient {
  constructor(socket) {
    this.socket = socket;
    this.nextId = 0;
    this.pending = new Map();
    socket.onmessage = (event) => {
      const message = JSON.parse(event.data);
      if (!message.id || !this.pending.has(message.id)) return;
      const { resolve } = this.pending.get(message.id);
      this.pending.delete(message.id);
      resolve(message);
    };
  }

  async send(method, params = {}, timeoutMs = 0) {
    const id = ++this.nextId;
    const result = new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
    this.socket.send(JSON.stringify({ id, method, params }));
    if (!timeoutMs) return result;
    let timer;
    try {
      return await Promise.race([
        result,
        new Promise((_, reject) => { timer = setTimeout(() => reject(new Error(`Playbot ${method} read timed out`)), timeoutMs); }),
      ]);
    } finally {
      clearTimeout(timer);
      this.pending.delete(id);
    }
  }

  async evaluate(expression, timeoutMs = 0) {
    const response = await this.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: true,
      userGesture: false,
    }, timeoutMs);
    if (response.error) throw new Error(response.error.message || "CDP evaluation failed");
    if (response.result?.exceptionDetails) {
      throw new Error(response.result.exceptionDetails.exception?.description || response.result.exceptionDetails.text || "Playbot IPC evaluation failed");
    }
    return response.result?.result?.value;
  }

  close() {
    this.socket.close();
  }
}

async function connectCdp(url, readTimeoutMs = 0) {
  const socket = new WebSocket(url);
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error("Timed out connecting to Playbot DevTools")), 2_500);
    socket.onopen = () => {
      clearTimeout(timer);
      resolve();
    };
    socket.onerror = () => {
      clearTimeout(timer);
      reject(new Error("Could not connect to Playbot DevTools"));
    };
  });
  const client = new CdpClient(socket);
  try { await client.send("Runtime.enable", {}, readTimeoutMs); } catch (error) { client.close(); throw error; }
  return client;
}

async function withPlaybotPage(callback, readTimeoutMs = 0) {
  const portFile = path.join(desktopDir(), "DevToolsActivePort");
  if (!fs.existsSync(portFile)) throw new Error(`Playbot DevTools port not found: ${portFile}`);
  const port = fs.readFileSync(portFile, "utf8").split(/\r?\n/, 1)[0].trim();
  const response = await fetch(`http://127.0.0.1:${port}/json`, { signal: AbortSignal.timeout(2_500) });
  const targets = (await response.json()).filter((target) => target.type === "page" && target.webSocketDebuggerUrl);
  for (const target of targets) {
    const client = await connectCdp(target.webSocketDebuggerUrl, readTimeoutMs);
    try {
      const usable = await client.evaluate("Boolean(window.electronAPI && typeof window.electronAPI.invoke === 'function')", readTimeoutMs);
      if (usable) return await callback(client);
    } finally {
      client.close();
    }
  }
  throw new Error("No Playbot project renderer exposes electronAPI.invoke");
}

// Playbot 0.163 throws the routing rejection inside the renderer, so CDP
// reports it as a stack description ("Error: <channel> names no computer.\n
// at ..."); older builds reported the bare message. Compare only the first
// line with its "Error: " and Electron remote-method wrappers removed, so no
// other rejection triggers the retry.
function isNoComputerRejection(message, channel) {
  const firstLine = String(message ?? "").split(/\r?\n/, 1)[0]
    .replace(/^(Uncaught \(in promise\) )?Error: /, "")
    .replace(/^Error invoking remote method '[^']*': (Error: )?/, "");
  return firstLine === `${channel} names no computer.`;
}

// The exact routing rejection is side-effect free. Retry it with Playbot's
// local-computer selector, then keep that selector for this process.
async function playbotInvoke(channel, payload) {
  const invoke = () => {
    const computer = detectedComputerRouting ? ', { computer: "this" }' : '';
    return withPlaybotPage((client) => client.evaluate(`window.electronAPI.invoke(${JSON.stringify(channel)}, ${JSON.stringify(payload)}${computer})`));
  };
  try {
    return await invoke();
  } catch (error) {
    if (detectedComputerRouting || !isNoComputerRejection(error instanceof Error ? error.message : String(error), channel)) throw error;
    detectedComputerRouting = true;
    return invoke();
  }
}

// Playbot renamed its MCP server IPC channels from `codex:mcpServers:*` to
// `mcpServers:*` (0.145.0 serves only the unprefixed names). A missing-handler
// rejection runs no Playbot code, so trying the current name first and falling
// back to the legacy name only on that rejection is side-effect free on both.
const MCP_SERVER_CHANNEL_PREFIXES = ["mcpServers", "codex:mcpServers"];
let detectedMcpServerChannelPrefix = null;

async function mcpServersInvoke(operation, payload) {
  const prefixes = detectedMcpServerChannelPrefix ? [detectedMcpServerChannelPrefix] : MCP_SERVER_CHANNEL_PREFIXES;
  let lastError;
  for (const prefix of prefixes) {
    try {
      const result = await playbotInvoke(`${prefix}:${operation}`, payload);
      detectedMcpServerChannelPrefix = prefix;
      return result;
    } catch (error) {
      if (!isMissingIpcChannel(error instanceof Error ? error.message : String(error))) throw error;
      lastError = error;
    }
  }
  throw lastError;
}

// These readers enumerate detected projects and peek existing sessions; they do
// not activate a project, resume a chat, or start an engine instance.
//
// The engine snapshot IPC contract is classified by capability, never by an
// app-version allowlist. An allowlist strands every engine-dependent lane on the
// next Playbot upgrade until someone extends it, which happened twice in six
// weeks. Instead the channel is called and its response shape validated, so a
// version this file has never seen is admitted when the contract it actually
// exposes matches. A version on the verified list is still reported as
// version-verified; any other admitted version rests on that probe alone and
// says so. A missing channel, a changed shape, a failed call, and an unreachable
// bridge each keep their own status and stay fail-closed.
const ENGINE_IPC_CHANNEL = "engine:listWorkspaceProjects";
const ENGINE_IPC_VERIFIED_VERSION_LIST = ["0.117.0", "0.124.0", "0.129.0"];
const ENGINE_IPC_VERIFIED_VERSIONS = `${ENGINE_IPC_VERIFIED_VERSION_LIST.slice(0, -1).join(", ")}, and ${ENGINE_IPC_VERIFIED_VERSION_LIST.at(-1)}`;

// One probe per readiness read: the first engine:listWorkspaceProjects call both
// reads the projects and classifies the contract, so the probe costs no extra
// IPC. Only the first completed attempt decides the status.
function engineContract(appVersion) {
  return {
    channel: ENGINE_IPC_CHANNEL,
    status: "unprobed",
    observedVersion: appVersion ?? null,
    verifiedVersions: ENGINE_IPC_VERIFIED_VERSIONS,
    detail: "No engine IPC call completed, so the contract this Playbot exposes was not classified.",
  };
}

function classifyEngineContract(contract, status, detail) {
  if (contract.status !== "unprobed") return;
  contract.status = status;
  contract.detail = detail;
}

async function engineReadInvoke(channel, payload) {
  return withPlaybotPage((client) => client.evaluate(`window.electronAPI.invoke(${JSON.stringify(channel)}, ${JSON.stringify(payload)})`, 2_500), 2_500);
}

async function engineReadiness(project, workspace) {
  const app = { version: null, verifiedVersions: ENGINE_IPC_VERIFIED_VERSIONS };
  const errors = [];
  // app:metadata is the bridge proof, and it is free: it already runs. Reading
  // persisted Playbot state can succeed while the live DevTools bridge to the
  // running app is gone, and those two faults have different recoveries, so the
  // report states the bridge separately from the engine contract.
  const bridge = { channel: "app:metadata", status: "unreachable", detail: "Playbot's own DevTools bridge was not reached, so no live Playbot or engine state could be read." };
  try {
    const metadata = await engineReadInvoke("app:metadata", undefined);
    if (typeof metadata?.version === "string") app.version = metadata.version.trim();
    bridge.status = "reachable";
    bridge.detail = "Playbot answered app:metadata over its own DevTools bridge, so live Playbot state can be read.";
  } catch (error) {
    errors.push({ source: "app:metadata", message: error.message });
    bridge.detail = `Playbot's own DevTools bridge could not be reached (${error.message}), so the engine IPC contract was never classified.`;
  }
  const bundle = engineBundle(app.version);
  const contract = engineContract(app.version);
  const detected = [];
  if (!workspace.roots.length || workspace.roots.length !== project.roots.length) errors.push({ source: "workspace-roots", message: "Workspace root coverage is incomplete." });
  const seenRoots = new Set();
  for (const root of workspace.roots) {
    if (!project.roots.some((candidate) => candidate.id === root.projectRootId) || seenRoots.has(root.projectRootId)) {
      errors.push({ source: "workspace-roots", message: "Workspace root identity is unknown or duplicated." });
      continue;
    }
    seenRoots.add(root.projectRootId);
    // Without a reachable bridge no channel can be called at all, so the contract
    // is left unclassified rather than reported as a channel fault.
    if (bridge.status !== "reachable") continue;
    let projects;
    try {
      projects = await engineReadInvoke(ENGINE_IPC_CHANNEL, { workspacePath: root.path });
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      // A channel Playbot no longer registers, a call that did not answer, and
      // an unreachable bridge are three different faults, so they never share
      // one status.
      classifyEngineContract(contract, isMissingIpcChannel(message) ? "channel-missing" : "call-failed",
        isMissingIpcChannel(message)
          ? `Playbot does not register ${ENGINE_IPC_CHANNEL}, so the engine snapshot contract this tool reads is gone.`
          : `${ENGINE_IPC_CHANNEL} did not answer for ${root.path} (${message}), so its contract could not be classified.`);
      errors.push({ source: root.path, message });
      continue;
    }
    if (!Array.isArray(projects) || projects.some((item) => !item || typeof item.engineKind !== "string" || typeof item.projectPath !== "string" || !path.isAbsolute(item.projectPath))) {
      classifyEngineContract(contract, "shape-changed", `${ENGINE_IPC_CHANNEL} answered for ${root.path} with a shape this tool cannot read, so the engine snapshot contract changed.`);
      errors.push({ source: root.path, message: "Engine discovery returned an unreadable project list" });
      continue;
    }
    const versionVerified = ENGINE_IPC_VERIFIED_VERSION_LIST.includes(app.version);
    classifyEngineContract(contract, versionVerified ? "version-verified" : "capability-verified",
      versionVerified
        ? `Playbot ${app.version} is a verified version and ${ENGINE_IPC_CHANNEL} returned the contract this tool reads.`
        : `Playbot ${app.version ?? "an unconfirmed version"} is not on the verified list (${ENGINE_IPC_VERIFIED_VERSIONS}), but ${ENGINE_IPC_CHANNEL} returned the contract this tool reads, so the engine snapshot IPC is compatible on capability evidence alone. Re-verify this version and add it to the verified list once a focused read confirms the whole engine surface.`);
    try {
      for (const item of projects.filter((item) => item.engineKind === "godot")) {
        const relative = path.relative(canonicalPath(root.path), canonicalPath(item.projectPath));
        if (relative === ".." || relative.startsWith(`..${path.sep}`) || path.isAbsolute(relative)) throw new Error("Detected engine project lies outside its workspace root");
        if (!detected.some((candidate) => candidate.projectPath === item.projectPath)) detected.push(item);
      }
    } catch (error) { errors.push({ source: root.path, message: error.message }); }
  }
  if (bridge.status !== "reachable") errors.push({ source: ENGINE_IPC_CHANNEL, message: "No engine read was attempted: Playbot's own DevTools bridge was not reached." });
  else if (contract.status === "unprobed") classifyEngineContract(contract, "unprobed", "No workspace root was probed, so the engine IPC contract was not classified.");
  return engineReadinessReport(app, bundle, workspace, detected, errors, { bridge, contract });
}

// Addon preservation needs only bundle identity and file comparison, so it
// discovers Godot projects from Git rather than the version-pinned engine IPC.
function playbotAddonProjects(root) {
  const listed = git(root, ["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", ":(glob)**/project.godot"]).split("\0").filter(Boolean);
  return [...new Set(listed.map((file) => path.join(root, path.dirname(file))))]
    .filter((project) => fs.lstatSync(path.join(project, "addons/playbot"), { throwIfNoEntry: false }));
}

async function addonReadiness(root) {
  const projectPaths = playbotAddonProjects(root);
  const app = { version: null };
  const errors = [];
  if (!projectPaths.length) return addonPreservationReport(app, null, projectPaths, errors);
  try {
    const metadata = await engineReadInvoke("app:metadata", undefined);
    if (typeof metadata?.version === "string") app.version = metadata.version.trim();
  } catch (error) { errors.push({ source: "app:metadata", message: error.message }); }
  return addonPreservationReport(app, engineBundle(app.version), projectPaths, errors);
}

function engineDependentRequest(args) {
  if (args.engineDependent !== undefined && typeof args.engineDependent !== "boolean") throw new Error("engineDependent must be a boolean; false explicitly declares file-only work");
  return args.engineDependent !== false;
}

// Rendered editor evidence is a separate capability from engine execution: a
// headless engine runs code but refuses screenshots. A brief that needs the
// screenshots says so here so the refusal happens before dispatch instead of at
// review, when the captures turn out to be impossible.
function graphicalCaptureRequest(args, engineDependent) {
  if (args.requiresGraphicalCapture !== undefined && typeof args.requiresGraphicalCapture !== "boolean") throw new Error("requiresGraphicalCapture must be a boolean; omission declares that the task's completion needs no rendered editor evidence");
  const requiresGraphicalCapture = args.requiresGraphicalCapture === true;
  if (requiresGraphicalCapture && !engineDependent) throw new Error("requiresGraphicalCapture needs the engine readiness read that engineDependent=false explicitly declines; declare engine work, or omit requiresGraphicalCapture for a task whose completion needs no rendered editor evidence");
  return requiresGraphicalCapture;
}

async function requireEngineReadiness(project, workspace, createdWorker = null, { requiresGraphicalCapture = false } = {}) {
  const report = await engineReadiness(project, workspace);
  const created = createdWorker ? ` Chat ${createdWorker.thread_id} remains in workspace ${workspace.id}; inspect this pair before retrying so no second pair is created.` : "";
  if (!report.ready || report.verdict !== "ready") {
    // The refusal names which half failed, because a bridge that never answered
    // and a contract that changed need different repairs, and the fallback route
    // is stated rather than left to be inferred.
    throw new Error(`Engine readiness ${report.verdict} in workspace ${workspace.id} (Playbot bridge ${report.ipc.bridge.status}; engine snapshot contract ${report.ipc.contract.status}); dispatch stopped before sending.${created} Use get_engine_readiness for the evidence, or route engine validation to an ordinary worker whose instructions permit the project's pinned native validation route. ${JSON.stringify(report)}`);
  }
  if (requiresGraphicalCapture) {
    const unavailable = report.projects.filter((candidate) => candidate.graphicalCapture.status === "unavailable");
    if (unavailable.length) {
      throw new Error(`Graphical capture is unavailable in workspace ${workspace.id}: ${unavailable.map((candidate) => `${candidate.storedPath} (${candidate.graphicalCapture.reason})`).join(", ")}. A headless engine's display driver cannot supply rendered editor screenshots, so a task that requires them cannot be completed here.${created} Dispatch it to an ordinary worker that can render and capture the editor, or drop requiresGraphicalCapture if the task's completion needs no rendered editor evidence. ${JSON.stringify(report.ipc)}`);
    }
  }
  return report;
}

function createThreadId() {
  return `chat-lane-${Date.now()}-${crypto.randomBytes(4).toString("hex")}`;
}

// This incomplete new-workspace launch is rejected by every known launch
// schema before a handler can create anything. A missing threads:launch handler
// selects a second probe for threads:launchTask; two missing handlers select
// the pre-0.94 channels. Every unknown response refuses.
const CHAT_API_PROBE = { destination: { kind: "new-workspace", workspace: {} } };
let detectedChatApi = null;
let detectedWorkspaceLaunchSchema = null;
let detectedComputerRouting = false;

async function chatCreationApi() {
  if (detectedChatApi) return detectedChatApi;
  const probe = async (channel) => withPlaybotPage((client) => client.evaluate(
    `window.electronAPI.invoke(${JSON.stringify(channel)}, ${JSON.stringify(CHAT_API_PROBE)}${detectedComputerRouting ? ', { computer: "this" }' : ''}).then(() => ({ accepted: true }), (error) => ({ accepted: false, message: String((error && error.message) || error) }))`
  ));
  let channel = "threads:launch";
  let outcome = await probe(channel);
  if (!outcome || outcome.accepted !== false) throw new Error(`Playbot accepted the ${channel} capability probe; refusing to guess the chat-creation API`);
  if (outcome.message === `${channel} names no computer.`) {
    detectedComputerRouting = true;
    outcome = await probe(channel);
    if (!outcome || outcome.accepted !== false || outcome.message === `${channel} names no computer.`) {
      throw new Error(`Playbot did not reject the ${channel} computer-scoped capability probe with a known schema; refusing to guess`);
    }
  }
  if (isMissingIpcChannel(outcome.message ?? "")) {
    channel = "threads:launchTask";
    outcome = await probe(channel);
    if (!outcome || outcome.accepted !== false) throw new Error(`Playbot accepted the ${channel} capability probe; refusing to guess the chat-creation API`);
  }
  const message = outcome.message ?? "";
  let issues = null;
  try {
    issues = JSON.parse(message.slice(message.indexOf("[")));
  } catch {
    // Older Playbot builds may format validation errors as plain text.
  }
  const workspaceIssue = (field) => Array.isArray(issues) && issues.some((issue) =>
    JSON.stringify(issue?.path) === JSON.stringify(["destination", "workspace", field]));
  const modeIssue = Array.isArray(issues) && issues.some((issue) =>
    JSON.stringify(issue?.path) === JSON.stringify(["destination", "workspace", "mode"])
    && JSON.stringify(issue?.values) === JSON.stringify(["open", "from", "copy"]));
  if (isMissingIpcChannel(message)) {
    detectedChatApi = "openThread";
  } else if (modeIssue || (/\bmode\b/i.test(message) && /open.*from.*copy/i.test(message) && !workspaceIssue("strategy"))) {
    detectedChatApi = channel === "threads:launchTask" ? "launchTask" : "launch";
    detectedWorkspaceLaunchSchema = "mode";
  } else if ((workspaceIssue("strategy") || /\bstrategy\b/i.test(message)) && /\bproject\b/i.test(message) && !workspaceIssue("mode")) {
    if (channel !== "threads:launch") throw new Error(`Playbot rejected the ${channel} capability probe with an unknown workspace schema; refusing to guess: ${message}`);
    detectedChatApi = "launch";
    detectedWorkspaceLaunchSchema = "strategy";
  } else {
    throw new Error(`Playbot rejected the ${channel} capability probe with an unknown workspace schema; refusing to guess: ${message}`);
  }
  return detectedChatApi;
}

function workspaceCreatePayload(projectId, { name, baseBranch, branch } = {}) {
  const trimmed = (value) => String(value ?? "").trim();
  const payload = { strategy: "project", projectId };
  if (trimmed(name)) payload.name = trimmed(name);
  if (trimmed(branch)) payload.branch = trimmed(branch);
  if (trimmed(baseBranch)) payload.baseBranch = trimmed(baseBranch);
  return payload;
}

function workspaceLaunchPayload(projectId, options = {}) {
  if (detectedWorkspaceLaunchSchema === "strategy") return workspaceCreatePayload(projectId, options);
  if (detectedWorkspaceLaunchSchema !== "mode") throw new Error("Playbot workspace launch schema is unknown; refusing to guess");
  const trimmed = (value) => String(value ?? "").trim();
  if (trimmed(options.name)) {
    throw new Error("This Playbot threads:launch schema cannot carry a workspace name; omit name and use Playbot's generated name");
  }
  return {
    projectId,
    mode: "from",
    ...(trimmed(options.baseBranch) ? { baseRef: trimmed(options.baseBranch) } : {}),
    ...(trimmed(options.branch) ? { branch: trimmed(options.branch) } : {}),
  };
}

function requestedWorkerProfile(model, reasoningEffort) {
  if (model == null && reasoningEffort == null) return null;
  if (typeof model !== "string" || !model.trim()) {
    throw new Error("model is required when selecting a worker model or reasoningEffort");
  }
  let catalog;
  try {
    catalog = JSON.parse(fs.readFileSync(modelCatalogPath(), "utf8"));
  } catch (error) {
    throw new Error(`Playbot model catalog is unreadable at ${modelCatalogPath()}: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (!Array.isArray(catalog?.models)) {
    throw new Error(`Playbot model catalog at ${modelCatalogPath()} has no models list`);
  }
  const selectable = (candidate) => candidate?.visibility !== "hide";
  const selected = catalog.models.find((candidate) => candidate?.slug === model);
  if (!selected || !selectable(selected)) {
    const known = catalog.models.filter(selectable).map((candidate) => candidate?.slug).filter((slug) => typeof slug === "string").sort();
    const reason = selected ? `Playbot model '${model}' is hidden from Playbot's model picker and cannot be selected` : `Unknown Playbot model '${model}'`;
    throw new Error(`${reason}; selectable catalog models: ${known.join(", ") || "none"}`);
  }
  const supported = Array.isArray(selected.supported_reasoning_levels)
    ? selected.supported_reasoning_levels
      .map((level) => typeof level === "string" ? level : level?.effort)
      .filter((effort) => typeof effort === "string")
    : [];
  const effort = reasoningEffort == null ? selected.default_reasoning_level : reasoningEffort;
  if (typeof effort !== "string" || !supported.includes(effort)) {
    throw new Error(`Unsupported reasoningEffort '${String(effort)}' for Playbot model '${model}'; supported levels: ${supported.join(", ") || "none"}`);
  }
  return {
    planningModel: model,
    planningReasoningLevel: effort,
    executionModel: model,
    executionReasoningLevel: effort,
    modeProfilesLinked: true,
  };
}

function readBackWorkspace(project, workspaceId) {
  const fresh = topology().find((candidate) => candidate.id === project.id)
    ?.workspaces.find((workspace) => workspace.id === workspaceId);
  if (!fresh) throw new Error(`Created workspace ${workspaceId} is not visible in Playbot state yet`);
  return fresh;
}

function taskWorkspaceIntent(project, options = {}) {
  const primary = project.roots.find((root) => root.id === project.defaultWorkingRootId);
  if (!primary || !project.roots.length) throw new Error(`Project ${project.id} has no readable default working root; refusing to guess a Playbot new-chat intent`);
  const base = String(options.baseBranch ?? primary.defaultBranch ?? "").trim();
  if (!base || project.roots.some((root) => !String(options.baseBranch ?? root.defaultBranch ?? "").trim())) {
    throw new Error(`Project ${project.id} has no readable base branch for every root; refusing to guess a Playbot new-chat intent`);
  }
  return {
    projectId: project.id,
    primary: { projectRootId: primary.id, source: { kind: "branch", branch: base } },
    otherRoots: project.roots.filter((root) => root.id !== primary.id).map((root) => ({ projectRootId: root.id, branch: String(options.baseBranch ?? root.defaultBranch).trim() })),
    action: "fork",
    includeLocalChanges: false,
  };
}

async function launchTaskWorkspace(project, options, thread, settleTimeoutMs) {
  const intent = taskWorkspaceIntent(project, options);
  const priorWorkspaceIds = new Set(project.workspaces.map((workspace) => workspace.id));
  const planned = await playbotInvoke("workspace:planNewChat", intent);
  if (planned?.destination?.kind !== "new-workspace" || planned.destination.workspace?.projectId !== project.id) {
    throw new Error(`Playbot did not plan a new workspace for project ${project.id}; refusing to guess the launch destination`);
  }
  const launched = await playbotInvoke("threads:launchTask", {
    destination: { kind: "new-chat", intent },
    ...thread,
    activate: false,
  });
  const workspaceId = launched?.workspaceId;
  const threadId = launched?.threadId;
  if (!workspaceId || !threadId) throw new Error("Playbot did not return the launched workspace and chat ids");
  if (priorWorkspaceIds.has(workspaceId)) {
    throw new Error(`Playbot created chat ${threadId} in existing workspace ${workspaceId} after planning a new one; no branch was renamed, and the caller must inspect this pair before retrying`);
  }
  try {
    await verifyCreatedWorkspaceRootCoverage(project.id, workspaceId, settleTimeoutMs, { threadId });
    const branch = String(options.branch ?? "").trim();
    if (branch) await playbotInvoke("workspace:renameBranch", { workspaceId, newBranch: branch });
    const name = String(options.name ?? "").trim();
    if (name) await playbotInvoke("workspace:update", { id: workspaceId, changes: { name } });
  } catch (error) {
    throw new Error(`Workspace ${workspaceId} and chat ${threadId} were created, but workspace finalization failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  return { workspaceId, threadId };
}

// verifyRootCoverage is false only when a caller (dispatch) immediately
// performs its own, richer post-creation settle-and-refuse check; every other
// caller needs this function to be the one place that confirms coverage.
async function createWorkspace(project, options = {}, verifyRootCoverage = true) {
  // Resolved before anything is created, so a malformed settle budget is a
  // configuration error up front instead of a refusal that has already left a
  // workspace behind.
  const settleTimeoutMs = verifyRootCoverage ? workspaceRootsSettleTimeoutMs() : null;
  if (await chatCreationApi() === "openThread") {
    const created = await playbotInvoke("workspace:create", workspaceCreatePayload(project.id, options));
    const workspaceId = created?.id;
    if (!workspaceId) throw new Error("Playbot did not return the created workspace id");
    if (verifyRootCoverage) await verifyCreatedWorkspaceRootCoverage(project.id, workspaceId, settleTimeoutMs);
    return readBackWorkspace(project, workspaceId);
  }
  if (detectedChatApi === "launchTask") {
    const { workspaceId, threadId } = await launchTaskWorkspace(project, options, {
      title: "Firstmate workspace setup", approvalMode: "default", planMode: false,
    }, settleTimeoutMs ?? workspaceRootsSettleTimeoutMs());
    try {
      await playbotInvoke("threads:archive", { threadId });
    } catch (error) {
      throw new Error(`Workspace ${workspaceId} was created, but archiving its setup chat ${threadId} failed: ${error instanceof Error ? error.message : String(error)}`);
    }
    return readBackWorkspace(project, workspaceId);
  }
  const launch = await playbotInvoke("threads:launch", {
    destination: { kind: "new-workspace", workspace: workspaceLaunchPayload(project.id, options) },
    thread: { title: "Firstmate workspace setup", approvalMode: "default", planMode: false },
    activate: false,
  });
  const workspaceId = launch?.workspace?.id;
  const placeholderThreadId = launch?.thread?.id;
  if (!workspaceId || !placeholderThreadId) throw new Error("Playbot did not return the launched workspace and chat ids");
  try {
    await playbotInvoke("threads:archiveThread", { threadId: placeholderThreadId, nextActiveThreadId: null });
  } catch (error) {
    throw new Error(`Workspace ${workspaceId} was created, but archiving its setup chat ${placeholderThreadId} failed: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (verifyRootCoverage) await verifyCreatedWorkspaceRootCoverage(project.id, workspaceId, settleTimeoutMs);
  return readBackWorkspace(project, workspaceId);
}

function assertNewWorkspaceRequest(name, args) {
  const request = args.newWorkspace;
  const eligible = name === "create_chat" || name === "dispatch";
  if (request === undefined || !eligible) return false;
  if (typeof request !== "object" || request === null || Array.isArray(request)) {
    throw new Error("newWorkspace must be an object with optional name, baseBranch, and branch");
  }
  if (args.workspace) throw new Error("Provide workspace or newWorkspace, not both");
  if (name === "dispatch" && args.thread) throw new Error("thread cannot be combined with newWorkspace; a just-created workspace has no existing chats");
  return true;
}

// verifyNewWorkspaceCoverage is false only when a caller (dispatch) immediately
// performs its own, richer post-creation settle-and-refuse check on the
// workspace this call creates; every other caller needs this function to be
// the one place that confirms coverage.
async function createChat({ project, workspace, newWorkspace, title, approvalMode = "full-access", planMode = false, model, reasoningEffort, workerProfile = requestedWorkerProfile(model, reasoningEffort), verifyNewWorkspaceCoverage = true }) {
  const projects = topology();
  const targetProject = resolveProject(project, projects);
  const cleanTitle = String(title ?? "").trim();
  if (!cleanTitle) throw new Error("title must not be blank; Playbot requires a non-empty chat title");
  if (await chatCreationApi() === "launchTask") {
    const settleTimeoutMs = newWorkspace === undefined ? null : workspaceRootsSettleTimeoutMs();
    const launched = newWorkspace === undefined
      ? await playbotInvoke("threads:launchTask", {
        destination: { kind: "existing-workspace", workspaceId: resolveWorkspace(targetProject, workspace).id },
        title: cleanTitle, approvalMode, planMode: Boolean(planMode), ...(workerProfile ?? {}), activate: false,
      })
      : await launchTaskWorkspace(targetProject, newWorkspace, {
        title: cleanTitle, approvalMode, planMode: Boolean(planMode), ...(workerProfile ?? {}),
      }, settleTimeoutMs);
    const threadId = launched?.threadId;
    const workspaceId = launched?.workspaceId;
    if (!threadId || !workspaceId) throw new Error("Playbot did not return the launched chat and workspace ids");
    const created = publicThread(resolveThread(targetProject.id, workspaceId, threadId));
    if (workerProfile && (created.model !== workerProfile.executionModel || created.reasoningEffort !== workerProfile.executionReasoningLevel)) {
      const where = newWorkspace === undefined ? `Chat ${created.id} was created in workspace ${created.workspaceId}` : `Workspace ${created.workspaceId} and chat ${created.id} were created`;
      throw new Error(`${where}, but Playbot persisted model ${created.model ?? "null"} at effort ${created.reasoningEffort ?? "null"} instead of the requested ${workerProfile.executionModel} at ${workerProfile.executionReasoningLevel}. No task was sent to it: archive chat ${created.id} with archive_chat, or use that persisted profile deliberately with send_message.`);
    }
    return created;
  }
  if (await chatCreationApi() === "launch") {
    // Resolved before anything is created, so a malformed settle budget is a
    // configuration error up front instead of a refusal that has already left
    // a workspace and chat behind.
    const settleTimeoutMs = newWorkspace === undefined || !verifyNewWorkspaceCoverage ? null : workspaceRootsSettleTimeoutMs();
    const destination = newWorkspace === undefined
      ? { kind: "existing-workspace", workspaceId: resolveWorkspace(targetProject, workspace).id }
      : { kind: "new-workspace", workspace: workspaceLaunchPayload(targetProject.id, newWorkspace) };
    const launch = await playbotInvoke("threads:launch", {
      destination,
      thread: { title: cleanTitle, approvalMode, planMode: Boolean(planMode), ...(workerProfile ?? {}) },
      activate: false,
    });
    const threadId = launch?.thread?.id;
    const workspaceId = launch?.workspace?.id ?? destination.workspaceId;
    if (!threadId || !workspaceId) throw new Error("Playbot did not return the launched chat and workspace ids");
    if (newWorkspace !== undefined && verifyNewWorkspaceCoverage) {
      await verifyCreatedWorkspaceRootCoverage(targetProject.id, workspaceId, settleTimeoutMs, { threadId });
    }
    const created = publicThread(resolveThread(targetProject.id, workspaceId, threadId));
    if (workerProfile && (created.model !== workerProfile.executionModel || created.reasoningEffort !== workerProfile.executionReasoningLevel)) {
      const where = newWorkspace === undefined ? `Chat ${created.id} was created in workspace ${created.workspaceId}` : `Workspace ${created.workspaceId} and chat ${created.id} were created`;
      throw new Error(`${where}, but Playbot persisted model ${created.model ?? "null"} at effort ${created.reasoningEffort ?? "null"} instead of the requested ${workerProfile.executionModel} at ${workerProfile.executionReasoningLevel}. No task was sent to it: archive chat ${created.id} with archive_chat, or use that persisted profile deliberately with send_message.`);
    }
    return created;
  }
  if (workerProfile) {
    throw new Error("This Playbot exposes legacy threads:openThread, which cannot honor model or reasoningEffort; update Playbot or omit both options");
  }
  const targetWorkspace = newWorkspace === undefined
    ? resolveWorkspace(targetProject, workspace)
    : await createWorkspace(targetProject, newWorkspace, verifyNewWorkspaceCoverage);
  const threadId = createThreadId();
  await playbotInvoke("threads:openThread", {
    id: threadId,
    workspaceId: targetWorkspace.id,
    title: cleanTitle,
    approvalMode,
    planMode: Boolean(planMode),
  });
  const row = resolveThread(targetProject.id, targetWorkspace.id, threadId);
  return publicThread(row);
}

// Every read of a Playbot snapshot projection goes through this one accessor. A
// projection is a list or it is unreadable; it is never silently empty, because
// an empty list is a positive claim - "nothing is held", "no card remains" -
// that an unreadable shape has not earned. The caller picks the mode: a
// PRE-ACTION read collects the unreadable names and refuses by name, while a
// POST-ACTION read must not throw, because the write already succeeded, so it
// reports the affected field as null and warns naming the projection.
const UNREADABLE_PROJECTION = Symbol("unreadable projection");

// Playbot 0.117.0 wraps the thread state in a stream envelope. Earlier
// snapshots are the state itself. Only the observed envelope markers select
// the nested state, so a genuinely missing projection still fails closed.
function snapshotState(snapshot) {
  if (snapshot && typeof snapshot === "object" && !Array.isArray(snapshot)
      && Object.hasOwn(snapshot, "streamId")) {
    return snapshot.state;
  }
  return snapshot;
}

function snapshotProjection(snapshot, key, unreadable) {
  const state = snapshotState(snapshot);
  const value = state && typeof state === "object" && !Array.isArray(state) ? state[key] : undefined;
  if (Array.isArray(value)) return value;
  if (unreadable && !unreadable.includes(key)) unreadable.push(key);
  return UNREADABLE_PROJECTION;
}

function unreadableProjections(snapshot, keys) {
  const unreadable = [];
  for (const key of keys) snapshotProjection(snapshot, key, unreadable);
  return unreadable;
}

// Playbot accepts a send it cannot deliver yet and holds it in a queue the
// sender is never told about, so a bare "the channel returned" is not evidence
// the worker saw anything. The send response is Playbot's own thread snapshot,
// and it distinguishes held from in-flight from accepted; report that verdict
// instead of implying success.
const SEND_SNAPSHOT_REQUIRED_KEYS = ["pendingMessages", "outboundMessages"];

async function deliveryVerdict(response, text, threadId) {
  if (!response || typeof response !== "object") {
    return {
      state: "unknown",
      messageId: null,
      queuedTotal: null,
      note: "Playbot returned no thread snapshot for this send, so delivery is unconfirmed. Check list_queued_messages before resending, because a resend compounds the queue.",
    };
  }
  // A snapshot that IS returned without a readable queue projection is a
  // renamed shape, not a legacy Playbot, so it is refused by name. A projection
  // that is present but not a list is just as unreadable as a removed one, and
  // treating it as an empty list would claim delivery for a held message.
  const missing = unreadableProjections(response, SEND_SNAPSHOT_REQUIRED_KEYS);
  if (missing.length > 0) {
    throw new Error(`${playbotVersionLabel(await playbotVersion())} returned a send snapshot for ${threadId} without ${missing.join(", ")}, so whether the message was delivered or is only held cannot be read. `
      + `The send snapshot must have Playbot's verified queue projections; re-verify the snapshot shape, and check list_queued_messages before resending.`);
  }
  const queued = snapshotProjection(response, "pendingMessages");
  const outbound = snapshotProjection(response, "outboundMessages");
  // Playbot projects both lists in arrival order and omits createdAtMs from the
  // queued one, so the most recent match is the last one, not the newest stamp.
  const newestMatch = (list) => {
    const matches = list.filter((message) => message?.text === text);
    return matches[matches.length - 1] ?? null;
  };

  const held = newestMatch(queued);
  if (held) {
    return {
      state: "queued",
      messageId: held.id ?? null,
      queuedTotal: queued.length,
      queuedAhead: queued.findIndex((message) => message === held),
      note: "Playbot is HOLDING this message and the worker has not seen it. It stays held until the running turn ends or the chat's pending card is answered. Do not resend: use get_thread_card to answer the card, or drop_queued_message to withdraw a superseded instruction.",
    };
  }
  const inFlight = newestMatch(outbound);
  if (inFlight) {
    return {
      state: inFlight.status === "failed" ? "failed" : "sending",
      messageId: inFlight.id ?? null,
      queuedTotal: queued.length,
      ...inFlight.reason ? { reason: inFlight.reason } : {},
    };
  }
  return { state: "delivered", messageId: null, queuedTotal: queued.length };
}

// The invoke returning is the only evidence a send reached Playbot. Everything
// after it - reading back the row, refusing an unreadable verdict - can still
// throw on a message Playbot may already have delivered, so those failures are
// marked and must never be treated as "the send did not happen".
function sendReachedPlaybot(error) {
  return Boolean(error && typeof error === "object" && error.sendReachedPlaybot);
}

function forcedDeliveryVerdict(response, priorDelivery) {
  const messageId = priorDelivery.messageId;
  if (!response || typeof response !== "object") {
    return {
      delivery: {
        state: "unknown",
        messageId,
        queuedTotal: null,
        note: "Playbot accepted the force request but returned no thread snapshot, so immediate steering is unconfirmed. Read list_queued_messages before acting again.",
      },
      force: {
        requested: true,
        state: "unknown",
        mechanism: "threads:steerMessage",
        activeTurn: "not interrupted",
      },
    };
  }
  const missing = unreadableProjections(response, SEND_SNAPSHOT_REQUIRED_KEYS);
  if (missing.length > 0) {
    return {
      delivery: {
        state: "unknown",
        messageId,
        queuedTotal: null,
        note: `Playbot accepted the force request but its response carried no readable ${missing.join(", ")}, so immediate steering is unconfirmed. Read list_queued_messages before acting again.`,
      },
      force: {
        requested: true,
        state: "unknown",
        mechanism: "threads:steerMessage",
        activeTurn: "not interrupted",
      },
    };
  }
  const queued = snapshotProjection(response, "pendingMessages");
  const outbound = snapshotProjection(response, "outboundMessages");
  const held = queued.find((message) => message?.id === messageId) ?? null;
  if (held?.steering === true) {
    return {
      delivery: {
        state: "steering",
        messageId,
        queuedTotal: queued.length,
        queuedAhead: queued.findIndex((message) => message === held),
        note: "Playbot marked this exact message as steering into the active turn. The turn continues and is not interrupted.",
      },
      force: {
        requested: true,
        state: "applied",
        mechanism: "threads:steerMessage",
        activeTurn: "continues",
        evidence: "Playbot's response snapshot marked the exact queued message steering=true",
      },
    };
  }
  if (held) {
    return {
      delivery: {
        state: "queued",
        messageId,
        queuedTotal: queued.length,
        queuedAhead: queued.findIndex((message) => message === held),
        note: "Playbot still reports this exact message as held, so force was not applied and the worker has not seen it.",
      },
      force: {
        requested: true,
        state: "not-applied",
        mechanism: "threads:steerMessage",
        activeTurn: "unchanged",
        evidence: "Playbot's response snapshot still marked the exact message queued without steering",
      },
    };
  }
  const inFlight = outbound.find((message) => message?.id === messageId) ?? null;
  if (inFlight) {
    return {
      delivery: {
        state: inFlight.status === "failed" ? "failed" : "sending",
        messageId,
        queuedTotal: queued.length,
        ...inFlight.reason ? { reason: inFlight.reason } : {},
      },
      force: {
        requested: true,
        state: "not-needed",
        mechanism: "threads:steerMessage",
        activeTurn: "unchanged",
        evidence: `Playbot's response snapshot moved the exact message to outbound state ${inFlight.status ?? "unknown"}`,
      },
    };
  }
  return {
    delivery: {
      state: "unknown",
      messageId,
      queuedTotal: queued.length,
      note: "Playbot accepted the force request but its response did not confirm the exact queued message id, so immediate steering and delivery remain unconfirmed. Read list_queued_messages before acting again.",
    },
    force: {
      requested: true,
      state: "not-applied",
      mechanism: "threads:steerMessage",
      activeTurn: "not interrupted",
      evidence: "Playbot's response snapshot did not contain the exact queued message id",
    },
  };
}

async function sendMessage(row, text, force = false) {
  if (row.archived) throw new Error(`Cannot send to archived thread ${row.thread_id}`);
  const value = String(text ?? "").trim();
  if (!value) throw new Error("message must not be empty");
  const resultThread = () => {
    try {
      return publicThread(refreshThread(row));
    } catch {
      return publicThread(row);
    }
  };
  let currentApi = "send";
  let response;
  try {
    response = await playbotInvoke("threads:send", { threadId: row.thread_id, text: value });
  } catch (error) {
    if (!isMissingIpcChannel(String(error), "threads:send")) throw error;
    if (await chatCreationApi() !== "launchTask") throw new Error(`${error instanceof Error ? error.message : String(error)}; replacement schema is unconfirmed, refusing to guess`);
    currentApi = "launchTask";
    response = await playbotInvoke("threads:sendMessage", { threadId: row.thread_id, text: value, steerIfRunning: false });
  }
  let fresh = null;
  try {
    try {
      fresh = refreshThread(row);
    } catch {
      fresh = null;
    }
    const sendResult = () => ({
      thread: resultThread(),
      supervisionAcceptance: fresh ? supervisionArmingBaseline(fresh) : null,
    });
    const delivery = await deliveryVerdict(currentApi === "launchTask"
      ? await playbotInvoke("threads:getSnapshot", { threadId: row.thread_id }) : response, value, row.thread_id);
    if (!force) return { ...sendResult(), delivery };
    if (delivery.state !== "queued") {
      const forceState = delivery.state === "delivered" || delivery.state === "sending"
        ? "not-needed"
        : delivery.state === "failed" ? "not-applied" : "unknown";
      return {
        ...sendResult(),
        delivery,
        force: {
          requested: true,
          state: forceState,
          mechanism: "threads:steerMessage",
          activeTurn: "unchanged",
          evidence: `Playbot's send response reported delivery state ${delivery.state}, so no exact queued message was available to promote`,
        },
      };
    }
    if (!delivery.messageId) {
      return {
        ...sendResult(),
        delivery: {
          ...delivery,
          note: "Playbot confirmed the message is queued but returned no message id, so force was not attempted because the exact held message cannot be addressed safely.",
        },
        force: {
          requested: true,
          state: "not-applied",
          mechanism: "threads:steerMessage",
          activeTurn: "unchanged",
          reason: "Playbot returned no exact queued message id",
        },
      };
    }
    let forcedResponse;
    try {
      forcedResponse = await playbotInvoke("threads:steerMessage", {
        threadId: row.thread_id,
        messageId: delivery.messageId,
      });
      if (currentApi === "launchTask") forcedResponse = await playbotInvoke("threads:getSnapshot", { threadId: row.thread_id });
    } catch (error) {
      return {
        ...sendResult(),
        delivery: {
          state: "unknown",
          messageId: delivery.messageId,
          queuedTotal: null,
          note: "The message was queued before the force request, but Playbot returned no confirming force response. Immediate steering is unconfirmed; read list_queued_messages before acting again.",
        },
        force: {
          requested: true,
          state: "unknown",
          mechanism: "threads:steerMessage",
          activeTurn: "unknown",
          reason: error instanceof Error ? error.message : String(error),
        },
      };
    }
    return {
      ...sendResult(),
      ...forcedDeliveryVerdict(forcedResponse, delivery),
    };
  } catch (error) {
    const accepted = error instanceof Error ? error : new Error(String(error));
    accepted.sendReachedPlaybot = true;
    if (fresh) accepted.supervisionAcceptance = supervisionArmingBaseline(fresh);
    throw accepted;
  }
}

// ---------------------------------------------------------------------------
// Question cards, live snapshots, and the pending-message queue.
//
// These channels are Playbot's INTERNAL app IPC, not a published API. Playbot's
// own built-in MCP surface is read-only, so there is no supported write route to
// a parked card; this is the same call Playbot's UI makes when a human clicks an
// option. Everything here is verified against the Playbot versions named below,
// so a renamed channel or a dropped snapshot field must refuse and name what is
// missing rather than answer from a half-understood shape.
// ---------------------------------------------------------------------------

const VERIFIED_PLAYBOT_VERSIONS = "0.95.x";
const SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS = "0.95.x and 0.117.0";
const SNAPSHOT_REQUIRED_KEYS = ["agentStatus", "phase"];
// Every projection below must be a list. One that arrives as anything else is
// as unreadable as a removed one, and reading it as empty would report a card
// or a held message as absent.
const SNAPSHOT_REQUIRED_LIST_KEYS = [
  "userInputRequests",
  "approvalRequests",
  "mcpElicitationRequests",
  "respondingRequestIds",
  "pendingMessages",
  "outboundMessages",
];
let detectedPlaybotVersion;

async function playbotVersion() {
  if (detectedPlaybotVersion !== undefined) return detectedPlaybotVersion;
  let metadata;
  try {
    metadata = await playbotInvoke("app:metadata", undefined);
  } catch {
    // Only a successful read is cached; this process outlives one bad moment.
    return null;
  }
  const version = metadata?.version;
  if (typeof version !== "string" || !version.trim()) return null;
  detectedPlaybotVersion = version.trim();
  return detectedPlaybotVersion;
}

function playbotVersionLabel(version) {
  return version ? `Playbot ${version}` : "this Playbot (version unreadable)";
}

// A renamed or removed channel is the exact upgrade failure this surface has to
// survive, and Playbot reports it as a distinct missing-handler rejection.
// Playbot reports an unregistered IPC channel as "No handler registered for
// '<channel>'" (older Electron) or "Unknown IPC channel: <channel>" (Playbot
// from mid-December 2026). Both mean the channel is missing, never a call failure.
function isMissingIpcChannel(message, channel) {
  const text = String(message ?? "");
  if (channel === undefined) return /No handler registered|Unknown IPC channel/i.test(text);
  const name = channel.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return new RegExp(`No handler registered for ['"]${name}['"]|Unknown IPC channel:? ['"]?${name}(?![\\w:])`).test(text);
}

async function cardInvoke(channel, payload) {
  try {
    return await playbotInvoke(channel, payload);
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    if (isMissingIpcChannel(message)) {
      throw new Error(`${playbotVersionLabel(await playbotVersion())} does not register the '${channel}' channel this tool needs. `
        + `The 'threads:getSnapshot' read is verified against Playbot ${SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS} internal IPC, and the card-answer, recall, and steer channels against Playbot ${VERIFIED_PLAYBOT_VERSIONS}. `
        + "Answer or clear the card in the Playbot window and re-verify the channel names against the installed Playbot before using this tool again.");
    }
    throw error;
  }
}

function assertSnapshotShape(snapshot, threadId, version) {
  if (!snapshot || typeof snapshot !== "object" || Array.isArray(snapshot)) {
    throw new Error(`Playbot returned no thread snapshot for ${threadId}; expected an object from 'threads:getSnapshot'`);
  }
  const state = snapshotState(snapshot);
  const missing = [
    ...SNAPSHOT_REQUIRED_KEYS.filter((key) => state?.[key] === undefined),
    ...unreadableProjections(snapshot, SNAPSHOT_REQUIRED_LIST_KEYS),
  ];
  if (missing.length > 0) {
    throw new Error(`${playbotVersionLabel(version)} returned a thread snapshot without ${missing.join(", ")}. `
      + `The 'threads:getSnapshot' shape is verified against Playbot ${SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS}; re-verify the snapshot shape before trusting these tools.`);
  }
  return state;
}

// Reading a snapshot resumes a chat that has not been resumed in this Playbot
// run, exactly as opening it in the Playbot window does. list_parked_threads is
// the non-resuming detector; this is the confirming read.
async function threadSnapshot(row) {
  const version = await playbotVersion();
  const snapshot = await cardInvoke("threads:getSnapshot", { threadId: row.thread_id });
  return { snapshot: assertSnapshotShape(snapshot, row.thread_id, version), version };
}

function publicQuestion(question) {
  return {
    id: question?.id ?? null,
    header: question?.header ?? null,
    question: question?.question ?? null,
    isOther: Boolean(question?.isOther),
    isSecret: Boolean(question?.isSecret),
    // Playbot renders a free-text field instead of options when a question
    // carries none, and an extra free-text slot alongside them when isOther.
    freeTextOnly: question?.options === null || question?.options === undefined,
    options: (question?.options ?? []).map((option) => ({
      label: option?.label ?? null,
      description: option?.description ?? null,
    })),
  };
}

function publicCard(request, kind, snapshot, unreadable) {
  const params = request?.params ?? {};
  const responding = snapshotProjection(snapshot, "respondingRequestIds", unreadable);
  return {
    requestId: request?.id ?? null,
    kind,
    method: request?.method ?? null,
    // params.threadId is the Codex session id, not the Playbot chat id.
    sessionId: params.threadId ?? null,
    turnId: params.turnId ?? null,
    itemId: params.itemId ?? null,
    answerable: kind === "question",
    responding: responding === UNREADABLE_PROJECTION ? null : responding.some((id) => String(id) === String(request?.id)),
    questions: (params.questions ?? []).map(publicQuestion),
  };
}

const CARD_PROJECTIONS = [
  ["userInputRequests", "question"],
  ["approvalRequests", "approval"],
  ["mcpElicitationRequests", "elicitation"],
];

// null, never [], when any card projection was unreadable: an empty card list
// reads as "the card is cleared", which an unreadable shape has not shown.
function publicCards(snapshot, unreadable) {
  const groups = CARD_PROJECTIONS.map(([key, kind]) => [snapshotProjection(snapshot, key, unreadable), kind]);
  if (groups.some(([list]) => list === UNREADABLE_PROJECTION)) return null;
  return groups.flatMap(([list, kind]) => list.map((request) => publicCard(request, kind, snapshot, unreadable)));
}

function publicQueuedMessage(message, status) {
  return {
    id: message?.id ?? null,
    text: message?.text ?? null,
    status,
    createdAtMs: message?.createdAtMs ?? null,
    ...message?.steering ? { steering: true } : {},
    ...message?.reason ? { reason: message.reason } : {},
  };
}

// Playbot holds a message it cannot deliver yet in pendingMessages and reports
// an in-flight or rejected one in outboundMessages, so a message id that is in
// neither list has actually reached the agent's turn.
function publicQueue(snapshot, unreadable) {
  const queued = snapshotProjection(snapshot, "pendingMessages", unreadable);
  const outbound = snapshotProjection(snapshot, "outboundMessages", unreadable);
  const withStatus = (status) => outbound === UNREADABLE_PROJECTION
    ? null
    : outbound.filter((message) => message?.status === status).map((message) => publicQueuedMessage(message, status));
  return {
    queued: queued === UNREADABLE_PROJECTION ? null : queued.map((message) => publicQueuedMessage(message, "queued")),
    sending: withStatus("sending"),
    failed: withStatus("failed"),
  };
}

// "not-recallable" means Playbot had already delivered the message, so a warning
// about the snapshot must never carry "the recall was applied" past that path: a
// supervisor would read a superseded instruction as withdrawn when it was not.
function recallOutcomeClause(outcome) {
  return outcome === "recalled"
    ? "The recall was applied"
    : `The recall was NOT applied - Playbot reported outcome ${outcome ?? "none"}`;
}

// null means the ledger is present but unreadable, never that nothing is held;
// 0 is reserved for an absent or empty queue.
function persistedMessages(pendingQueueJson) {
  if (typeof pendingQueueJson !== "string" || !pendingQueueJson.trim()) return [];
  const ledger = readJsonText(pendingQueueJson);
  return Array.isArray(ledger?.messages) ? ledger.messages : null;
}

function queuedMessages(pendingQueueJson) {
  const messages = persistedMessages(pendingQueueJson);
  if (messages === null) return null;
  return messages.filter((message) => {
    const state = message?.state?.type;
    return state === undefined || state === "queued" || state === "steering";
  });
}

function queuedMessageCount(pendingQueueJson) {
  const messages = queuedMessages(pendingQueueJson);
  return messages === null ? null : messages.length;
}

function readJsonText(text) {
  if (typeof text !== "string" || !text.trim()) return null;
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

// Playbot uses each option's LABEL as its answer value, so a value is sent
// byte-for-byte as get_thread_card reported it: nothing here trims, cases, or
// otherwise rewrites it, because an altered label no longer matches the option.
// Only a value with no content at all is rejected.
function answerValues(questionId, value) {
  const values = Array.isArray(value) ? value : [value];
  for (const entry of values) {
    if (typeof entry !== "string") throw new Error(`Answer for question '${questionId}' must be a string or an array of strings`);
  }
  const present = values.filter((entry) => entry.trim().length > 0);
  if (present.length === 0) throw new Error(`Answer for question '${questionId}' must not be empty; use skip=true to skip the card instead`);
  return present;
}

// Playbot's own renderer lets a human answer some questions on a card and skip
// the rest, so a partial answer is reported rather than refused: refusing would
// be stricter than Playbot itself, but a caller must never read a partial
// response as a complete one.
function buildCardResponse(card, answers, skip) {
  const asked = card.questions.map((question) => question.id);
  if (skip) {
    if (answers !== undefined && Object.keys(answers).length > 0) throw new Error("skip=true answers the card with no selection; omit answers");
    return { response: { answers: {} }, answered: [], unanswered: asked, partial: false };
  }
  const entries = Object.entries(answers ?? {});
  if (entries.length === 0) throw new Error("answers must name at least one question id, or pass skip=true to skip the card");
  const known = new Set(asked);
  const unknown = entries.map(([id]) => id).filter((id) => !known.has(id));
  if (unknown.length > 0) {
    throw new Error(`Question not on request ${card.requestId}: ${unknown.join(", ")}; this card asks ${asked.join(", ")}`);
  }
  const response = { answers: {} };
  for (const [id, value] of entries) response.answers[id] = { answers: answerValues(id, value) };
  const answered = entries.map(([id]) => id);
  const unanswered = asked.filter((id) => !answered.includes(id));
  return { response, answered, unanswered, partial: unanswered.length > 0 };
}

function findAnswerableCard(snapshot, requestId) {
  const cards = publicCards(snapshot);
  const requests = snapshotProjection(snapshot, "userInputRequests");
  const match = requests === UNREADABLE_PROJECTION ? null : requests.find((request) => String(request?.id) === String(requestId));
  if (match) return { request: match, card: publicCard(match, "question", snapshot) };
  const other = cards.find((card) => String(card.requestId) === String(requestId));
  if (other) {
    throw new Error(`Request ${requestId} is a ${other.kind} card, not a question card; answer_thread_card only answers question cards`);
  }
  const available = cards.map((card) => `${card.requestId} (${card.kind})`);
  throw new Error(`No pending request ${requestId} on this chat${available.length > 0 ? `; it currently holds ${available.join(", ")}` : " and it holds no pending card at all"}. `
    + "Re-read get_thread_card: the card may already have been answered, or Playbot may have restarted and dropped it.");
}

function codexSession(sessionId) {
  if (!sessionId || !fs.existsSync(codexDbPath())) return null;
  const db = openDb(codexDbPath());
  try {
    return queryOne(db, `
      SELECT id, rollout_path, cwd, title, updated_at_ms, archived
      FROM threads
      WHERE id = ?
    `, [sessionId]);
  } finally {
    db.close();
  }
}

function readTail(file, maxBytes = 4 * 1024 * 1024) {
  const stat = fs.statSync(file);
  const start = Math.max(0, stat.size - maxBytes);
  const length = stat.size - start;
  const fd = fs.openSync(file, "r");
  try {
    const buffer = Buffer.alloc(length);
    fs.readSync(fd, buffer, 0, length, start);
    let text = buffer.toString("utf8");
    if (start > 0) text = text.slice(text.indexOf("\n") + 1);
    return text;
  } finally {
    fs.closeSync(fd);
  }
}

function recentConversation(row, turnLimit = 8) {
  const session = codexSession(row.session_id);
  if (!session?.rollout_path || !fs.existsSync(session.rollout_path)) {
    return { thread: publicThread(row), turns: [], finalAnswer: null, completion: null };
  }
  const events = [];
  let completion = null;
  for (const line of readTail(session.rollout_path).split(/\r?\n/)) {
    if (!line.trim()) continue;
    let record;
    try {
      record = JSON.parse(line);
    } catch {
      continue;
    }
    if (record.type !== "event_msg") continue;
    const payload = record.payload ?? {};
    if (payload.type === "user_message" && typeof payload.message === "string") {
      events.push({ role: "user", text: payload.message, timestamp: record.timestamp ?? null });
    } else if (payload.type === "agent_message" && typeof payload.message === "string") {
      events.push({ role: "assistant", text: payload.message, phase: payload.phase ?? null, timestamp: record.timestamp ?? null });
    } else if (payload.type === "task_complete") {
      completion = {
        turnId: payload.turn_id ?? null,
        finalAnswer: payload.last_agent_message ?? null,
        completedAt: payload.completed_at ?? null,
        durationMs: payload.duration_ms ?? null,
      };
    }
  }
  return {
    thread: publicThread(row),
    turns: events.slice(-Math.max(1, Number(turnLimit) * 2)),
    finalAnswer: completion?.finalAnswer ?? [...events].reverse().find((event) => event.role === "assistant")?.text ?? null,
    completion,
  };
}

function callerFileName(payload) {
  const stamp = String(Date.now()).padStart(16, "0");
  return path.join(callersDir(), `${stamp}-${process.pid}-${safeId(payload.sessionId)}-${crypto.randomBytes(3).toString("hex")}.json`);
}

function normalizeToolName(name) {
  return String(name ?? "").trim();
}

function toolMatches(markerName, toolName) {
  const marker = normalizeToolName(markerName).toLowerCase();
  const tool = normalizeToolName(toolName).toLowerCase();
  return marker === tool || marker.endsWith(`__${tool}`) || marker.endsWith(`:${tool}`);
}

function recordCaller(payload) {
  ensurePrivateDirs();
  const toolName = normalizeToolName(payload.tool_name ?? payload.toolName);
  if (!toolName.toLowerCase().startsWith(`mcp__${SERVER_NAME}__`)) return false;
  const sessionId = payload.session_id ?? payload.sessionId;
  if (!sessionId) return false;
  atomicWriteJson(callerFileName({ sessionId }), {
    version: 1,
    sessionId,
    cwd: payload.cwd ?? null,
    toolName,
    recordedAtMs: Date.now(),
  });
  return true;
}

function consumeCaller(toolName) {
  ensurePrivateDirs();
  const cutoff = Date.now() - CALLER_MAX_AGE_MS;
  const candidates = [];
  for (const name of fs.readdirSync(callersDir())) {
    const file = path.join(callersDir(), name);
    const marker = readJson(file);
    if (!marker || marker.recordedAtMs < cutoff) {
      fs.rmSync(file, { force: true });
      continue;
    }
    if (toolMatches(marker.toolName, toolName)) candidates.push({ file, marker });
  }
  const sessions = new Map();
  for (const candidate of candidates) {
    const prior = sessions.get(candidate.marker.sessionId);
    if (!prior || candidate.marker.recordedAtMs > prior.marker.recordedAtMs) sessions.set(candidate.marker.sessionId, candidate);
  }
  if (sessions.size > 1) {
    throw new Error(`Caller identity is ambiguous across ${sessions.size} active Playbot sessions; retry the tool call when only this controller is invoking it`);
  }
  if (sessions.size === 0) return null;
  const chosen = [...sessions.values()][0];
  for (const candidate of candidates.filter((item) => item.marker.sessionId === chosen.marker.sessionId)) fs.rmSync(candidate.file, { force: true });
  return chosen.marker;
}

function rowForSession(sessionId) {
  // Deliberately the raw rows, not the scoped accessor: a chat must be able to
  // identify itself wherever it lives, including an archived workspace.
  const rows = threadRows().filter((row) => row.session_id === sessionId && !row.archived);
  if (rows.length === 1) return rows[0];
  if (rows.length > 1) throw new Error(`Codex session ${sessionId} maps to multiple Playbot chats`);
  return null;
}

function identifyController(toolName) {
  const marker = consumeCaller(toolName);
  if (!marker) return null;
  const row = rowForSession(marker.sessionId);
  if (!row) throw new Error(`Current Codex session is not mapped to a persisted Playbot chat yet: ${marker.sessionId}`);
  return row;
}

function controllerForTool(toolName) {
  const row = identifyController(toolName);
  if (!row) return null;
  const project = topology().find((candidate) => candidate.id === row.project_id);
  if (!project || !projectPaths(project).has(controllerRoot())) {
    throw new Error(`The calling chat ${row.thread_id} is not in the configured controller project ${controllerRoot()}`);
  }
  return row;
}

function routePath(routeId) {
  return path.join(routesDir(), `${safeId(routeId)}.json`);
}

function routeIdFor(supervisorThreadId, workerThreadId) {
  return `lane-${crypto.createHash("sha256").update(`${supervisorThreadId}\n${workerThreadId}`).digest("hex").slice(0, 16)}`;
}

function loadRoutes() {
  ensurePrivateDirs();
  return fs.readdirSync(routesDir())
    .filter((name) => name.endsWith(".json"))
    .map((name) => readJson(path.join(routesDir(), name)))
    .filter(Boolean)
    .sort((left, right) => String(right.updatedAt).localeCompare(String(left.updatedAt)));
}

function saveRoute(supervisor, worker) {
  if (supervisor.thread_id === worker.thread_id) throw new Error("A Playbot lane cannot route a chat back to itself");
  const id = routeIdFor(supervisor.thread_id, worker.thread_id);
  return updateRouteFile(routePath(id), true, (prior) => {
    const currentSupervisor = threadRowById(supervisor.thread_id);
    const currentWorker = threadRowById(worker.thread_id);
    if (!currentSupervisor || currentSupervisor.archive_state !== "active") throw new Error(`Supervisor ${supervisor.thread_id} is no longer active in Playbot state`);
    if (!currentWorker || currentWorker.archive_state !== "active") throw new Error(`Worker ${worker.thread_id} is no longer active in Playbot state`);
    const existingCompletion = prior ? null : recentConversation(currentWorker, 1).completion;
    return {
      version: 1,
      id,
      active: true,
      supervisor: publicThread(currentSupervisor),
      worker: publicThread(currentWorker),
      createdAt: prior?.createdAt ?? nowIso(),
      updatedAt: nowIso(),
      lastNotifiedTurnId: prior?.lastNotifiedTurnId ?? existingCompletion?.turnId ?? null,
      lastNotifiedAt: prior?.lastNotifiedAt ?? null,
    };
  });
}

function registerLane(supervisor, worker) {
  return saveRoute(supervisor, worker);
}

// --- Watcher supervision poll for external-terminal lanes ---------------------
//
// A Playbot-chat caller gets registerLane above and its routed Stop-hook wakes.
// An external-terminal caller gets no push path at all: identify_current_thread
// reports external-terminal, register_lane refuses it, and a Stop hook only ever
// wakes a chat. Polling is therefore the only supervision that exists for it, and
// leaving the caller to write that poll by hand is what produced three dispatched
// workers with nothing watching them on 2026-08-24. A dispatch result that names
// polling tools while arming no poll instructs the caller instead of serving it,
// so arming is this server's job and happens inside the dispatch call.
//
// This is a stdio server with no life between calls, so it cannot poll itself.
// It registers the poll with the supervision that already exists - firstmate's
// watcher - by writing state/<task-id>.check.sh under the controller root and
// binding it through bin/fm-check-register.sh, which is the one owner of the
// watcher's trust binding. The watcher executes only the exact bytes that
// registration bound, so the check is generated from the fixed template below
// with nothing interpolated but this server's own resolved paths and the
// validated task and thread ids; no caller-supplied text ever reaches it, and
// the trust store is never written here.
//
// create_chat deliberately arms nothing. It creates an empty chat and starts no
// agent turn, so there is no worker to supervise yet and an armed poll would
// immediately report a chat that stopped without a card. The dispatch that sends
// that chat its task is what arms the poll.

const SUPERVISION_CHECK_MARKER = "# fm-playbot-lane-supervision-poll v1";
const SUPERVISION_TOOLS = ["get_thread_status", "read_thread", "get_thread_card"];
const SUPERVISION_CHECK_SHEBANG = "#!/usr/bin/env bash";
const SUPERVISION_SIDECAR_VERSION = "fm-playbot-lane-poll-v8";
const SUPERVISION_SIDECAR_VERSION_V7 = "fm-playbot-lane-poll-v7";
const SUPERVISION_SIDECAR_VERSION_V6 = "fm-playbot-lane-poll-v6";
const SUPERVISION_SIDECAR_VERSION_V5 = "fm-playbot-lane-poll-v5";
const SUPERVISION_SIDECAR_VERSION_V4 = "fm-playbot-lane-poll-v4";
const SUPERVISION_SIDECAR_VERSION_V3 = "fm-playbot-lane-poll-v3";
const SUPERVISION_SIDECAR_VERSION_V2 = "fm-playbot-lane-poll-v2";
const SUPERVISION_DELIVERY_STATES = new Set(["delivered", "queued", "sending", "recall-pending", "recalled", "failed", "unknown", "unconfirmed"]);
// The status a chat that Playbot no longer holds is recorded under. It is not
// one of Playbot's own agent_status values, so it can never collide with one.
const SUPERVISION_ABSENT = "chat-absent";

// The shape bin/fm-pr-lib.sh's fm_task_id_path_safe accepts, plus the 64-character
// bound fm_task_id_creation_valid applies, because this id names a file in the
// controller's state directory and fm-check-register.sh revalidates it before
// binding anything.
function supervisionTaskIdValid(value) {
  return typeof value === "string"
    && value.length > 0
    && value.length <= 64
    && !value.startsWith(".")
    && /^[A-Za-z0-9._-]+$/.test(value);
}

function supervisionRefuse(message) {
  throw new Error(message);
}

function supervisionErrorDetail(error) {
  return error instanceof Error ? error.message : String(error);
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

// Quoting alone would survive a newline, but a template whose every line is one
// command is far easier to audit than one that might not be, so a path carrying
// a newline or NUL refuses instead of being escaped into the file.
function supervisionPath(value, label) {
  const text = String(value ?? "");
  if (!text || !path.isAbsolute(text) || /[\0\n\r]/.test(text)) {
    supervisionRefuse(`${label} is not a usable absolute path for a generated check: ${JSON.stringify(text)}`);
  }
  return text;
}

function supervisionCheckScript({ taskId, threadId, generation, nodeBin, scriptPath, desktop, state }) {
  return `${SUPERVISION_CHECK_SHEBANG}
${SUPERVISION_CHECK_MARKER}
# Firstmate watcher poll for one Playbot lane worker, armed by
# bin/fm-playbot-lanes.mjs when an external-terminal caller dispatched that
# worker. Generated from a fixed template: the only interpolated values are this
# server's own resolved paths and the validated task and thread ids.
# Prints one line when the worker parks on a card. After proven delivery, it
# prints one line on the change into a stopped or unreadable state and retires
# itself; without that proof it reports the uncertainty and remains armed.
# Silent while the worker is working and after it has reported a finished one.
# Re-arm through dispatch rather than editing this file: the watcher runs only
# the exact bytes bin/fm-check-register.sh bound, so an edit disarms the poll.
set -u
export PLAYBOT_DESKTOP_DIR=${shellQuote(desktop)}
exec ${shellQuote(nodeBin)} ${shellQuote(scriptPath)} supervision-poll --task ${shellQuote(taskId)} --thread ${shellQuote(threadId)} --state ${shellQuote(state)} --generation ${shellQuote(generation)}
`;
}

function supervisionCheckIsOurs(text) {
  return text.startsWith(`${SUPERVISION_CHECK_SHEBANG}\n${SUPERVISION_CHECK_MARKER}\n`);
}

// This server's own absolute path, which is also where fm-check-register.sh
// lives: both are in the tracked bin/ directory, while the controller root is
// the firstmate HOME that owns state/. Resolving the helper from the code root
// rather than from the home is what lets a secondmate home, whose state/ and
// bin/ are different directories, arm a poll at all.
function supervisionSelfScript() {
  const raw = process.argv[1];
  if (!raw) supervisionRefuse("this server's own script path is unknown, so no check can name it");
  try {
    return fs.realpathSync.native(path.resolve(raw));
  } catch {
    return path.resolve(raw);
  }
}

function serverBuildIdentity() {
  return `sha256:${crypto.createHash("sha256")
    .update(fs.readFileSync(supervisionSelfScript()))
    .update(fs.readFileSync(new URL("./fm-playbot-engine-readiness.mjs", import.meta.url)))
    .update(fs.readFileSync(new URL("./fm-playbot-addon-guard.mjs", import.meta.url)))
    .update(fs.readFileSync(new URL("./fm-lane-workspace-bridge.py", import.meta.url)))
    .digest("hex")}`;
}

function supervisionStateDir() {
  const state = path.join(controllerRoot(), "state");
  let stat;
  try {
    stat = fs.lstatSync(state);
  } catch {
    supervisionRefuse(`${state} does not exist, so PLAYBOT_LANES_CONTROLLER_ROOT is not a firstmate home that can hold a watcher poll`);
  }
  if (!stat.isDirectory() || stat.isSymbolicLink()) {
    supervisionRefuse(`${state} is not a real directory, so no watcher poll can be written there`);
  }
  return state;
}

// fm-check-register.sh resolves its state directory as
// ${FM_STATE_OVERRIDE:-$FM_HOME/state}, so an inherited override would bind a
// directory other than the one this arming just wrote into - and if a check of
// the same name happened to live there, it would report success for bytes this
// server never wrote. The arming deliberately resolves state from the
// controller root, so the redirecting variables are cleared for this child and
// FM_HOME alone decides.
function supervisionRegister(taskId, register) {
  const env = { ...process.env, FM_HOME: controllerRoot() };
  delete env.FM_STATE_OVERRIDE;
  delete env.FM_ROOT_OVERRIDE;
  const result = spawnSync(register, [taskId], {
    env,
    encoding: "utf8",
    timeout: 20_000,
  });
  if (result.error) return { ok: false, detail: result.error.message };
  if (result.status !== 0) {
    const detail = `${result.stderr ?? ""} ${result.stdout ?? ""}`.trim() || `exit ${result.status}`;
    return { ok: false, detail };
  }
  return { ok: true, detail: String(result.stdout ?? "").trim() };
}

function supervisionWriteCheck(state, taskId, script) {
  return supervisionPublish(state, `${taskId}.check.sh`, script, 0o700);
}

// The armed poll must not rewrite its own check to remember anything: the
// watcher executes only the exact bytes fm-check-register.sh bound, so a check
// that edited itself would disarm itself. The last observed status therefore
// lives in this private sidecar beside the check, written with the same atomic
// temp-then-rename discipline, and is removed with the check when the poll
// retires or the task is torn down.
function supervisionSidecarPath(state, taskId) {
  return path.join(state, `${taskId}.lane-poll`);
}

// The worker's exchange is inside its registered worktree; only this controller
// calls the bridge with a Firstmate home or runs the privileged helper commands.
function laneWorkspaceBridge(verb, state, taskId, root) {
  const script = new URL("./fm-lane-workspace-bridge.py", import.meta.url);
  const result = spawnSync("python3", [script.pathname, verb === "collect" ? "collect-only" : verb, path.dirname(state), taskId, root], {
    encoding: "utf8", timeout: 180_000,
  });
  if (result.error || result.status !== 0) {
    throw new Error(`lane workspace ${verb} failed: ${(result.stderr ?? result.error?.message ?? "").trim() || `exit ${result.status}`}`);
  }
}

// One observation is a status AND the row's updated_at, because a bare status
// cannot tell a worker that ran and finished from one that never started: both
// read back as 'ready'. threadRows() already selects t.updated_at, so the pair
// costs no extra read and no extra file.
function supervisionField(value) {
  return String(value ?? "").replace(/[\r\n]+/g, " ");
}

function supervisionDeliveryState(value) {
  return SUPERVISION_DELIVERY_STATES.has(value) ? value : "unconfirmed";
}

function supervisionMessageKey(value) {
  if (typeof value !== "string" || value.length === 0) return null;
  return `sha256:${crypto.createHash("sha256").update(value).digest("hex")}`;
}

function supervisionThreadKey(value) {
  return supervisionMessageKey(value);
}

function supervisionTimestampMs(value) {
  const parsed = Date.parse(String(value ?? ""));
  return Number.isFinite(parsed) ? parsed : null;
}

function supervisionWriteSidecar(state, taskId, observation) {
  const delivery = supervisionDeliveryState(observation.deliveryState);
  const messageKey = observation.messageKey ?? "none";
  const acceptanceMs = observation.acceptanceMs ?? "none";
  const threadKey = observation.threadKey ?? "none";
  const body = `${SUPERVISION_SIDECAR_VERSION}\n${supervisionField(observation.status)}\n${supervisionField(observation.updatedAt)}\n${delivery}\n${supervisionField(observation.generation)}\n${messageKey}\n${acceptanceMs}\n${threadKey}\n`;
  return supervisionPublish(state, `${taskId}.lane-poll`, body, 0o600);
}

function supervisionSameObservation(left, right) {
  return Boolean(left) && Boolean(right)
    && left.status === supervisionField(right.status)
    && left.updatedAt === supervisionField(right.updatedAt)
    && supervisionDeliveryState(left.deliveryState) === supervisionDeliveryState(right.deliveryState)
    && (left.messageKey ?? null) === (right.messageKey ?? null)
    && (left.acceptanceMs ?? null) === (right.acceptanceMs ?? null)
    && (left.threadKey ?? null) === (right.threadKey ?? null)
    && (left.generation ?? null) === (right.generation ?? null);
}

function supervisionPublish(state, name, contents, mode) {
  const target = path.join(state, name);
  const tmp = path.join(state, `.fm-playbot-check.${process.pid}.${crypto.randomBytes(4).toString("hex")}.tmp`);
  try {
    fs.writeFileSync(tmp, contents, { encoding: "utf8", mode });
    // writeFileSync's mode is masked by the umask this server inherited, and
    // fm-check-register.sh requires the check to be exactly 0700, so the mode
    // is set explicitly rather than requested.
    fs.chmodSync(tmp, mode);
    fs.renameSync(tmp, target);
  } catch (error) {
    fs.rmSync(tmp, { force: true });
    supervisionRefuse(`could not write ${target}: ${error instanceof Error ? error.message : String(error)}`);
  }
  return target;
}

function supervisionReadSidecarText(state, taskId) {
  try {
    return fs.readFileSync(supervisionSidecarPath(state, taskId), "utf8");
  } catch {
    return null;
  }
}

function supervisionReadSidecar(state, taskId) {
  const text = supervisionReadSidecarText(state, taskId);
  if (text === null) return null;
  const lines = text.split("\n");
  if (!lines[1]) return null;
  if (lines[0] === SUPERVISION_SIDECAR_VERSION_V2) {
    return { status: lines[1], updatedAt: lines[2] ?? "", deliveryState: "unconfirmed", generation: null };
  }
  if (lines[0] === SUPERVISION_SIDECAR_VERSION_V3 && ["delivered", "unconfirmed"].includes(lines[3])) {
    return { status: lines[1], updatedAt: lines[2] ?? "", deliveryState: lines[3], generation: null };
  }
  if (lines[0] === SUPERVISION_SIDECAR_VERSION_V4
    && ["delivered", "unconfirmed"].includes(lines[3])
    && /^[a-f0-9]{32}$/.test(lines[4] ?? "")) {
    return { status: lines[1], updatedAt: lines[2] ?? "", deliveryState: lines[3], generation: lines[4] };
  }
  if (lines[0] === SUPERVISION_SIDECAR_VERSION_V5) {
    if (!SUPERVISION_DELIVERY_STATES.has(lines[3])
      || !/^[a-f0-9]{32}$/.test(lines[4] ?? "")) return null;
    return { status: lines[1], updatedAt: lines[2] ?? "", deliveryState: lines[3], generation: lines[4], messageKey: null };
  }
  if (lines[0] === SUPERVISION_SIDECAR_VERSION_V6) {
    if (!SUPERVISION_DELIVERY_STATES.has(lines[3])
      || !/^[a-f0-9]{32}$/.test(lines[4] ?? "")
      || !/^(?:none|sha256:[a-f0-9]{64})$/.test(lines[5] ?? "")) return null;
    return {
      status: lines[1],
      updatedAt: lines[2] ?? "",
      deliveryState: lines[3],
      generation: lines[4],
      messageKey: lines[5] === "none" ? null : lines[5],
      acceptanceMs: null,
    };
  }
  if (lines[0] === SUPERVISION_SIDECAR_VERSION_V7) {
    if (!SUPERVISION_DELIVERY_STATES.has(lines[3])
      || !/^[a-f0-9]{32}$/.test(lines[4] ?? "")
      || !/^(?:none|sha256:[a-f0-9]{64})$/.test(lines[5] ?? "")
      || !/^(?:none|[0-9]+)$/.test(lines[6] ?? "")) return null;
    return {
      status: lines[1],
      updatedAt: lines[2] ?? "",
      deliveryState: lines[3],
      generation: lines[4],
      messageKey: lines[5] === "none" ? null : lines[5],
      acceptanceMs: lines[6] === "none" ? null : Number(lines[6]),
      threadKey: null,
    };
  }
  if (lines[0] !== SUPERVISION_SIDECAR_VERSION
    || !SUPERVISION_DELIVERY_STATES.has(lines[3])
    || !/^[a-f0-9]{32}$/.test(lines[4] ?? "")
    || !/^(?:none|sha256:[a-f0-9]{64})$/.test(lines[5] ?? "")
    || !/^(?:none|[0-9]+)$/.test(lines[6] ?? "")
    || !/^(?:none|sha256:[a-f0-9]{64})$/.test(lines[7] ?? "")) return null;
  return {
    status: lines[1],
    updatedAt: lines[2] ?? "",
    deliveryState: lines[3],
    generation: lines[4],
    messageKey: lines[5] === "none" ? null : lines[5],
    acceptanceMs: lines[6] === "none" ? null : Number(lines[6]),
    threadKey: lines[7] === "none" ? null : lines[7],
  };
}

// A bounded, read-only projection for the crew board. An armed check and its
// observed-state sidecar identify a dispatched lane; Playbot's current thread
// row decides whether that lane is still live. A lane whose task was delivered
// and whose chat now waits for input is still live work: it is parked on the
// captain, so it is reported as a parked lane linked to the chat holding the
// card to answer. A lane whose task never arrived keeps its delivery state
// instead, because nothing is waiting on the captain.
function boardLanes(state) {
  let threads;
  try { threads = threadRows(); } catch { return []; }
  let names;
  try { names = fs.readdirSync(state); } catch { return []; }
  const rows = [];
  for (const name of names.filter((value) => value.endsWith(".lane-poll"))) {
    const taskId = name.slice(0, -".lane-poll".length);
    if (!supervisionTaskIdValid(taskId)) continue;
    const check = path.join(state, `${taskId}.check.sh`);
    const trust = path.join(state, `${taskId}.check-trust`);
    try {
      if (!fs.lstatSync(check).isFile() || !fs.lstatSync(trust).isFile()) continue;
      const bytes = fs.readFileSync(check);
      const binding = `fm-custom-check-v1\n${crypto.createHash("sha256").update(bytes).digest("hex")}\n`;
      if (fs.readFileSync(trust, "utf8") !== binding
        || !supervisionCheckIsOurs(bytes.toString("utf8"))) continue;
    } catch { continue; }
    const record = supervisionReadSidecar(state, taskId);
    if (!record?.threadKey) continue;
    const thread = threads.find((row) => supervisionThreadKey(row.thread_id) === record.threadKey);
    if (!thread || thread.archived || thread.archive_state !== "active") continue;
    const delivery = record.deliveryState;
    const status = String(thread.agent_status ?? "unknown");
    if (["failed", "recalled"].includes(delivery)) continue;
    const undelivered = ["queued", "sending", "recall-pending", "unconfirmed"].includes(delivery);
    const parked = status === "pending_input" && !undelivered;
    if (status !== "working" && !parked && !undelivered) continue;
    const since = Date.parse(thread.updated_at ?? "");
    const chat = `playbot://workspace/${thread.workspace_id}/thread/${thread.thread_id}`;
    rows.push({
      id: taskId, kind: "playbot", project: thread.project_name || "unknown project",
      title: `[Playbot] ${thread.title || taskId}`,
      phase: status === "working" ? "working" : parked ? "parked" : delivery,
      phase_since: Number.isFinite(since) ? Math.floor(since / 1000) : Math.floor(Date.now() / 1000),
      note: parked ? "Waiting on you: answer the card in this Playbot chat" : `Playbot lane ${delivery}`,
      model: thread.execution_model ?? null, effort: thread.execution_reasoning_level ?? null,
      pr_url: parked ? chat : null, endpoint: "playbot", gone: false, left_at: null,
    });
  }
  return rows;
}

function supervisionCheckLockAcquire(state, taskId, taskRecord = false) {
  const helper = path.join(path.dirname(supervisionSelfScript()), "fm-check-publish-lock.sh");
  return new Promise((resolve, reject) => {
    const child = spawn(helper, [state, taskId, ...(taskRecord ? ["--task-record"] : [])], { stdio: ["pipe", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    let settled = false;
    const finish = (error = null) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (error) reject(error);
      else resolve({ child });
    };
    const timer = setTimeout(() => {
      child.kill("SIGTERM");
      finish(new Error(`timed out acquiring the shared publication lock for state/${taskId}.check.sh`));
    }, 12_000);
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
      if (stdout === "locked\n") finish();
      else if (stdout.includes("\n")) {
        child.kill("SIGTERM");
        finish(new Error(`could not verify the shared publication lock for state/${taskId}.check.sh`));
      }
    });
    child.stderr.on("data", (chunk) => { stderr += chunk.toString(); });
    child.once("error", (error) => finish(new Error(`could not acquire the shared publication lock for state/${taskId}.check.sh: ${supervisionErrorDetail(error)}`)));
    child.once("close", (status) => {
      if (!settled) finish(new Error(`could not acquire the shared publication lock for state/${taskId}.check.sh: ${stderr.trim() || `exit ${status}`}`));
    });
  });
}

function supervisionCheckLockRelease(held, taskId) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (problem) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(problem);
    };
    const timer = setTimeout(() => {
      held.child.kill("SIGKILL");
      finish(`timed out releasing the shared publication lock for state/${taskId}.check.sh`);
    }, 2_000);
    held.child.once("exit", (status) => finish(status === 0 ? null : `could not release the shared publication lock for state/${taskId}.check.sh: exit ${status}`));
    held.child.once("error", (error) => finish(`could not release the shared publication lock for state/${taskId}.check.sh: ${supervisionErrorDetail(error)}`));
    held.child.stdin.end("release\n");
  });
}

async function supervisionWithCheckLock(state, taskId, callback, taskRecord = false) {
  const held = await supervisionCheckLockAcquire(state, taskId, taskRecord);
  let result;
  let problem = null;
  try {
    result = await callback();
  } catch (error) {
    problem = error;
  }
  const releaseProblem = await supervisionCheckLockRelease(held, taskId);
  if (problem) {
    const detail = supervisionErrorDetail(problem);
    supervisionRefuse(releaseProblem ? `${detail}; ${releaseProblem}` : detail);
  }
  if (releaseProblem) supervisionRefuse(releaseProblem);
  return result;
}

// Retire exactly what arming created. The merged-PR poll retires itself the same
// way through fm_pr_poll_retirement_publish, and for the same reason: a check
// nothing will act on again must stop being armed rather than re-waking
// firstmate every check interval for news it has already handled.
function supervisionRetire(state, taskId) {
  const checkName = `${taskId}.check.sh`;
  const checkPath = path.join(state, checkName);
  try {
    fs.rmSync(checkPath, { force: true });
    try {
      fs.lstatSync(checkPath);
      return { checkRemoved: false, problems: [`${checkName}: removal reported success but the check still exists`] };
    } catch (error) {
      if (!(error instanceof Error) || error.code !== "ENOENT") {
        return { checkRemoved: false, problems: [`${checkName}: could not confirm removal: ${error instanceof Error ? error.message : String(error)}`] };
      }
    }
  } catch (error) {
    return { checkRemoved: false, problems: [`${checkName}: ${error instanceof Error ? error.message : String(error)}`] };
  }

  const problems = [];
  // The executable check is what fires, so its trust binding and observed-state
  // record are removed only after the check is confirmed gone. If check removal
  // fails, leaving all three artifacts intact keeps the poll armed and registered
  // instead of turning it into a rejected unauthenticated check on every sweep.
  for (const name of [`${taskId}.check-trust`, `${taskId}.lane-poll`]) {
    try {
      fs.rmSync(path.join(state, name), { force: true });
    } catch (error) {
      problems.push(`${name}: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  return { checkRemoved: true, problems };
}

// Write the sidecar and bind the check, in that order, so a poll can never run
// against a state directory that has no record of what it last saw.
function supervisionBind({ state, taskId, register, observation }) {
  try {
    supervisionWriteSidecar(state, taskId, observation);
  } catch (error) {
    return { ok: false, detail: `the poll's observed-state record could not be written: ${error instanceof Error ? error.message : String(error)}` };
  }
  const registration = supervisionRegister(taskId, register);
  if (!registration.ok) {
    return { ok: false, detail: `fm-check-register.sh refused to bind state/${taskId}.check.sh: ${registration.detail}` };
  }
  return { ok: true, detail: registration.detail };
}

// A failed arming must never leave the task with LESS supervision than it had.
// fm-check-register.sh removes the trust file when its own final verify fails,
// so even an identical-bytes re-arm has to be restored and rebound; only an
// arming that created the check from nothing removes it outright.
function supervisionRestore({ state, taskId, register, existed, previousCheck, previousSidecar }) {
  try {
    if (existed) {
      supervisionWriteCheck(state, taskId, previousCheck);
      if (previousSidecar === null) fs.rmSync(supervisionSidecarPath(state, taskId), { force: true });
      else supervisionPublish(state, `${taskId}.lane-poll`, previousSidecar, 0o600);
      const registration = supervisionRegister(taskId, register);
      if (!registration.ok) return { ok: false, detail: `restoration re-registration failed: ${registration.detail}` };
      return { ok: true, detail: registration.detail };
    }
    fs.rmSync(path.join(state, `${taskId}.check.sh`), { force: true });
    fs.rmSync(supervisionSidecarPath(state, taskId), { force: true });
    return { ok: true, detail: "removed the unbound replacement" };
  } catch (error) {
    return { ok: false, detail: `restoration failed: ${error instanceof Error ? error.message : String(error)}` };
  }
}

// The accepted row is recorded before the poll ever runs so its task-specific
// activity boundary separates this turn from any turn that finished before it.
function supervisionArmingBaseline(worker) {
  return {
    status: String(worker.agent_status ?? "unknown"),
    updatedAt: String(worker.updated_at ?? ""),
    acceptanceMs: supervisionTimestampMs(worker.last_user_activity_at),
    threadKey: supervisionThreadKey(worker.thread_id),
  };
}

function supervisionArmingObservation(baseline, delivery, generation) {
  return {
    ...baseline,
    deliveryState: delivery?.state === "steering" ? "delivered" : supervisionDeliveryState(delivery?.state),
    messageKey: supervisionMessageKey(delivery?.messageId),
    acceptanceMs: baseline.acceptanceMs ?? null,
    generation,
  };
}

async function supervisionPrepareRecall(threadId, messageId) {
  const messageKey = supervisionMessageKey(messageId);
  const threadKey = supervisionThreadKey(threadId);
  if (!messageKey || !threadKey) return [];
  const state = path.join(controllerRoot(), "state");
  let stat;
  try {
    stat = fs.lstatSync(state);
  } catch {
    return [];
  }
  if (!stat.isDirectory() || stat.isSymbolicLink()) return [];
  const tasks = fs.readdirSync(state)
    .filter((name) => name.endsWith(".lane-poll"))
    .map((name) => name.slice(0, -".lane-poll".length))
    .filter(supervisionTaskIdValid)
    .filter((taskId) => {
      const previous = supervisionReadSidecar(state, taskId);
      return previous?.threadKey === threadKey
        && previous.messageKey === messageKey
        && ["queued", "sending"].includes(previous.deliveryState);
    });
  const prepared = [];
  for (const taskId of tasks) {
    await supervisionWithCheckLock(state, taskId, () => {
      const previous = supervisionReadSidecar(state, taskId);
      if (!previous
        || previous.messageKey !== messageKey
        || previous.threadKey !== threadKey
        || !["queued", "sending"].includes(previous.deliveryState)) return;
      supervisionWriteSidecar(state, taskId, { ...previous, deliveryState: "recall-pending" });
      prepared.push({
        state,
        taskId,
        generation: previous.generation,
        messageKey,
        threadKey,
        deliveryState: previous.deliveryState,
        acceptanceMs: previous.acceptanceMs,
      });
    });
  }
  return prepared;
}

async function supervisionResolveRecall(prepared, outcome, threadId) {
  const problems = [];
  let row = null;
  if (outcome === "not-recallable") {
    try {
      row = threadRowById(threadId);
    } catch {
      row = null;
    }
  }
  for (const item of prepared) {
    try {
      const rolloutAcceptanceMs = outcome === "not-recallable"
        && item.threadKey === supervisionThreadKey(row?.thread_id)
        ? supervisionRolloutAcceptanceMs(row, item.messageKey, item.acceptanceMs)
        : null;
      await supervisionWithCheckLock(item.state, item.taskId, () => {
        const current = supervisionReadSidecar(item.state, item.taskId);
        if (!current
          || current.generation !== item.generation
          || current.messageKey !== item.messageKey
          || current.threadKey !== item.threadKey
          || current.deliveryState !== "recall-pending") return;
        const deliveryState = outcome === "recalled"
          ? "recalled"
          : outcome === "not-recallable" && rolloutAcceptanceMs !== null
            ? "delivered"
            : outcome === "not-recallable" ? item.deliveryState : "recall-pending";
        const acceptanceMs = rolloutAcceptanceMs === null
          ? current.acceptanceMs
          : Math.max(current.acceptanceMs ?? rolloutAcceptanceMs, rolloutAcceptanceMs);
        supervisionWriteSidecar(item.state, item.taskId, { ...current, deliveryState, acceptanceMs });
      });
    } catch (error) {
      problems.push(`state/${item.taskId}.lane-poll: ${supervisionErrorDetail(error)}`);
    }
  }
  return problems;
}

// Lane records are Firstmate task identities, not ownership of Playbot's
// workspace or runtime endpoint. Existing spawn records remain byte-identical.
function laneMeta(file) {
  const stat = fs.lstatSync(file);
  if (!stat.isFile() || stat.isSymbolicLink()) throw new Error("task metadata is not a regular file");
  const meta = {};
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    if (!line) continue;
    const at = line.indexOf("=");
    if (at < 1 || /[\0\r]/.test(line)) throw new Error("lane metadata is malformed or ambiguous");
    const key = line.slice(0, at);
    const identityKey = key === "kind" || key === "spawn_gen" || key === "mode" || key.startsWith("playbot_");
    if (identityKey && Object.hasOwn(meta, key)) throw new Error("lane metadata is malformed or ambiguous");
    // Existing writers append bookkeeping; match fm_meta_get's last-wins
    // semantics without allowing an identity field to change ambiguously.
    meta[key] = line.slice(at + 1);
  }
  if (meta.kind === "lane" && stat.nlink !== 1) throw new Error("lane metadata is not a private regular file");
  return meta;
}

function laneTaskBranch(file) {
  const meta = laneMeta(file);
  if (meta.kind !== "lane" || !meta.playbot_project || !meta.playbot_workspace || !meta.project || !meta.worktree) throw new Error("lane task identity is incomplete");
  if (meta.playbot_desktop) process.env.PLAYBOT_DESKTOP_DIR = supervisionPath(meta.playbot_desktop, "lane desktop directory");
  const project = topology().find((candidate) => candidate.id === meta.playbot_project);
  if (!project?.roots.some((candidate) => canonicalPath(candidate.path) === canonicalPath(meta.project))) throw new Error("lane project root differs from recorded Playbot project");
  const workspace = project?.workspaces.find((candidate) => candidate.id === meta.playbot_workspace && candidate.archiveState === "active");
  const root = workspace?.roots.filter((candidate) => canonicalPath(candidate.path) === canonicalPath(meta.worktree));
  if (!root || root.length !== 1 || !root[0].branch) throw new Error("lane workspace has no exact recorded worktree branch");
  if (meta.playbot_branch && meta.playbot_branch !== root[0].branch) throw new Error("lane metadata branch differs from recorded Playbot workspace branch");
  return root[0].branch;
}

function laneIdentityHelper(helper, state, taskId, phase = "capture") {
  const data = path.join(controllerRoot(), "data");
  const result = spawnSync("bash", [
    "-c",
    `. "$1" || { echo "task libraries could not be loaded" >&2; exit 2; }
case "$5" in
  prepare)
    fm_task_lane_creation_allowed "$2" "$4" "$3" || { printf '%s\\n' "$FM_TASK_LANE_CREATION_ERROR" >&2; exit 3; }
    ;;
  commit|rollback)
    lib_dir=\${1%/*}
    { . "$lib_dir/fm-tasks-axi-lib.sh" && . "$lib_dir/fm-backlog-transition-lib.sh"; } || { echo "task libraries could not be loaded" >&2; exit 2; }
    if [ "$5" = rollback ]; then
      fm_backlog_dispatch_rollback "$2/$3.meta" "$lib_dir/fm-busy-event.sh" "$2" "$3" "" \\
        || { printf 'lane identity rollback failed: %s\\n' "$FM_BACKLOG_TRANSITION_ERROR" >&2; exit 3; }
    elif fm_backlog_transition_applies "$FM_HOME/config" "$4" lane; then
      fm_backlog_atomic_transition dispatch "$2/$3.meta" "$4" "$3" "$2" \\
        || { printf 'backlog dispatch transition failed: %s\\n' "\${FM_BACKLOG_TRANSITION_ERROR:-unknown error}" >&2; exit 3; }
    else
      [ "$?" -eq 1 ] || { printf 'backlog posture could not be read: %s\\n' "\${FM_BACKLOG_TRANSITION_ERROR:-unknown error}" >&2; exit 3; }
    fi
    ;;
  capture) fm_task_spawn_gen_capture "$2" "$3" || { printf 'state/%s.meta is unreadable or has a malformed spawn generation\\n' "$3" >&2; exit 3; } ;;
  *) exit 2 ;;
esac`,
    "fm-playbot-lane-identity", helper, state, taskId, data, phase,
  ], { env: { ...process.env, FM_HOME: controllerRoot(), FM_STATE_OVERRIDE: state, FM_DATA_OVERRIDE: data }, encoding: "utf8", timeout: 20_000 });
  if (result.error?.code === "ETIMEDOUT" || result.signal) {
    throw new Error(`firstmate task '${taskId}' identity ${phase} timed out; retry the dispatch`);
  }
  if (result.error || result.status !== 0) {
    const detail = (result.stderr ?? "").trim().split("\n").filter(Boolean).pop()
      ?? (result.error ? supervisionErrorDetail(result.error) : `exit ${result.status}`);
    throw new Error(`firstmate task '${taskId}' cannot start a lane task: ${detail}`);
  }
  return result.stdout;
}

function laneIdentityHelperPath() {
  return path.join(path.dirname(supervisionSelfScript()), "fm-pr-lib.sh");
}

function homeCommand(script, args, timeout = 15_000) {
  const result = spawnSync(path.join(path.dirname(supervisionSelfScript()), script), args, {
    env: { ...process.env, FM_HOME: controllerRoot(), FM_STATE_OVERRIDE: supervisionStateDir() },
    encoding: "utf8", timeout, windowsHide: true,
  });
  if (result.error || result.signal || result.status !== 0) {
    throw new Error(`${script} failed: ${(result.stderr ?? "").trim() || result.error?.message || `exit ${result.status}`}`);
  }
  return result.stdout;
}

async function adoptPr(project, args) {
  const number = args.pullRequestNumber;
  if (!Number.isSafeInteger(number) || number < 1 || args.url !== `https://github.com/Lila-Games-Github/frogpile/pull/${number}`) throw new Error("adopt_pr requires one canonical FrogPile PR URL and number");
  if (!/^ET-[0-9]+$/.test(args.ticketId ?? "") || !/^[0-9a-f]{40}$/.test(args.expectedHead ?? "")) throw new Error("adopt_pr requires an ET ticket id and full head SHA");
  const workspace = resolveWorkspace(project, args.workspace);
  if (workspace.id !== args.workspace || workspace.archiveState !== "active") throw new Error("adopt_pr requires an exact active workspace id");
  const roots = workspace.roots.filter((root) => root.branch === args.expectedBranch);
  if (roots.length !== 1) throw new Error("adopt_pr branch must match exactly one workspace root");
  const db = openDb(appDbPath());
  let binding;
  try { binding = queryOne(db, "SELECT pull_request_number FROM workspace_roots WHERE workspace_id = ? AND project_root_id = ?", [workspace.id, roots[0].projectRootId]); }
  finally { db.close(); }
  if (binding?.pull_request_number !== number) throw new Error("Playbot workspace is not bound to this PR");
  if (git(roots[0].path, ["rev-parse", "HEAD"]).trim() !== args.expectedHead) throw new Error("Playbot workspace head differs from the PR head");
  const chats = threadsForProject(project.id, workspace.id).filter((row) => !row.ephemeral && !row.archived);
  if (chats.length !== 1) throw new Error(`adopt_pr requires the sole original non-ephemeral chat; found ${chats.length}`);
  const worker = chats[0];
  const taskId = `frogpile-playbot-pr-${number}`;
  const metaPath = path.join(supervisionStateDir(), `${taskId}.meta`);
  if (fs.existsSync(metaPath)) {
    const meta = laneMeta(metaPath);
    if (meta.kind !== "lane" || meta.playbot_workspace !== workspace.id || meta.playbot_thread !== worker.thread_id || (meta.pr && meta.pr !== args.url) || meta.ticket_id !== args.ticketId || meta.landing_branch !== "development") throw new Error(`existing task ${taskId} does not match this PR and original chat`);
    if (!meta.pr) homeCommand("fm-pr-check.sh", [taskId, args.url], 15_000);
    return { taskId, thread: publicThread(worker), workspaceId: workspace.id, url: args.url, adopted: false };
  }
  const briefDir = path.join(controllerRoot(), "data", taskId);
  fs.mkdirSync(briefDir, { recursive: true, mode: 0o700 });
  const brief = path.join(briefDir, "brief.md");
  const briefText = `# Adopted Playbot pull request\n\nTrack ${args.url} against development and carry its landing through Firstmate.\nAfter merge, ask the original Playbot chat to move Rocketboard ticket ${args.ticketId} to Done.\n`;
  if (!fs.existsSync(brief)) fs.writeFileSync(brief, briefText, { flag: "wx", mode: 0o600 });
  else if (fs.readFileSync(brief, "utf8") !== briefText) throw new Error(`existing brief for ${taskId} does not match this PR and ticket`);
  const show = spawnSync(path.join(path.dirname(supervisionSelfScript()), "fm-tasks-axi.sh"), ["show", taskId], { env: { ...process.env, FM_HOME: controllerRoot() }, encoding: "utf8", timeout: 10_000 });
  if (show.status === 1) homeCommand("fm-tasks-axi.sh", ["add", taskId, `Land Playbot ${args.ticketId} pull request`, "--kind", "ship", "--repo", "frogpile", "--queue"], 10_000);
  else if (show.status !== 0) throw new Error(`backlog lookup for ${taskId} failed: ${show.stderr || show.error?.message || `exit ${show.status}`}`);
  const captured = preflightTerminalLaneIdentity(taskId, worker);
  await ensureTerminalLaneIdentity(taskId, worker, "development", "direct-PR", captured, { ticket_id: args.ticketId });
  homeCommand("fm-pr-check.sh", [taskId, args.url], 15_000);
  return { taskId, thread: publicThread(worker), workspaceId: workspace.id, url: args.url, adopted: true };
}

async function postMergeTicket(args) {
  if (!supervisionTaskIdValid(args.taskId)) throw new Error("post_merge_ticket task id is invalid");
  const meta = laneMeta(path.join(supervisionStateDir(), `${args.taskId}.meta`));
  if (meta.kind !== "lane" || meta.pr !== args.url || meta.ticket_id !== args.ticketId || !/^ET-[0-9]+$/.test(args.ticketId)) throw new Error("post_merge_ticket does not match the adopted task record");
  const number = /^https:\/\/github\.com\/Lila-Games-Github\/frogpile\/pull\/([1-9][0-9]*)$/.exec(args.url)?.[1];
  if (!number) throw new Error("post_merge_ticket requires the canonical FrogPile PR URL");
  const forge = spawnSync("gh-axi", ["api", `repos/Lila-Games-Github/frogpile/pulls/${number}`, "--jq", "{merged,html_url}|@base64"], { encoding: "utf8", timeout: 8_000 });
  if (forge.status !== 0 || forge.error) throw new Error(`post_merge_ticket could not verify the merged PR: ${forge.stderr || forge.error?.message}`);
  const encoded = /^  body: ([A-Za-z0-9+/=]+)$/m.exec(forge.stdout ?? "")?.[1];
  if (!encoded || !/\n  truncated: false(?:\n|$)/.test(forge.stdout)) throw new Error("post_merge_ticket received incomplete PR evidence");
  const verified = JSON.parse(Buffer.from(encoded, "base64").toString("utf8"));
  if (verified.merged !== true || verified.html_url !== args.url) throw new Error("post_merge_ticket refuses a PR that is not confirmed merged");
  const row = resolveThread(meta.playbot_project, meta.playbot_workspace, meta.playbot_thread);
  const marker = path.join(supervisionStateDir(), `${args.taskId}.post-merge-ticket`);
  if (fs.existsSync(marker)) return { sent: false, reserved: true, threadId: meta.playbot_thread };
  fs.writeFileSync(marker, `${args.url}\n${args.ticketId}\n${meta.playbot_thread}\n`, { flag: "wx", mode: 0o600 });
  const message = `The pull request ${args.url} has merged. Move Rocketboard ticket ${args.ticketId} to Done, then report the result.`;
  const sent = await sendMessage(row, message);
  return { sent: true, threadId: meta.playbot_thread, delivery: sent.delivery };
}

function laneIdentityBoundElsewhere(state, taskId, worker) {
  const meta = laneMeta(path.join(state, `${taskId}.meta`));
  if (meta.kind === "lane" && (!worker || meta.playbot_workspace !== worker.workspace_id || meta.playbot_thread !== worker.thread_id)) {
    throw new Error(`firstmate lane task '${taskId}' already names another workspace or thread`);
  }
}

// Open-question dependencies gate lane dispatch exactly as they gate fm-spawn.sh:
// bin/fm-open-questions-lib.sh's fm_oq_dispatch_check owns the registry lookup,
// the section and line forms, and every refusal message. It applies to a task
// whose durable brief exists in the controller home. Without a worktree it runs
// the brief check over every Playbot project root's repository before anything is
// created; with one it also checks the register against that dispatch workspace.
// Returns null when the brief declares no section, else the declaring repository.
function laneOpenQuestionsCheck(taskId, projectRootPaths, worktree = null) {
  const brief = path.join(controllerRoot(), "data", taskId, "brief.md");
  if (!fs.existsSync(brief)) return null;
  const lib = path.join(path.dirname(supervisionSelfScript()), "fm-open-questions-lib.sh");
  const env = { ...process.env, FM_HOME: controllerRoot(), FM_DATA_OVERRIDE: path.join(controllerRoot(), "data") };
  delete env.FM_ROOT_OVERRIDE;
  const result = spawnSync("bash", [
    "-c",
    `. "$1" || { echo "error: open-question library could not be loaded" >&2; exit 2; }
id=$2 brief=$3 worktree=$4
shift 4
fm_oq_dispatch_check "$id" "$brief" "$(date +%Y-%m-%d)" "$@" || exit 3
[ "$FM_OQ_DECLARED" -eq 1 ] || exit 0
if [ -n "$worktree" ]; then
  fm_oq_register_check "$worktree" || { echo "error: refusing to dispatch $id: its open-question dependencies do not match the register on the dispatch base" >&2; exit 3; }
fi
printf '%s\\n' "$FM_OQ_PROJECT_DIR"`,
    "fm-playbot-lane-open-questions", lib, taskId, brief, worktree ?? "", ...projectRootPaths,
  ], { env, encoding: "utf8", timeout: 20_000 });
  if (result.error || result.signal || result.status !== 0) {
    const detail = String(result.stderr ?? "").trim().split("\n").filter(Boolean)
      .map((line) => line.replace(/^error: /, "")).join("; ")
      || (result.error ? supervisionErrorDetail(result.error) : `exit ${result.status ?? result.signal}`);
    throw new Error(`firstmate task '${taskId}' cannot dispatch to a lane: ${detail}`);
  }
  return String(result.stdout).trim() || null;
}

// A registry clone path and its register path name the repository's top level,
// while a Playbot project root may be a subdirectory of it (FrogPile's root is
// ProjectWhite/prototype-game), so both sides are compared at the git top level.
function laneRepositoryTop(rootPath) {
  try {
    return String(git(rootPath, ["rev-parse", "--show-toplevel"])).trim() || rootPath;
  } catch {
    return rootPath;
  }
}

function laneOpenQuestionsProjectDirs(project) {
  return [...new Set(project.roots.map((root) => laneRepositoryTop(root.path)))];
}

// The dispatch workspace's repository top level that holds the declaring
// project's register.
function laneOpenQuestionsWorktree(project, workspace, declaringRoot) {
  const projectRoot = project.roots.find((candidate) => laneRepositoryTop(candidate.path) === declaringRoot);
  const root = workspace?.roots.find((candidate) => candidate.projectRootId === projectRoot?.id);
  if (!root?.path) throw new Error(`the dispatch workspace has no root for ${declaringRoot}, so its open-question register cannot be checked`);
  return laneRepositoryTop(root.path);
}

// Runs before any workspace or chat exists, so an ineligible task is refused
// without leaving a Playbot pair behind. The lock-held recheck stays authoritative.
function preflightTerminalLaneIdentity(taskId, worker) {
  const state = supervisionStateDir();
  const helper = laneIdentityHelperPath();
  // Capture before waiting: a task removed while this dispatch waits is retired,
  // not permission to recreate the same id against another worker.
  const captured = laneIdentityHelper(helper, state, taskId);
  if (captured !== "missing") laneIdentityBoundElsewhere(state, taskId, worker);
  else laneIdentityHelper(helper, state, taskId, "prepare");
  return captured;
}

async function ensureTerminalLaneIdentity(taskId, worker, landingBranch, mode, captured, extraFields = {}) {
  const state = supervisionStateDir();
  const helper = laneIdentityHelperPath();
  if (captured !== "missing") {
    laneIdentityBoundElsewhere(state, taskId, worker);
    return;
  }
  await supervisionWithCheckLock(state, taskId, () => {
    const current = laneIdentityHelper(helper, state, taskId);
    if (current !== captured) throw new Error(`firstmate task '${taskId}' incarnation changed during dispatch`);
    laneIdentityHelper(helper, state, taskId, "prepare");
    const project = resolveProject(worker.project_id);
    const workspace = resolveWorkspace(project, worker.workspace_id);
    const root = workspace.roots.find((candidate) => candidate.projectRootId === project.defaultWorkingRootId) ?? workspace.roots[0];
    const projectRoot = project.roots.find((candidate) => candidate.id === root?.projectRootId);
    if (!root || !projectRoot) throw new Error("lane workspace has no registered project root");
    const persisted = threadRowById(worker.thread_id);
    const started = persisted && Date.parse(persisted.created_at);
    if (!persisted || persisted.workspace_id !== worker.workspace_id || persisted.project_id !== worker.project_id
      || (!Number.isFinite(started) && !extraFields.ticket_id)) throw new Error("lane routing facts are missing from the persisted Playbot thread row");
    const generation = `s${Date.now()}.${process.pid}.${crypto.randomBytes(16).toString("hex")}`;
    const fields = {
      kind: "lane",
      spawn_gen: generation,
      playbot_project: worker.project_id,
      playbot_workspace: worker.workspace_id,
      playbot_branch: root.branch,
      playbot_thread: worker.thread_id,
      playbot_desktop: desktopDir(),
      playbot_harness_home: harnessDir(),
      project: supervisionPath(projectRoot.path, "lane project root"),
      worktree: supervisionPath(root.path, "lane workspace root"),
      landing_branch: landingBranch ?? projectRoot.defaultBranch,
      mode: explicitLaneMode("dispatch", mode),
      routing_rule: extraFields.routing_rule ?? "manual",
      routing_reason: extraFields.routing_reason ?? "lane dispatch supplied no routing reason",
      routing_provider: "playbot",
      routing_harness: "playbot",
      routing_model: persisted.execution_model ?? "unknown-not-persisted",
      routing_effort: persisted.execution_reasoning_level ?? "unknown-not-persisted",
      ...(Number.isFinite(started) ? { routing_started_at: String(Math.floor(started / 1000)) } : {}),
      routing_instance_id: generation,
      ...extraFields,
    };
    if (Object.values(fields).some((value) => typeof value !== "string" || !value || /[\0\r\n]/.test(value))) {
      throw new Error("lane task identity has an empty or malformed field");
    }
    supervisionPublish(state, `${taskId}.meta`, Object.entries(fields).map(([key, value]) => `${key}=${value}\n`).join(""), 0o600);
    // The record and its queue transition use the same owner as shell spawns.
    // A failed start cannot leave a record that causes retry to skip its queue
    // transition. Roll back only the identity published by this locked attempt.
    try {
      laneIdentityHelper(helper, state, taskId, "commit");
    } catch (error) {
      try {
        if (laneIdentityHelper(helper, state, taskId) !== `value:${fields.spawn_gen}`) {
          throw new Error("provisional lane incarnation changed; preserving its record");
        }
        laneIdentityHelper(helper, state, taskId, "rollback");
      } catch (rollbackError) {
        throw new Error(`${supervisionErrorDetail(error)}; ${supervisionErrorDetail(rollbackError)}`);
      }
      throw error;
    }
  }, true);
}

// A retired workspace may no longer have a readable worktree. In that case
// inspect the exact branch Playbot recorded for every project root in the main
// clone, against the task's recorded landing branch. Use the same tree
// containment proof as fm-teardown.sh's content_in_default: an identical tree
// or a clean merge that adds nothing to the freshly fetched landing target.
// This path cannot infer the former work from an absent branch.
function laneTaskLandedFromProject(project, workspace, landingBranch, mode) {
  const coverage = workspaceRootCoverage(project, workspace);
  if (!coverage.complete) throw new Error("lane workspace root coverage is incomplete");
  if (!workspace.roots.length) throw new Error("lane workspace has no recorded roots");
  for (const root of workspace.roots) {
    const projectRoot = project.roots.find((candidate) => candidate.id === root.projectRootId);
    if (!projectRoot?.path || !root.branch) throw new Error("lane workspace has no project clone or recorded branch");
    const clone = canonicalPath(projectRoot.path);
    const branch = root.branch.replace(/^refs\/heads\//, "");
    const target = landingBranch.replace(/^refs\/heads\//, "");
    git(clone, ["check-ref-format", "--branch", branch]);
    git(clone, ["check-ref-format", "--branch", target]);
    if (branch === target) throw new Error("lane workspace uses the landing branch itself; task-specific work cannot be proven");
    assertNoGitAncestryOverrides(clone);
    if (String(git(clone, ["rev-parse", "--is-shallow-repository"])).trim() !== "false") {
      throw new Error(`lane project clone is shallow: ${clone}`);
    }
    const revision = String(git(clone, ["rev-parse", "--verify", `refs/heads/${branch}^{commit}`])).trim();
    const reading = inspectWorkspaceRoot(project, root, landingBranch, false);
    const blockers = reading.blockers.filter((blocker) => blocker.code !== "ignored-files");
    if (blockers.length) throw new Error(`lane workspace is not safely landed: ${blockers.map((blocker) => blocker.message).join("; ")}`);
    if (reading.head && reading.head.commit !== revision) {
      throw new Error(`lane workspace HEAD differs from its recorded branch ${branch}; preserving supervision`);
    }
    if (reading.orphan?.registered) {
      const registration = gitWorktreeEntries(clone).find((entry) => entry.path === canonicalPath(root.path));
      if (registration?.head !== revision) {
        throw new Error(`lane missing workspace HEAD differs from its recorded branch ${branch}; preserving supervision`);
      }
    }
    let targetRef;
    if (mode === "local-only") {
      targetRef = `refs/heads/${target}`;
    } else {
      // Fetch exactly the recorded target, as the ordinary teardown proof does.
      git(clone, ["remote", "get-url", "origin"]);
      remoteGit(clone, ["fetch", "--quiet", "origin", `+refs/heads/${target}:refs/remotes/origin/${target}`]);
      targetRef = `refs/remotes/origin/${target}`;
    }
    const targetCommit = String(git(clone, ["rev-parse", "--verify", `${targetRef}^{commit}`])).trim();
    // A branch identical to the landing tip supplies no independent evidence
    // that an unconfirmed delivery was ever worked on.
    if (revision === targetCommit) throw new Error("lane branch has no independently verifiable landed work; preserving supervision");
    const targetTree = String(git(clone, ["rev-parse", "--verify", `${targetCommit}^{tree}`])).trim();
    const revisionTree = String(git(clone, ["rev-parse", "--verify", `${revision}^{tree}`])).trim();
    if (revisionTree === targetTree) continue;
    let mergedTree;
    try {
      mergedTree = String(git(clone, ["merge-tree", "--write-tree", targetCommit, revision])).trim().split(/\r?\n/, 1)[0];
    } catch {
      throw new Error(`lane branch ${branch} is not safely landed in ${landingBranch}; preserving supervision`);
    }
    if (mergedTree !== targetTree) throw new Error(`lane branch ${branch} is not safely landed in ${landingBranch}; preserving supervision`);
  }
}

// A ready chat is idle, not proof of task completion; the lane's resolved
// status declaration supplies that distinction.
function laneTaskLandedVia(project, meta, namedCommits) {
  const names = namedCommits.split(",");
  if (!names.length || names.some((name) => !/^[0-9a-fA-F]{7,64}$/.test(name))) {
    throw new Error("--landed-via requires one or more comma-separated commit hashes");
  }
  const projectRoot = project.roots.find((root) => root.path && canonicalPath(root.path) === canonicalPath(meta.project));
  if (!projectRoot) throw new Error("lane recorded project clone is absent from its Playbot project");
  const clone = canonicalPath(projectRoot.path);
  const localGit = (args) => git(clone, args, { env: { ...gitEnvironment(), GIT_NO_LAZY_FETCH: "1" } });
  const branch = meta.landing_branch.replace(/^refs\/heads\//, "");
  localGit(["check-ref-format", "--branch", branch]);
  assertNoGitAncestryOverrides(clone, (_, args) => localGit(args));
  if (String(localGit(["rev-parse", "--is-shallow-repository"])).trim() !== "false") {
    throw new Error(`lane project clone is shallow: ${clone}`);
  }
  const target = String(localGit(["rev-parse", "--verify", `refs/heads/${branch}^{commit}`])).trim();
  const commits = [];
  for (const name of names) {
    let commit;
    try {
      commit = String(localGit(["rev-parse", "--verify", `${name}^{commit}`])).trim();
      localGit(["merge-base", "--is-ancestor", commit, target]);
    } catch {
      throw new Error(`landed-via commit ${name} is missing or is not an ancestor of recorded landing branch ${branch}`);
    }
    commits.push(commit);
  }
  return commits.join(",");
}

function laneWorkspaceAndChatAbsent(meta) {
  const db = openDb(appDbPath());
  try {
    return !queryOne(db, "SELECT id FROM workspaces WHERE id = ?", [meta.playbot_workspace])
      && !queryOne(db, "SELECT id FROM workspace_threads WHERE id = ?", [meta.playbot_thread]);
  } finally {
    db.close();
  }
}

function laneTaskState(file, retirable = false, state = path.dirname(file), landedVia = null) {
  const meta = laneMeta(file);
  if (meta.kind !== "lane" || !meta.spawn_gen || !meta.playbot_project || !meta.playbot_workspace || !meta.playbot_thread) throw new Error("lane task identity is incomplete");
  const canonicalTaskState = process.env.FM_STATE_OVERRIDE ?? (process.env.FM_HOME ? path.join(process.env.FM_HOME, "state") : null);
  if (canonicalTaskState && path.resolve(file) === path.resolve(canonicalTaskState, path.basename(file))
    && meta.worktree && pathPresence(path.join(meta.worktree, ".firstmate", path.basename(file, ".meta")))) {
    laneWorkspaceBridge("collect", canonicalTaskState, path.basename(file, ".meta"), meta.worktree);
  }
  process.env.PLAYBOT_DESKTOP_DIR = supervisionPath(meta.playbot_desktop, "lane desktop directory");
  process.env.PLAYBOT_HARNESS_HOME = supervisionPath(meta.playbot_harness_home, "lane harness directory");
  const row = threadRowById(meta.playbot_thread);
  if (row ? row.project_id !== meta.playbot_project || row.workspace_id !== meta.playbot_workspace || (!retirable && row.archive_state !== "active") : !retirable) {
    throw new Error("lane worker is absent or its workspace identity changed");
  }
  const chatActive = Boolean(row && row.archive_state === "active");
  const taskId = path.basename(file, ".meta");
  if (!supervisionTaskIdValid(taskId)) throw new Error("lane metadata filename does not identify a task");
  const messages = row ? queuedMessages(row.pending_queue_json) : null;
  const queued = messages === null ? null : messages.length;
  let completedDelivery = true;
  if (chatActive && row.agent_status === "ready" && pathPresence(supervisionSidecarPath(state, taskId))) {
    const previous = supervisionReadSidecar(state, taskId);
    completedDelivery = Boolean(previous && supervisionPollDecision(taskId, meta.playbot_thread, previous, row).retire);
  }
  if (retirable) {
    if (chatActive) {
      if (row.agent_status !== "ready" || queued !== 0) throw new Error(`lane worker is not idle with an empty queue (status ${row.agent_status}, queued ${queued ?? "unreadable"})`);
    } else if (row && queued !== 0) {
      throw new Error(`lane archived worker queue is not empty or readable (queued ${queued ?? "unreadable"})`);
    }
    const project = resolveProject(meta.playbot_project);
    const workspace = project.workspaces.find((candidate) => candidate.id === meta.playbot_workspace);
    if (!meta.landing_branch) throw new Error("lane task has no recorded landing branch");
    if (!workspace && !(landedVia !== null && laneWorkspaceAndChatAbsent(meta))) {
      throw new Error("lane workspace identity is absent; preserving supervision");
    }
    if (workspace && !workspace.roots.length) throw new Error("lane workspace has no recorded roots");
    if (landedVia !== null) {
      console.log(laneTaskLandedVia(project, meta, landedVia));
      return;
    }
    const missingRoot = workspace.roots.some((root) => !root.path || !pathPresence(canonicalPath(root.path)));
    if (workspace.archiveState !== "active" || !completedDelivery || missingRoot) {
      laneTaskLandedFromProject(project, workspace, meta.landing_branch, explicitLaneMode("lane-task-retirable", meta.mode));
      return;
    }
    const coverage = workspaceRootCoverage(project, workspace);
    if (!coverage.complete) throw new Error("lane workspace root coverage is incomplete");
    for (const root of workspace.roots) {
      const reading = inspectWorkspaceRoot(project, root, meta.landing_branch);
      // Ignored files are retained with the workspace; every other blocker
      // prevents declaring the task landed and retiring its supervision.
      const blockers = reading.blockers.filter((blocker) => blocker.code !== "ignored-files");
      if (blockers.length) throw new Error(`lane workspace is not safely landed: ${blockers.map((blocker) => blocker.message).join("; ")}`);
    }
    return;
  }
  const workerState = row.agent_status === "working" ? "working" : row.agent_status === "pending_input" ? "parked" : row.agent_status === "error" ? "failed" : "unknown";
  const completion = row.agent_status === "ready" && !completedDelivery ? " completion=unconfirmed" : "";
  console.log(`${workerState} ${row.agent_status} queued=${queued ?? "unreadable"}${completion}`);
}

// Teardown's force path is the sole caller allowed to retire its own live lane
// record. The record remains in place until Playbot deletion and audit finish.
function laneDiscardLandingOptions(project, clone, data) {
  const registryFile = path.join(data, "projects.md");
  if (!fs.existsSync(registryFile)) return {};
  const cloneTop = canonicalPath(String(freshnessGit(clone, ["rev-parse", "--show-toplevel"])).trim());
  const names = [...new Set(fs.readFileSync(registryFile, "utf8").split("\n")
    .map((line) => line.match(/^- ([A-Za-z0-9][A-Za-z0-9._-]*)\s/)?.[1]).filter(Boolean))];
  const script = path.join(path.dirname(supervisionSelfScript()), "fm-project-mode.sh");
  const env = { ...process.env, FM_HOME: controllerRoot() };
  delete env.FM_DATA_OVERRIDE;
  delete env.FM_ROOT_OVERRIDE;
  const matching = names.filter((name) => {
    const result = spawnSync("bash", [script, "--path", name], { env, encoding: "utf8", timeout: 20_000 });
    return !result.error && result.status === 0 && canonicalPath(String(result.stdout).trim()) === cloneTop;
  });
  if (matching.length > 1) throw new Error(`lane discard clone is named by multiple registry projects: ${matching.join(", ")}`);
  return matching.length === 1 ? registryLandingOptions(project, matching[0]) : {};
}

async function laneTaskDiscard(file, state, data, authorizationWords, preflight = false) {
  if (!authorizationWords?.trim()) throw new Error("lane discard requires the captain's verbatim authorization");
  if (canonicalPath(path.dirname(file)) !== canonicalPath(state)) throw new Error("lane metadata is outside the named state directory");
  const meta = laneMeta(file);
  const taskId = path.basename(file, ".meta");
  if (!supervisionTaskIdValid(taskId) || meta.kind !== "lane" || !meta.spawn_gen || !meta.playbot_project || !meta.playbot_workspace || !meta.playbot_thread || !meta.landing_branch) {
    throw new Error("lane discard identity is incomplete");
  }
  process.env.PLAYBOT_DESKTOP_DIR = supervisionPath(meta.playbot_desktop, "lane desktop directory");
  process.env.PLAYBOT_HARNESS_HOME = supervisionPath(meta.playbot_harness_home, "lane harness directory");
  process.env.PLAYBOT_LANES_CONTROLLER_ROOT = path.dirname(canonicalPath(state));
  const project = resolveProject(meta.playbot_project);
  const workspace = resolveRetirementWorkspace(project, meta.playbot_workspace);
  if (!workspace.roots.some((root) => canonicalPath(root.path) === canonicalPath(meta.worktree)) || !project.roots.some((root) => canonicalPath(root.path) === canonicalPath(meta.project))) {
    throw new Error("lane discard workspace or project differs from recorded identity");
  }
  const row = threadRowById(meta.playbot_thread);
  if (!row || row.workspace_id !== workspace.id || row.project_id !== project.id) throw new Error("lane discard worker identity changed");
  if (preflight) {
    const threads = retirementThreadEvidence(workspace, taskId);
    const blockers = retirementThreadBlockers(threads.blockingThreads, threads.uncertainThreads);
    if (blockers.length) throw new Error(`lane discard refused: worker is actively working, parked, or unreadable: ${blockers.map((blocker) => blocker.message).join("; ")}`);
    return;
  }
  const landingOptions = laneDiscardLandingOptions(project, meta.project, data);
  const evidence = workspaceRetirementEvidence(project, workspace, meta.landing_branch, landingOptions, taskId);
  const active = evidence.blockers.find((blocker) => blocker.code === "active-threads");
  if (active) throw new Error(`lane discard refused: worker is actively working or parked: ${active.message}`);
  const laneDiscardCodes = new Set(["untracked-files", "ignored-files", "unlanded-commits"]);
  const allow = [...new Set(evidence.blockers.filter((blocker) => laneDiscardCodes.has(blocker.code)).map((blocker) => blocker.code))];
  const commits = evidence.discard.unlandedCommits.map((commit) => commit.toLowerCase());
  const discard = { authorization: authorizationWords, allow, commits };
  const plan = discardPlan(evidence, discard);
  if (!plan.permitted) throw new Error(`lane discard refused by workspace safety evidence: ${plan.uncovered.map((blocker) => `${blocker.code}: ${blocker.message}`).join("; ")}`);
  const auditDir = path.join(data, taskId);
  if (fs.lstatSync(auditDir, { throwIfNoEntry: false })?.isSymbolicLink()) throw new Error("lane audit directory is a symlink");
  fs.mkdirSync(auditDir, { recursive: true, mode: 0o700 });
  const auditFile = path.join(auditDir, "discard-retirement.json");
  if (fs.existsSync(auditFile) || fs.lstatSync(auditFile, { throwIfNoEntry: false })) throw new Error("lane discard audit already exists; inspect the prior attempt before retrying");
  const audit = {
    taskId, workspaceId: workspace.id, authorization: authorizationWords,
    landingBranch: meta.landing_branch,
    roots: evidence.roots.map((root) => ({ path: root.path, branch: root.branch, head: root.head, unlandedCommits: root.commitsAhead ?? [] })),
    blockerCodes: evidence.blockers.map((blocker) => blocker.code), discardedCommits: commits,
    status: "pending", observedAt: nowIso(),
  };
  fs.writeFileSync(auditFile, `${JSON.stringify(audit, null, 2)}\n`, { flag: "wx", mode: 0o600 });
  const result = await retireWorkspace(project, workspace, meta.landing_branch, landingOptions, discard, taskId);
  if (!result.deleted || !result.postActionComplete || !result.audit?.appended) throw new Error(`lane workspace retirement incomplete; inspect ${auditFile} and ${result.audit?.path ?? "Playbot audit"}`);
  fs.writeFileSync(auditFile, `${JSON.stringify({ ...audit, status: "retired", retiredAt: nowIso(), playbotAudit: result.audit.path }, null, 2)}\n`, { mode: 0o600 });
  console.log(`workspace ${workspace.id} retired; audit ${auditFile}`);
}

// Arm one worker's watcher poll and report exactly what happened. Never throws
// into the caller's dispatch: the send has already reached Playbot by the time
// this runs, so a failure here is reported loudly in the result rather than
// turning a completed dispatch into an error.
async function armSupervisionPoll({ requestedTaskId, worker, baseline = null, delivery = null }) {
  const taskId = requestedTaskId ?? worker.workspace_id;
  const taskIdSource = requestedTaskId ? "argument" : "workspace-id";
  const report = {
    mode: "poll",
    tools: SUPERVISION_TOOLS,
    taskId,
    taskIdSource,
    thread: worker.thread_id,
    check: supervisionTaskIdValid(taskId) ? `state/${taskId}.check.sh` : null,
    armed: false,
  };
  try {
    if (!supervisionTaskIdValid(taskId)) {
      supervisionRefuse(`'${taskId}' cannot key a watcher poll; pass taskId as a firstmate task id of up to 64 characters from A-Z, a-z, 0-9, dot, dash, and underscore, not starting with a dot`);
    }
    if (!/^[A-Za-z0-9._-]{1,200}$/.test(String(worker.thread_id))) {
      supervisionRefuse(`Playbot thread id '${worker.thread_id}' is not a shape this generated check can carry`);
    }
    const state = supervisionStateDir();
    const script = supervisionSelfScript();
    const register = path.join(path.dirname(script), "fm-check-register.sh");
    const lockHelper = path.join(path.dirname(script), "fm-check-publish-lock.sh");
    const identityHelper = path.join(path.dirname(script), "fm-pr-lib.sh");
    if (!fs.existsSync(register) || !fs.existsSync(lockHelper) || !fs.existsSync(identityHelper)) {
      supervisionRefuse(`the watcher's registration, publication-lock, or task-identity helper is missing beside ${script}, so no poll was armed`);
    }
    const generation = crypto.randomBytes(16).toString("hex");
    const desired = supervisionCheckScript({
      taskId,
      threadId: worker.thread_id,
      generation,
      nodeBin: supervisionPath(process.execPath, "the Node runtime"),
      scriptPath: supervisionPath(script, "this server's script"),
      desktop: supervisionPath(desktopDir(), "the Playbot desktop directory"),
      state: supervisionPath(state, "the controller's state directory"),
    });
    const identityEnv = {
      ...process.env,
      FM_HOME: controllerRoot(),
      FM_STATE_OVERRIDE: state,
      FM_DATA_OVERRIDE: process.env.FM_DATA_OVERRIDE || path.join(controllerRoot(), "data"),
    };
    let expectedSpawnGen = null;
    if (requestedTaskId) {
      const captured = spawnSync("bash", [
        "-c",
        '. "$1"; declare -F fm_task_spawn_gen_capture >/dev/null || exit 2; fm_task_spawn_gen_capture "$2" "$3"',
        "fm-playbot-task-incarnation",
        identityHelper,
        state,
        taskId,
      ], { env: identityEnv, encoding: "utf8", timeout: 5_000, windowsHide: true });
      if (captured.error || captured.signal || captured.status !== 0 || /[\r\n]/.test(captured.stdout ?? "") || !captured.stdout) {
        supervisionRefuse(`firstmate task '${taskId}' incarnation could not be captured, so no task-keyed watcher poll was armed`);
      }
      expectedSpawnGen = captured.stdout;
    }
    const bound = await supervisionWithCheckLock(state, taskId, () => {
      if (requestedTaskId) {
        const identity = spawnSync("bash", [
          "-c",
          '. "$1"; declare -F fm_task_identity_retired >/dev/null || exit 2; fm_task_identity_retired "$2" "$3" "$4"',
          "fm-playbot-task-identity",
          identityHelper,
          state,
          taskId,
          expectedSpawnGen,
        ], { env: identityEnv, encoding: "utf8", timeout: 5_000, windowsHide: true });
        if (identity.error || identity.signal || identity.status === null || identity.status > 1) {
          supervisionRefuse(`firstmate task '${taskId}' identity could not be validated, so no task-keyed watcher poll was armed`);
        }
        if (identity.status === 0) {
          supervisionRefuse(`firstmate task '${taskId}' is retired or unavailable, so no task-keyed watcher poll was armed`);
        }
      }
      const target = path.join(state, `${taskId}.check.sh`);
      let previous = null;
      let existed = false;
      let stat = null;
      try {
        stat = fs.lstatSync(target);
      } catch {
        stat = null;
      }
      if (stat) {
        if (!stat.isFile() || stat.isSymbolicLink()) {
          supervisionRefuse(`state/${taskId}.check.sh exists and is not a regular file, so it was left untouched`);
        }
        const text = fs.readFileSync(target, "utf8");
        if (!supervisionCheckIsOurs(text)) {
          supervisionRefuse(`state/${taskId}.check.sh already holds a check this server did not generate, so it was left untouched; dispatch with a different taskId or retire that check first`);
        }
        existed = true;
        previous = text;
        report.rearmed = true;
      }
      const previousSidecar = existed ? supervisionReadSidecarText(state, taskId) : null;
      if (previous !== desired) supervisionWriteCheck(state, taskId, desired);
      const observation = supervisionArmingObservation(baseline ?? supervisionArmingBaseline(worker), delivery, generation);
      const registration = supervisionBind({ state, taskId, register, observation });
      if (!registration.ok) {
        const restored = supervisionRestore({ state, taskId, register, existed, previousCheck: previous, previousSidecar });
        supervisionRefuse(restored.ok ? registration.detail : `${registration.detail}; ${restored.detail}`);
      }
      return registration;
    });
    report.armed = true;
    report.registration = bound.detail;
    report.firesOn = "the worker parking on a card, and the change into stopping without one or becoming unreadable";
    report.silentWhile = "working, and after it has reported a worker that finished";
    report.retiresOn = "after proven delivery, reporting a worker that stopped or became unreadable, which removes the check, its trust binding, and its observed-state record; failed, recalled, or unconfirmed delivery stays armed";
    report.note = taskIdSource === "workspace-id"
      ? "No taskId was given, so the poll is keyed on the workspace id and firstmate's task teardown will not retire it; retire it by hand when the work lands."
      : "Firstmate's task teardown retires this poll with the task.";
    return report;
  } catch (error) {
    report.armed = false;
    report.problem = error instanceof Error ? error.message : String(error);
    return report;
  }
}

function supervisionArmWarning(report) {
  return `SUPERVISION NOT ARMED: this worker was dispatched and nothing is polling it. ${report.problem} Arm a poll before relying on a wake, or supervise it by hand with ${SUPERVISION_TOOLS.join(", ")}.`;
}

// --- The armed poll itself ---------------------------------------------------
//
// Runs as the watcher's per-task check, once per check interval, from the
// generated script above. It reads persisted Playbot state only: it contacts
// Playbot not at all, resumes nothing, and starts no turn, which is what keeps a
// per-task poll cheap enough for the watcher to run unattended.
//
// A persisted pending_input is a CANDIDATE, never proof: Playbot's own
// restorePersistedAgentStatus collapses working into pending_input for a merely
// database-hydrated chat, so the wake line says so and names get_thread_card as
// the confirming read, exactly as list_parked_threads does.

function supervisionOneLine(text, max = 400) {
  const value = String(text ?? "").replace(/\s+/g, " ").trim();
  return value.length <= max ? value : `${value.slice(0, max - 12)} [truncated]`;
}

function supervisionHeldClause(queued) {
  if (queued === null) return ", held messages unreadable";
  if (queued > 0) return `, ${queued} held message${queued === 1 ? "" : "s"}`;
  return "";
}

function supervisionRolloutAcceptanceMs(row, messageKey, acceptanceMs) {
  if (typeof row?.session_id !== "string" || !row.session_id || !messageKey || !Number.isFinite(acceptanceMs)) return null;
  let session;
  try {
    session = codexSession(row.session_id);
  } catch {
    return null;
  }
  if (!session?.rollout_path || !fs.existsSync(session.rollout_path)) return null;
  const inspect = (bytes) => {
    if (bytes.length === 0) return null;
    let record;
    try {
      record = JSON.parse(bytes.toString("utf8").replace(/\r$/, ""));
    } catch {
      return null;
    }
    const timestampMs = supervisionTimestampMs(record.timestamp);
    if (timestampMs !== null && timestampMs < acceptanceMs) return { stop: true, acceptanceMs: null };
    const payload = record.type === "event_msg" ? record.payload : null;
    if (payload?.type !== "user_message" || timestampMs === null) return null;
    return supervisionMessageKey(payload.client_id) === messageKey
      ? { stop: true, acceptanceMs: timestampMs }
      : null;
  };
  let fd;
  try {
    fd = fs.openSync(session.rollout_path, "r");
    let position = fs.fstatSync(fd).size;
    let carry = Buffer.alloc(0);
    const chunk = Buffer.alloc(64 * 1024);
    while (position > 0) {
      const length = Math.min(chunk.length, position);
      position -= length;
      fs.readSync(fd, chunk, 0, length, position);
      const data = carry.length > 0
        ? Buffer.concat([chunk.subarray(0, length), carry])
        : chunk.subarray(0, length);
      let lineEnd = data.length;
      let newline;
      while ((newline = data.lastIndexOf(0x0a, lineEnd - 1)) >= 0) {
        const result = inspect(data.subarray(newline + 1, lineEnd));
        if (result?.stop) return result.acceptanceMs;
        lineEnd = newline;
      }
      carry = Buffer.from(data.subarray(0, lineEnd));
    }
    return inspect(carry)?.acceptanceMs ?? null;
  } catch {
    return null;
  } finally {
    if (fd !== undefined) fs.closeSync(fd);
  }
}

// A finished worker is news exactly once, so a stop is reported on the CHANGE
// into it and the poll then retires itself. A worker that is still parked is a
// standing condition rather than a transition and keeps firing every interval,
// because it genuinely still needs its supervisor.
//
// The change is decided against status and updated_at beyond the task-specific
// activity boundary. That keeps a prior turn's completion out of this task while
// retaining a ready-to-working-to-ready completion the poll never sampled.
//
// Retirement is irreversible - there is no re-arm tool - so it may only ever
// happen once the worker has actually RECEIVED its task. A dispatch onto a busy
// chat is held in Playbot's queue, and that worker's earlier turn can end before
// the queue drains, so an idle worker with a held message has not stopped: its
// task has not started, and the poll stays armed. A queue that cannot be read
// counts the same way, because unreadable is not proof of delivery, and keeping
// a poll armed costs one wake while dropping one costs the supervision entirely.
//
// Every branch that can print fires on a DIFFERENCE from the last observation
// and never on a condition merely still being true, so an undrained queue is
// reported when it appears and then stays quiet. The single exception is
// pending_input, which keeps firing every interval on purpose: a parked card is
// resolved by the supervisor answering it, so that repeated wake is actionable
// where a queue firstmate has already seen is not.
// A lane idle while its own test-farm request is open is waiting by design, so
// the poll stays quiet and never retires until that request finishes.
// bin/fm-farm-results.py owns the open-request list; like the watcher's stale
// triage, a list older than FM_FARM_OPEN_MAX_AGE seconds (default 300) proves
// nothing, so a farm or sweep that stops answering returns the ordinary wakes.
function supervisionFarmRequestOpen(state, taskId) {
  const file = path.join(state, ".farm-open-requests");
  try {
    const stat = fs.lstatSync(file);
    if (!stat.isFile()) return false;
    const raw = process.env.FM_FARM_OPEN_MAX_AGE ?? "";
    const maxAge = /^[0-9]+$/.test(raw) ? Number(raw) : 300;
    const age = (Date.now() - stat.mtimeMs) / 1000;
    if (age < -5 || age > maxAge) return false;
    return fs.readFileSync(file, "utf8").split("\n").slice(1).some((line) => line.split(" ")[0] === taskId);
  } catch {
    return false;
  }
}

function supervisionPollDecision(taskId, threadId, previous, row = threadRowById(threadId), farmRequestOpen = false) {
  const messages = row ? queuedMessages(row.pending_queue_json) : [];
  const queued = messages === null ? null : messages.length;
  const taskQueued = Array.isArray(messages)
    && previous?.messageKey
    && messages.some((message) => supervisionMessageKey(message?.id) === previous.messageKey);
  const status = row ? supervisionField(row.agent_status ?? "unknown") : SUPERVISION_ABSENT;
  const updatedAt = row ? supervisionField(row.updated_at) : "";
  const updatedAtMs = supervisionTimestampMs(updatedAt);
  const priorDelivery = supervisionDeliveryState(previous?.deliveryState);
  const previousAcceptanceMs = Number.isFinite(previous?.acceptanceMs) ? previous.acceptanceMs : null;
  const taskBoundToThread = previous?.messageKey
    && previous?.threadKey === supervisionThreadKey(row?.thread_id);
  const deliveryCanAdvance = ["queued", "sending", "recall-pending"].includes(priorDelivery) && Boolean(taskBoundToThread);
  const rolloutAcceptanceMs = deliveryCanAdvance
    ? supervisionRolloutAcceptanceMs(row, previous.messageKey, previousAcceptanceMs)
    : null;
  const taskAccepted = rolloutAcceptanceMs !== null;
  const acceptanceMs = rolloutAcceptanceMs === null
    ? previousAcceptanceMs
    : Math.max(previousAcceptanceMs ?? rolloutAcceptanceMs, rolloutAcceptanceMs);
  const afterAcceptance = acceptanceMs !== null && updatedAtMs > acceptanceMs;
  const deliveryState = deliveryCanAdvance && taskAccepted
    ? "delivered"
    : priorDelivery;
  const delivered = deliveryState === "delivered";
  const observed = {
    status,
    updatedAt,
    deliveryState,
    messageKey: previous?.messageKey ?? null,
    acceptanceMs,
    threadKey: previous?.threadKey ?? null,
    generation: previous?.generation ?? null,
  };
  if (status === "working") return { ...observed, line: null, retire: false, remember: true };
  const held = supervisionHeldClause(queued);
  if (status === "pending_input") {
    return {
      ...observed,
      line: `playbot lane ${taskId}: worker ${threadId} may be parked on a card${held}; confirm with get_thread_card before answering anything`,
      retire: false,
      remember: true,
    };
  }
  if (farmRequestOpen) return { ...observed, line: null, retire: false, remember: false };
  const changed = !supervisionSameObservation(previous, observed);
  if (!changed && !(delivered && row && afterAcceptance)) {
    return { ...observed, line: null, retire: false, remember: false };
  }
  if (!delivered) {
    let unreadable;
    let delivery;
    if (!row) {
      unreadable = `worker chat ${threadId} is no longer readable in Playbot state while task delivery is ${priorDelivery}`;
      delivery = "the worker may not have seen the task";
    } else if (queued === null) {
      unreadable = `worker ${threadId} is idle (status ${status}) with its task queue unreadable${held}`;
      delivery = "the worker may not have seen the task";
    } else if (taskQueued) {
      unreadable = `worker ${threadId} is idle (status ${status}) with its dispatched task still queued${held}`;
      delivery = "the worker has not seen it and has not started";
    } else if (queued > 0) {
      unreadable = `worker ${threadId} is idle (status ${status}) with other messages still queued${held} while task delivery remains ${priorDelivery}`;
      delivery = "the worker may not have seen the task";
    } else {
      unreadable = `worker ${threadId} is idle (status ${status}) while task delivery remains ${priorDelivery}`;
      delivery = priorDelivery === "failed"
        ? "Playbot reported that the task was not sent"
        : ["recall-pending", "recalled"].includes(priorDelivery)
          ? "the task was recalled or its recall is still being resolved"
          : "the worker may not have seen the task";
    }
    return {
      ...observed,
      line: `playbot lane ${taskId}: ${unreadable}, so ${delivery}; this poll stays armed, and list_queued_messages reads the queue`,
      retire: false,
      remember: true,
    };
  }
  if (row && acceptanceMs !== null && !afterAcceptance) {
    return { ...observed, line: null, retire: false, remember: true };
  }
  const stopped = row
    ? `playbot lane ${taskId}: worker ${threadId} stopped without a card (status ${status})${held}`
    : `playbot lane ${taskId}: worker chat ${threadId} is no longer readable in Playbot state (archived or removed)`;
  return { ...observed, line: stopped, retire: true, remember: false };
}

function supervisionPollArgs(argv) {
  const values = { task: null, thread: null, state: null, generation: null };
  for (let index = 0; index < argv.length; index += 1) {
    const flag = argv[index];
    if (flag !== "--task" && flag !== "--thread" && flag !== "--state" && flag !== "--generation") throw new Error(`unrecognized argument: ${flag}`);
    const value = argv[index + 1];
    if (value === undefined) throw new Error(`${flag} requires a value`);
    values[flag.slice(2)] = value;
    index += 1;
  }
  if (!values.task || !values.thread || !values.state) {
    throw new Error("--task, --thread and --state are all required; re-arm this poll through dispatch");
  }
  if (!supervisionTaskIdValid(values.task)) throw new Error(`'${values.task}' cannot key a watcher poll`);
  if (values.generation !== null && !/^[a-f0-9]{32}$/.test(values.generation)) throw new Error("--generation is not a valid poll generation");
  return values;
}

// The watcher discards this poll's stderr and exit code and wakes on stdout
// alone, so every failure is reported as the single stdout line too. A poll that
// crashed silently would read as "nothing to report", which is the exact silence
// this whole surface exists to remove.
async function supervisionPoll(argv) {
  let taskId = null;
  try {
    const { task, thread, state, generation } = supervisionPollArgs(argv);
    taskId = task;
    const result = await supervisionWithCheckLock(state, task, () => {
      const previous = supervisionReadSidecar(state, task);
      if (!previous) {
        return { line: `playbot lane ${task}: supervision poll failed: its observed-state record is unreadable, so this check remains armed` };
      }
      if ((previous.generation ?? null) !== generation) return { line: null };
      try {
        try {
          const meta = laneMeta(path.join(state, `${task}.meta`));
          if (meta.kind === "lane") {
            if (!meta.worktree || meta.playbot_thread !== thread) throw new Error("lane output identity differs from the armed worker");
            laneWorkspaceBridge("collect", state, task, meta.worktree);
          }
        } catch (error) {
          return { line: `playbot lane ${task}: workspace output collection failed: ${supervisionErrorDetail(error)}; this poll stays armed` };
        }
        const decision = supervisionPollDecision(task, thread, previous, undefined, supervisionFarmRequestOpen(state, task));
        let line = decision.line;
        if (decision.retire) {
          const retirement = supervisionRetire(state, task);
          if (!retirement.checkRemoved) {
            line = `${line}; retirement failed and this check is still armed: ${retirement.problems.join("; ")}`;
          } else {
            line = `${line}; this poll has retired itself`;
            if (retirement.problems.length > 0) {
              line = `${line}; the executable check was removed, but cleanup left orphaned artifacts: ${retirement.problems.join("; ")}`;
            }
          }
        } else if (decision.remember && !supervisionSameObservation(previous, decision)) {
          try {
            supervisionWriteSidecar(state, task, decision);
          } catch (error) {
            const detail = supervisionErrorDetail(error);
            line = line
              ? `${line}; the poll could not record this observation: ${detail}`
              : `playbot lane ${task}: worker ${thread} is working, but the poll could not record that observation, so it cannot tell a finished worker from a still-running one: ${detail}`;
          }
        }
        return { line };
      } catch (error) {
        const detail = supervisionErrorDetail(error);
        let line = `playbot lane ${task}: worker ${thread} is unreadable because the supervision poll failed: ${detail}`;
        if (previous.deliveryState === "delivered") {
          const retirement = supervisionRetire(state, task);
          if (!retirement.checkRemoved) {
            line = `${line}; the task was delivered, but retirement failed and this check is still armed: ${retirement.problems.join("; ")}`;
          } else {
            line = `${line}; the task was delivered, so this poll has retired itself`;
            if (retirement.problems.length > 0) {
              line = `${line}; the executable check was removed, but cleanup left orphaned artifacts: ${retirement.problems.join("; ")}`;
            }
          }
        } else {
          const observed = { status: "poll-unreadable", updatedAt: "", deliveryState: previous.deliveryState, messageKey: previous.messageKey ?? null, acceptanceMs: previous.acceptanceMs ?? null, threadKey: previous.threadKey ?? null, generation };
          if (supervisionSameObservation(previous, observed)) return { line: null };
          line = `${line}; task delivery or its queue is unconfirmed, so this poll stays armed`;
          try {
            supervisionWriteSidecar(state, task, observed);
          } catch (writeError) {
            line = `${line}; the poll could not record this observation: ${supervisionErrorDetail(writeError)}`;
          }
        }
        return { line };
      }
    });
    if (result.line) console.log(supervisionOneLine(result.line));
  } catch (error) {
    const detail = error instanceof Error ? error.message : String(error);
    console.log(supervisionOneLine(`playbot lane ${taskId ?? "unknown"}: supervision poll failed: ${detail}`));
  }
}

function bounded(text, max = 4_000) {
  const value = String(text ?? "").trim();
  return value.length <= max ? value : `${value.slice(0, max)}\n[truncated]`;
}

// A persisted route is read back on every hook run and returned verbatim by
// list_lanes, so one writer owns the whole last-notification record: every field
// describing a notification is set or removed together here, and no field from
// an earlier one survives to contradict the wake beside it.
function recordNotified(route, worker, eventId, deliveryState, error = null) {
  return updateRouteFile(routePath(route.id), false, (current) => {
    if (current.active !== true) return null;
    current.lastNotifiedTurnId = eventId;
    current.lastNotifiedAt = nowIso();
    current.lastNotifiedDelivery = deliveryState;
    if (error) current.lastNotifiedError = error;
    else delete current.lastNotifiedError;
    current.updatedAt = nowIso();
    current.worker = publicThread(worker);
    return current;
  });
}

async function processStop(payload) {
  const sessionId = payload.session_id ?? payload.sessionId;
  if (!sessionId) return { matched: 0, notified: 0 };
  const worker = rowForSession(sessionId);
  if (!worker) return { matched: 0, notified: 0 };
  const matches = loadRoutes().filter((route) => route.active && route.worker?.id === worker.thread_id);
  let notified = 0;
  // A routed worker must stay wakeable wherever its chat lives, exactly as
  // rowForSession found it, so this is the exact-id accessor rather than the
  // scoped one, and an unreadable row ends the run instead of throwing through
  // the routes still waiting to be processed.
  const currentWorker = threadRowById(worker.thread_id);
  if (!currentWorker) return { matched: matches.length, notified };
  for (const route of matches) {
    const conversation = recentConversation(currentWorker, 2);
    const completedTurnId = conversation.completion?.turnId ?? null;
    let eventId = completedTurnId;
    let eventKind = "completed turn";
    if (!eventId || route.lastNotifiedTurnId === eventId) {
      if (currentWorker.agent_status !== "pending_input") continue;
      eventId = `pending:${currentWorker.updated_at}`;
      eventKind = "input request";
    }
    if (route.lastNotifiedTurnId === eventId) continue;
    // A registered supervisor is addressed by exact id and stays wakeable
    // wherever it lives, so this is the exact-id accessor too.
    const supervisor = threadRowById(route.supervisor?.id);
    if (!supervisor || supervisor.thread_id === currentWorker.thread_id) continue;
    const message = [
      WAKE_PREFIX,
      `Lane: ${route.id}`,
      `Worker: ${currentWorker.project_name} / ${currentWorker.title} (${currentWorker.thread_id})`,
      `Worker event: ${eventKind} ${eventId}`,
      `Persisted status: ${currentWorker.agent_status ?? "unknown"}`,
      "Result:",
      bounded(conversation.finalAnswer ?? "The worker completed without a persisted final message."),
      "Read or continue the worker through the playbot_lanes MCP tools.",
    ].join("\n");
    try {
      let delivery = null;
      if (process.env.PLAYBOT_LANES_DRY_RUN === "1") {
        atomicWriteJson(path.join(stateDir(), "last-dry-run-wake.json"), {
          at: nowIso(),
          routeId: route.id,
          supervisorThreadId: supervisor.thread_id,
          workerThreadId: currentWorker.thread_id,
          turnId: eventId,
          message,
        });
      } else {
        ({ delivery } = await sendMessage(supervisor, message));
      }
      // A wake Playbot rejected must stay eligible for retry. Nothing throws on
      // a rejection, so recording the turn as notified would suppress it
      // permanently and leave no trace anywhere. A queued wake is fine: Playbot
      // delivers it when the controller's turn frees up.
      if (delivery?.state === "failed") {
        atomicWriteJson(path.join(stateDir(), "last-hook-error.json"), {
          at: nowIso(),
          routeId: route.id,
          workerThreadId: currentWorker.thread_id,
          turnId: eventId,
          delivery,
          error: `Playbot rejected the lane wake: ${delivery.reason ?? "no reason reported"}`,
        });
        continue;
      }
      // "unknown" means opposite things on the two Playbot generations, so it is
      // classified with the detection the adapter already has rather than a new
      // probe: on a pre-0.94 Playbot threads:send returns nothing, so unknown is
      // the normal, information-free result and the wake must advance; on a
      // Playbot whose send path CAN report a verdict, unknown means it returned
      // something it should not have, which is a real anomaly. Wrongly advancing
      // loses a wake silently - the worker finishes, nobody is told, and there is
      // no retry and no error - while wrongly refusing only repeats a
      // self-announcing wake. Silent loss is the worse failure, so an
      // unclassifiable unknown stays eligible for retry and is recorded.
      // The detection is resolved into a local here rather than awaited inside
      // the branch: the send has already returned, so a throw from the probe is
      // not a send failure and must not be recorded as one.
      let legacySendPath = false;
      let detectionError = null;
      if (delivery?.state === "unknown") {
        try {
          legacySendPath = await chatCreationApi() === "openThread";
        } catch (error) {
          detectionError = error instanceof Error ? error.message : String(error);
        }
      }
      if (delivery?.state === "unknown" && !legacySendPath) {
        const unconfirmed = detectionError
          ? `Playbot returned no thread snapshot for the lane wake, and the chat-creation detection that would say whether this Playbot can report a verdict at all failed: ${detectionError}`
          : "Playbot returned no thread snapshot for the lane wake, so delivery is unconfirmed on a Playbot whose send path reports a verdict";
        atomicWriteJson(path.join(stateDir(), "last-hook-error.json"), {
          at: nowIso(),
          routeId: route.id,
          workerThreadId: currentWorker.thread_id,
          turnId: eventId,
          delivery,
          error: `${unconfirmed}. Check list_queued_messages for ${supervisor.thread_id} before the next hook run resends it.`,
        });
        continue;
      }
      recordNotified(route, currentWorker, eventId, delivery?.state ?? null);
      notified += 1;
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      atomicWriteJson(path.join(stateDir(), "last-hook-error.json"), {
        at: nowIso(),
        routeId: route.id,
        workerThreadId: currentWorker.thread_id,
        turnId: eventId,
        sendReachedPlaybot: sendReachedPlaybot(error),
        error: reason,
      });
      // A send Playbot accepted counts as notified even when its verdict could
      // not be read, on the same rule that makes a queued wake a success:
      // Playbot has the message. Leaving the turn unnotified would resend the
      // identical wake on the next hook run and grow the very invisible queue
      // this surface exists to expose - a change feeding the defect it was
      // written to remove. Only a send that never reached Playbot stays
      // eligible for retry.
      if (sendReachedPlaybot(error)) {
        recordNotified(route, currentWorker, eventId, "unreadable", reason);
        notified += 1;
      }
    }
  }
  return { matched: matches.length, notified };
}

function tomlString(value) {
  return JSON.stringify(String(value));
}

function replaceTomlSection(source, sectionPrefix, replacement) {
  const lines = source.replace(/\r\n/g, "\n").split("\n");
  const output = [];
  let skipping = false;
  for (const line of lines) {
    const match = line.match(/^\s*\[([^\]]+)\]\s*$/);
    if (match) {
      skipping = match[1] === sectionPrefix || match[1].startsWith(`${sectionPrefix}.`);
      if (skipping) continue;
    }
    if (!skipping) output.push(line);
  }
  return `${output.join("\n").trimEnd()}\n\n${replacement.trim()}\n`;
}

function mergeHook(hooks, event, entry, marker) {
  hooks[event] ??= [];
  const exists = hooks[event].some((group) => (group.hooks ?? []).some((hook) => typeof hook.command === "string" && hook.command.includes(marker)));
  if (!exists) hooks[event].push(entry);
}

// A Homebrew upgrade deletes the versioned Cellar directory that
// process.execPath names, which left Playbot launching a missing node.
// Prefer the prefix's stable bin/node link when it resolves to this runtime.
function stableNodePath(execPath) {
  const match = /^(.*)\/Cellar\/node\/[^/]+\/bin\/node$/.exec(execPath);
  if (!match) return execPath;
  const stable = path.join(match[1], "bin", "node");
  try {
    if (fs.realpathSync(stable) === fs.realpathSync(execPath)) return stable;
  } catch {
    // Fall back to the exact runtime when the stable link is absent.
  }
  return execPath;
}

async function install() {
  ensurePrivateDirs();
  const script = path.resolve(process.argv[1]);
  const node = stableNodePath(process.execPath);
  const configPath = path.join(harnessDir(), "config.toml");
  const hooksPath = path.join(harnessDir(), "hooks.json");
  fs.mkdirSync(path.dirname(configPath), { recursive: true });
  const block = [
    `[mcp_servers.${SERVER_NAME}]`,
    `command = ${tomlString(node)}`,
    `args = [${tomlString("--no-warnings")}, ${tomlString(script)}, ${tomlString("serve")}]`,
    "startup_timeout_sec = 30",
    "enabled = true",
    "",
    `[mcp_servers.${SERVER_NAME}.env]`,
    `PLAYBOT_LANES_CONTROLLER_ROOT = ${tomlString(controllerRoot())}`,
    `PLAYBOT_LANES_STATE_DIR = ${tomlString(stateDir())}`,
    `PLAYBOT_LANES_SCHEMA_VERSION = ${tomlString(MCP_SCHEMA_VERSION)}`,
  ].join("\n");
  const config = fs.existsSync(configPath) ? fs.readFileSync(configPath, "utf8") : "";
  fs.writeFileSync(configPath, replaceTomlSection(config, `mcp_servers.${SERVER_NAME}`, block), "utf8");

  const hooks = readJson(hooksPath, { hooks: {} });
  hooks.hooks ??= {};
  const commandBase = `${JSON.stringify(node)} --no-warnings ${JSON.stringify(script)}`;
  mergeHook(hooks.hooks, "PreToolUse", {
    matcher: ".*",
    hooks: [{ type: "command", command: `${commandBase} hook-pretool`, timeout: 10 }],
  }, "fm-playbot-lanes.mjs\" hook-pretool");
  mergeHook(hooks.hooks, "Stop", {
    hooks: [{ type: "command", command: `${commandBase} hook-stop`, timeout: 20 }],
  }, "fm-playbot-lanes.mjs\" hook-stop");
  atomicWriteJson(hooksPath, hooks);
  let reload = "not attempted";
  let schemaVersion = null;
  let reloadSucceeded = false;
  // Playbot 0.163 keeps MCP definitions in its own store and regenerates
  // config.toml from it, so the file alone no longer changes the definition.
  try {
    await mcpServersInvoke("upsert", {
      name: SERVER_NAME,
      transport: "stdio",
      enabled: true,
      command: node,
      args: ["--no-warnings", script, "serve"],
      env: {
        PLAYBOT_LANES_CONTROLLER_ROOT: controllerRoot(),
        PLAYBOT_LANES_STATE_DIR: stateDir(),
        PLAYBOT_LANES_SCHEMA_VERSION: MCP_SCHEMA_VERSION,
      },
      envVars: [],
      headers: {},
      envHeaders: {},
    });
  } catch {
    // Builds without mcpServers:upsert read the config.toml written above.
  }
  try {
    const servers = await mcpServersInvoke("reload", undefined);
    reload = Array.isArray(servers) ? `reloaded ${servers.length} MCP server record(s)` : "reload requested";
    schemaVersion = MCP_SCHEMA_VERSION;
    reloadSucceeded = true;
  } catch (error) {
    reload = `reload deferred: ${error instanceof Error ? error.message : String(error)}`;
  }
  const installation = {
    version: 2,
    installedAt: nowIso(),
    script,
    node,
    controllerRoot: controllerRoot(),
    configPath,
    hooksPath,
    schemaVersion,
    buildIdentity: serverBuildIdentity(),
    reloadSucceeded,
  };
  atomicWriteJson(path.join(stateDir(), "installation.json"), installation);
  return { installed: true, configPath, hooksPath, stateDir: stateDir(), reload, reloadSucceeded, buildIdentity: installation.buildIdentity };
}

function installedHookStatus() {
  const hooksPath = path.join(harnessDir(), "hooks.json");
  const hooks = readJson(hooksPath, { hooks: {} });
  const commands = Object.values(hooks.hooks ?? {})
    .flatMap((groups) => Array.isArray(groups) ? groups : [])
    .flatMap((group) => Array.isArray(group.hooks) ? group.hooks : [])
    .map((hook) => typeof hook.command === "string" ? hook.command : "");
  const preToolUse = commands.filter((command) => command.includes("fm-playbot-lanes.mjs") && command.includes("hook-pretool")).length;
  const stop = commands.filter((command) => command.includes("fm-playbot-lanes.mjs") && command.includes("hook-stop")).length;
  return {
    path: hooksPath,
    preToolUse,
    stop,
    ready: preToolUse === 1 && stop === 1,
  };
}

function toolDefinitions() {
  const object = (properties = {}, required = []) => ({ type: "object", properties, required, additionalProperties: false });
  const string = (description) => ({ type: "string", description });
  const nullableString = (description) => ({ type: ["string", "null"], description });
  const boolean = (description, defaultValue) => ({ type: "boolean", description, default: defaultValue });
  const newWorkspace = () => ({
    ...object({
      name: string("Optional workspace name on older Playbot schemas; current mode/from launches cannot carry a name and refuse this option"),
      baseBranch: string("Optional branch the workspace worktrees are taken from; each root's default target branch when omitted"),
      branch: string("Optional name for the new working branch; generated when omitted"),
    }),
    description: "Create a new workspace first and target it. Mutually exclusive with workspace.",
  });
  return [
    {
      name: "list_channels",
      description: "List Playbot's organization channels and mark channels locally bound to the explicit project. Channels themselves are organization-wide in Playbot.",
      inputSchema: object({ project: string("Exact Playbot project id") }, ["project"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "create_channel",
      description: "Create one organization channel and bind it locally to the explicit project. A failed or uncertain response must be investigated with list_channels before retrying.",
      inputSchema: object({ project: string("Exact Playbot project id"), name: string("Channel name"), agentIds: { type: "array", items: { type: "string" }, description: "Optional existing conversation agent ids" } }, ["project", "name"]),
    },
    {
      name: "list_channel_members",
      description: "List the people and agents in a project-bound channel, including exact ids for mentions and member changes.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID") }, ["project", "channel"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "add_channel_member",
      description: "Add an organization person or an existing conversation agent to a project-bound channel. Check members before retrying an uncertain call.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), type: { type: "string", enum: ["user", "agent"] }, id: string("Exact user or agent UUID") }, ["project", "channel", "type", "id"]),
    },
    {
      name: "read_channel",
      description: "Read recent channel posts or replies by sequence. Task cards appear as kind=task messages where Playbot exposes them.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), after: { type: "integer", minimum: 0 }, before: { type: "integer", minimum: 1 }, limit: { type: "integer", minimum: 1, maximum: 40 } }, ["project", "channel"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "read_channel_replies",
      description: "Read a channel post and its thread replies, oldest first.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), messageId: string("Exact message UUID"), after: { type: "integer", minimum: 0 }, limit: { type: "integer", minimum: 1, maximum: 40 } }, ["project", "channel", "messageId"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "post_channel_message",
      description: "Post a channel message or thread reply with text and HTTP links. Refuses obvious secrets and obfuscation maps. Returns confirmed or unknown delivery; inspect the channel before any retry.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), body: string("Message text"), links: { type: "array", items: { type: "string" } }, parentMessageId: string("Optional post UUID for a thread reply"), alsoInChannel: boolean("Also show a reply in the channel", false), mentions: { type: "array", items: object({ type: { type: "string", enum: ["user", "agent"] }, id: string("Participant UUID") }, ["type", "id"]) }, category: { type: "string", enum: ["status", "answer", "question"] }, clientMessageId: string("Stable idempotency id, reused only after inspecting uncertain delivery") }, ["project", "channel", "body"]),
    },
    {
      name: "arm_channel_watch",
      description: "Register a Firstmate watcher check that wakes repeatedly until new posts are acknowledged. With a Firstmate agent participant it tracks structured owner and agent mentions; without one it tracks all channel activity so an external Firstmate cannot miss unstructured requests.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), taskId: string("Unused Firstmate task id for the registered check"), ownerId: string("Owner's person UUID from list_channel_members"), firstmateAgentId: string("Optional Firstmate conversation agent UUID from list_channel_members") }, ["project", "channel", "taskId", "ownerId"]),
    },
    {
      name: "ack_channel_watch",
      description: "Acknowledge addressed channel posts through one sequence after Firstmate has read and handled them.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), taskId: string("Armed channel watch task id"), through: { type: "integer", minimum: 1 } }, ["project", "channel", "taskId", "through"]),
    },
    {
      name: "list_channel_watch",
      description: "List every unacknowledged post id, sequence, and parent message id for a registered channel watch, so replies can be opened and handled before acknowledgment.",
      inputSchema: object({ project: string("Exact Playbot project id"), channel: string("Exact channel UUID"), taskId: string("Armed channel watch task id") }, ["project", "channel", "taskId"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "get_engine_readiness",
      description: "Read-only Godot readiness for one exact workspace: app/bundled/workspace addon versions and complete byte comparison, stored/canonical project identity, existing session startup/admission evidence, and selected executable when an existing launch log proves it. Reports Playbot's own bridge reachability separately from how the engine snapshot IPC contract was classified, the engine bridge handshake for each exact project path, and whether rendered editor capture is available or merely unproven. Starts no engine session or chat; unknown evidence is unconfirmed.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Exact workspace id, path, or name") }, ["project", "workspace"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "list_projects",
      description: "List every Playbot project and workspace globally, including stable ids and root paths. Does not resume chats.",
      inputSchema: object(),
      annotations: { readOnlyHint: true },
    },
    {
      name: "list_threads",
      description: "List every active workspace and its Playbot chats for one exact project id, root path, or unique project name. Preserve each workspace's selected state as data; pass workspace only to narrow the result deliberately. Duplicate project names are rejected.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; every active workspace when omitted"), includeArchived: boolean("Include archived chats in the returned active workspaces", false) }, ["project"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "identify_current_thread",
      description: "Identify the Playbot chat calling this MCP from its PreToolUse session marker, or report an external-terminal caller. Never guesses from the visibly selected chat.",
      inputSchema: object(),
      annotations: { readOnlyHint: true },
    },
    {
      name: "create_workspace",
      description: "Create a new Playbot workspace in one project through Playbot's own IPC, optionally from a chosen base branch. On Playbot 0.94.0 and newer this launches and immediately archives one setup chat, because workspace creation is folded into chat launch, and does not change the selected workspace; on 0.93.x Playbot marks the workspace selected within its project.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), name: string("Optional workspace name on older Playbot schemas; current mode/from launches cannot carry a name and refuse this option"), baseBranch: string("Optional branch the workspace worktrees are taken from; each root's default target branch when omitted"), branch: string("Optional name for the new working branch; generated when omitted") }, ["project"]),
    },
    {
      name: "get_worktree_root",
      description: "Read Playbot's effective worktree storage directory through its own settings IPC without changing it.",
      inputSchema: object({}),
      annotations: { readOnlyHint: true },
    },
    {
      name: "canonicalize_worktree_root",
      description: "Set Playbot's worktree storage directory to the canonical spelling of its current effective directory through Playbot settings IPC. The directory must already exist; this changes no worktree contents and returns the before and after settings.",
      inputSchema: object({ confirm: { type: "boolean", const: true } }, ["confirm"]),
    },
    {
      name: "prepare_engine_workspace",
      description: "Install Playbot's missing bundled Godot addon files in one exact idle workspace through Playbot's engine IPC, then verify complete byte identity. Refuses an aliased project path, addon version drift, or other differing files.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Exact workspace id, path, or name"), confirm: { type: "boolean", const: true } }, ["project", "workspace", "confirm"]),
    },
    {
      name: "reset_engine_workspace_cache",
      description: "Reset the headless Godot instance and its import cache through Playbot's own engine control, for one registered workspace and an exact committed Git head. Use after a rebase removes or renames scripts; then run affected tests through the refreshed engine before farm certification. Refuses a noncanonical project path, incomplete addon, dirty tracked tree, branch mismatch, or changed head.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Exact workspace id, path, or name"), expectedHead: string("Full Git SHA of the committed head to refresh"), confirm: { type: "boolean", const: true } }, ["project", "workspace", "expectedHead", "confirm"]),
    },
    {
      name: "get_workspace_freshness",
      description: "Read one workspace's exact Git heads against a caller-named landing branch using current remote evidence. Reports ahead and behind counts, whether each head is a clean fast-forward of the landing tip, and every unlanded commit subject. Missing or unreadable worktrees, repositories, or branches fail closed.",
      inputSchema: object({
        project: string("Project id, root path, or unique project name"),
        workspace: string("Workspace id, root path, or unique name"),
        landingBranch: string("Explicit branch this workspace's work must land on; use refs/remotes/<remote>/<branch> to name a remote branch unambiguously"),
      }, ["project", "workspace", "landingBranch"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "list_retirable_workspaces",
      description: "Inspect active workspaces in one exact project, optionally narrowed to one exact workspace, against a caller-named landing branch using current remote branch evidence (or the main clone's local branch for a local-only registry project, which yields to origin's branch when that already contains the head), a GitHub PR merged into that branch whose final head is the workspace head, so squash-merged commits count as landed, unarchived thread states, live firstmate task records, commits and subjects ahead, bounded tracked, untracked, and ignored path samples with complete private SHA-256 inventory evidence, and orphaned roots whose Git metadata is gone. Local workspaces and any workspace with uncertain evidence are reported blocked, with which blockers an explicit discard authorization could clear.",
      inputSchema: object({
        project: string("Project id, root path, or unique project name"),
        workspace: string("Optional exact active workspace id, path, or unique name to inspect"),
        landingBranch: string("Explicit branch these workspaces must already be landed on; use refs/remotes/<remote>/<branch> to name a remote branch unambiguously"),
        registryProject: string("Optional exact firstmate registry project name; when its registered posture is local-only, the main clone's local landing branch is the landing evidence"),
      }, ["project", "landingBranch"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "retire_workspace",
      description: "Delete one exact non-Local Playbot workspace only after immediately re-running the complete landing, thread, task-record, and Git safety inspection. Requires confirm=true, invokes workspace:delete with preserveWorktrees=false, removes an inventoried orphaned directory Playbot cannot, verifies every database, directory, and Git-worktree removal, deactivates matching lane routes, and appends a private audit record. An explicit discardLocalChanges authorization may clear only the local-change blockers it names.",
      inputSchema: object({
        project: string("Project id, root path, or unique project name"),
        workspace: string("Exact active workspace id from list_retirable_workspaces"),
        landingBranch: string("Explicit branch this workspace must already be landed on; use the same value just inspected"),
        registryProject: string("Optional exact firstmate registry project name; use the same value just inspected"),
        discardLocalChanges: {
          type: "object",
          description: "Optional captain authorization to discard this one workspace's local changes, recorded verbatim with every discarded path in the audit. Active or uncertain chats, the Local workspace, live firstmate task records, and unreadable evidence are never discardable.",
          properties: {
            authorization: string("The captain's authorizing words, recorded verbatim in the audit"),
            allow: {
              type: "array",
              description: "Blocker codes to discard",
              items: { type: "string", enum: [...DISCARDABLE_LOCAL_CHANGE_CODES] },
            },
            commits: {
              type: "array",
              description: "Every exact commit id the retirement would drop, including other missing registrations' commits a prune would drop; required exactly when allow includes unlanded-commits or prune-would-drop-unlanded-head",
              items: { type: "string" },
            },
          },
          required: ["authorization", "allow"],
          additionalProperties: false,
        },
        confirm: { type: "boolean", const: true },
      }, ["project", "workspace", "landingBranch", "confirm"]),
      annotations: { destructiveHint: true },
    },
    {
      name: "create_chat",
      description: "Create an empty Playbot chat in one project workspace without focusing it or starting an agent turn. Can create the workspace first via newWorkspace. Optional model and reasoningEffort select one catalog-validated profile for both linked planning and execution modes; model alone uses that model's catalog default effort, reasoningEffort requires model, and omitting or nulling both preserves Playbot's default. The returned thread reports the model and effort read back from Playbot state, never the requested values by assumption, and when that read-back differs from the requested profile the call refuses, naming the created chat so it can be archived or used deliberately. Legacy threads:openThread Playbots explicitly refuse profile selection.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name"), newWorkspace: newWorkspace(), title: string("Chat title"), approvalMode: { type: "string", enum: ["default", "auto-review", "full-access"] }, planMode: boolean("Create in Plan mode", false), model: nullableString("Optional model slug from Playbot's model catalog; null is treated as omitted"), reasoningEffort: nullableString("Optional reasoning level supported by model; requires model, null uses the model's catalog default") }, ["project", "title"]),
    },
    {
      name: "launch_fix_checks",
      description: "Invoke Playbot's own Fix CI checks quick action for one exact PR-bound workspace root. Playbot creates and starts the ephemeral chat; this call verifies the returned chat in persisted Playbot state. The caller must already have classified the failure and enforced its attempt limit.",
      inputSchema: object({ project: string("Exact project id or root"), workspace: string("Exact workspace id"), pullRequestNumber: { type: "integer", minimum: 1 }, expectedBranch: string("Exact PR head branch"), expectedHead: string("Full PR head SHA") }, ["project", "workspace", "pullRequestNumber", "expectedBranch", "expectedHead"]),
    },
    {
      name: "adopt_pr",
      description: "Adopt one existing Playbot-raised FrogPile PR into a Firstmate lane task, binding its sole original non-ephemeral chat, workspace, development landing branch, ticket id, and canonical PR URL. Creates the queued backlog row and brief through supported Firstmate helpers, then arms the normal PR poll. Idempotent for the same identity.",
      inputSchema: object({ project: string("Exact Playbot project id"), workspace: string("Exact Playbot workspace id"), pullRequestNumber: { type: "integer", minimum: 1 }, url: string("Canonical FrogPile PR URL"), ticketId: string("Rocketboard ticket id, for example ET-725"), expectedBranch: string("Exact PR head branch"), expectedHead: string("Full PR head SHA") }, ["project", "workspace", "pullRequestNumber", "url", "ticketId", "expectedBranch", "expectedHead"]),
    },
    {
      name: "post_merge_ticket",
      description: "After Firstmate merges an adopted PR, send one fixed instruction to the original recorded Playbot chat to move its Rocketboard ticket to Done. Requires the recorded exact PR URL and ticket id; a durable reservation prevents duplicate sends after interruption.",
      inputSchema: object({ taskId: string("Adopted task id returned by adopt_pr"), url: string("Merged canonical PR URL"), ticketId: string("Recorded Rocketboard ticket id") }, ["taskId", "url", "ticketId"]),
    },
    {
      name: "send_message",
      description: `Send a message to an existing Playbot chat in any project without selecting or focusing that chat. Reports delivery from Playbot's own response: state "delivered" means the worker accepted it, "sending" means it is in flight, "queued" means Playbot is HOLDING it and the worker has not seen it, "steering" means Playbot marked the exact message for the current active turn, "failed" carries Playbot's reason, and "unknown" means delivery could not be confirmed. force=true explicitly promotes a queued message into the active turn through Playbot ${VERIFIED_PLAYBOT_VERSIONS} threads:steerMessage without interrupting that turn; it does not answer a pending card. Never treat a queued or unknown send as delivered.`,
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title"), message: string("Message to send"), force: boolean("Promote this exact message into a currently active turn instead of leaving it queued; Playbot 0.95.x only", false) }, ["project", "thread", "message"]),
    },
    {
      name: "read_thread",
      description: "Read a bounded recent Playbot conversation directly from its persisted Codex rollout without resuming the chat.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title"), turnLimit: { type: "integer", minimum: 1, maximum: 30, default: 8 } }, ["project", "thread"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "get_thread_status",
      description: "Get one Playbot chat's persisted status, route membership, and workspace freshness against an explicit landing branch without resuming it.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title"), landingBranch: string("Explicit branch this worker's workspace must land on") }, ["project", "thread", "landingBranch"]),
      annotations: { readOnlyHint: true },
    },
    {
      name: "list_parked_threads",
      description: `Detector for chats across every project, or one named project, that may be parked on a question or approval card. A project-scoped read requires one landingBranch and adds freshness to every candidate. A global read accepts an optional landingBranches map and adds freshness only to candidates whose project is covered. It reads persisted chat state without resuming any chat or focusing the Playbot window. These are CANDIDATES only: Playbot reports a merely rehydrated chat's status as pending_input even when it is not parked, so confirm each one with get_thread_card before acting. Verified against Playbot ${VERIFIED_PLAYBOT_VERSIONS}.`,
      inputSchema: {
        ...object({
          project: string("Optional project id, root path, or unique project name; every project when omitted. When present, landingBranch is required and landingBranches is rejected."),
          landingBranch: string("Explicit landing branch for a project-scoped read; required with project and rejected without it"),
          landingBranches: { type: "object", description: "Optional global-scope map from project id, root path, or unique name to its explicit landing branch; valid only when project is omitted", additionalProperties: { type: "string" } },
        }),
        description: "Either project with landingBranch, or neither with an optional landingBranches map; the server enforces this at call time.",
      },
      // The only one of the three card reads that is genuinely side-effect-free:
      // it never contacts Playbot. get_thread_card and list_queued_messages
      // deliberately carry no readOnlyHint, because that hint is what lets a
      // client call a tool freely without approval, and the resume those two
      // perform is the exact cost this cheap persisted detector exists to keep
      // off an unbounded poll.
      annotations: { readOnlyHint: true },
    },
    {
      name: "get_thread_card",
      description: `Read the pending question, approval, and MCP cards for one named chat, with every question's exact text and option labels, plus its live queued messages. Addresses the chat explicitly and never acts on the visibly selected one. This is the confirming read for list_parked_threads and it RESUMES a chat that has not been resumed since Playbot started, exactly as opening that chat in the Playbot window does; it starts no agent turn. Uses Playbot's internal 'threads:getSnapshot' IPC, verified against Playbot ${SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS}, and refuses if the channel or snapshot shape has changed.`,
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title") }, ["project", "thread"]),
    },
    {
      name: "answer_thread_card",
      description: `Answer one named chat's pending question card, the same call Playbot makes when a human clicks an option. Re-reads the chat's live cards first and refuses unless requestId is pending on THAT chat, because Playbot resolves a request id globally and a mismatched pair would answer another worker's card. Pass each answer as the option label exactly as get_thread_card reported it, byte for byte and untrimmed, or as free text where the question allows it, or skip=true to skip the card. Answering only some of a multi-question card is allowed, as it is in Playbot, and is reported as partial with the question ids that received no answer. A response Playbot already had in flight is reported rather than refused. Uses Playbot ${VERIFIED_PLAYBOT_VERSIONS} internal IPC.`,
      inputSchema: object({
        project: string("Project id, root path, or unique project name"),
        workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"),
        thread: string("Thread id, Codex session id, or unique exact title"),
        requestId: { description: "Pending question requestId exactly as get_thread_card returned it", type: ["integer", "string"] },
        answers: { description: "Answer per question id: the exact option label, free text, or an array of either", type: "object", additionalProperties: { type: ["string", "array"], items: { type: "string" } } },
        skip: boolean("Skip the card without choosing any option; answers must then be omitted", false),
        expectTurnId: string("Refuse unless the card still belongs to this turn id"),
        expectItemId: string("Refuse unless the card still belongs to this tool-call item id"),
      }, ["project", "thread", "requestId"]),
    },
    {
      name: "list_queued_messages",
      description: `List one named chat's undelivered messages: queued, in flight, and failed. Playbot holds a message it cannot deliver yet and tells the sender nothing, so this is how a pile becomes visible. Resumes an unresumed chat the same way get_thread_card does. Uses Playbot's internal 'threads:getSnapshot' IPC, verified against Playbot ${SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS}.`,
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title") }, ["project", "thread"]),
    },
    {
      name: "drop_queued_message",
      description: `Recall one queued or in-flight message from a named chat so a superseded instruction is removed instead of resent, the same call Playbot's own recall control makes. Returns outcome "recalled" when it was removed and "not-recallable" when it had already been delivered; neither is an error. Uses Playbot ${VERIFIED_PLAYBOT_VERSIONS} internal IPC.`,
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title"), messageId: string("Message id from list_queued_messages") }, ["project", "thread", "messageId"]),
    },
    {
      name: "register_lane",
      description: "Bind an existing worker chat to the current controller chat so its future completed turns wake the controller.",
      inputSchema: object({ project: string("Worker project id, root path, or unique project name"), workspace: string("Optional worker workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Worker thread id, Codex session id, or unique exact title") }, ["project", "thread"]),
    },
    {
      name: "dispatch",
      description: `Resolve or create a worker chat by project and send the task, optionally creating an isolated workspace first. Optional model and reasoningEffort apply only when a chat is created, select one catalog-validated profile for both linked planning and execution modes, and are refused if dispatch resolves an existing chat; model alone uses its catalog default effort, reasoningEffort requires model, and omitting or nulling both preserves Playbot's default. Dispatch returns workspace.roots with branch names read back from Playbot registration, so callers can regenerate a named lane brief when newWorkspace.branch was ignored. Marked lane briefs with concrete numbers or one-way actions receive one cheap-model fresh-reader check before creation or send; a finding refuses unless freshReaderOverrideReason supplies a recorded reason. Marked ordinary crewmate briefs are refused before creation or send; unmarked custom/legacy messages remain supported. A created worker's returned thread reports the model and effort read back from Playbot state, never the requested values by assumption, and when that read-back differs from the requested profile dispatch refuses before sending, naming the created chat so it can be archived or sent deliberately. Legacy threads:openThread Playbots explicitly refuse profile selection. Reports the same delivery verdict as send_message, so a task Playbot is only holding is never reported as delivered. force=true has the same exact-message steering semantics when dispatch resolves an existing busy chat; a new or idle chat normally needs no promotion. A Playbot-chat caller also receives a routed Stop-hook wake. An external-terminal caller has no push path, so this call arms that worker's firstmate watcher poll itself rather than asking the caller to remember to: it writes and registers state/<taskId>.check.sh, which fires when the worker parks on a card or stops and stays silent while it works. The result's supervision block reports which path was taken and, when arming failed, says so instead of leaving an unwatched worker looking supervised.`,
      inputSchema: object({ engineDependent: boolean("Require confirmed Godot engine readiness before sending; defaults true, false explicitly declares file-only work", true), requiresGraphicalCapture: boolean("Require the routed engine session to be able to supply rendered editor screenshots; defaults false, and an observed headless session refuses the dispatch before sending because its display driver cannot capture", false), project: string("Worker project id, root path, or unique project name"), workspace: string("Optional worker workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), newWorkspace: newWorkspace(), landingBranch: string("Explicit branch the new workspace's work must land on; required with newWorkspace and rejected without it"), mode: { type: "string", enum: LANE_DELIVERY_MODES, description: "Delivery mode recorded on the firstmate lane task identity this taskId arms; required when taskId arms one and rejected otherwise. local-only is the only mode fm-merge-local.sh will land; no-mistakes and direct-PR lanes ship through their own existing pipelines." }, thread: string("Optional existing worker thread id, session id, or exact title"), title: string("Title when a worker chat must be created"), message: string("Task to send"), routingRule: string("Resolved rule for a named firstmate lane; defaults to manual when omitted"), routingReason: string("Reason for a categorized routing override"), routingCategory: { type: "string", enum: ["owner", "fallback"] }, routingApproval: string("Separate reason for captain approval of a gated rule"), routingProvider: string("Provider family for the Playbot profile"), freshReaderOverrideReason: string("Explicit reason to override and record a fresh-reader finding"), taskId: { description: "Firstmate task id the armed watcher poll is keyed on; missing, null, or non-string values use the worker's workspace id, which arms the poll but leaves task teardown unable to retire it", type: ["string", "null", "number", "boolean", "object", "array"] }, force: boolean("Promote this exact task into a resolved existing worker's active turn instead of leaving it queued; Playbot 0.95.x only", false), approvalMode: { type: "string", enum: ["default", "auto-review", "full-access"], default: "full-access" }, planMode: boolean("Create a new worker in Plan mode", false), model: nullableString("Optional model slug from Playbot's model catalog; only used when creating a chat, null is treated as omitted"), reasoningEffort: nullableString("Optional reasoning level supported by model; requires model and a newly created chat, null uses the model's catalog default") }, ["project", "message"]),
    },
    {
      name: "list_lanes",
      description: "List durable Playbot worker-to-controller routes and their last delivered completion turn.",
      inputSchema: object({ activeOnly: boolean("Return only active routes", true) }),
      annotations: { readOnlyHint: true },
    },
    {
      name: "close_lane",
      description: "Disable one Playbot lane without archiving either chat.",
      inputSchema: object({ laneId: string("Lane id returned by dispatch or register_lane") }, ["laneId"]),
    },
    {
      name: "archive_chat",
      description: "Archive one Playbot chat. Requires confirm=true and never archives the current controller implicitly.",
      inputSchema: object({ project: string("Project id, root path, or unique project name"), workspace: string("Optional workspace id, path, or name; omit to resolve the thread anywhere in the project's active workspaces"), thread: string("Thread id, Codex session id, or unique exact title"), confirm: { type: "boolean", const: true } }, ["project", "thread", "confirm"]),
    },
  ];
}

async function handleTool(name, args = {}, callerMode = "mcp") {
  if (name === "identify_current_thread") {
    const row = callerMode === "external-terminal" ? null : identifyController(name);
    return row
      ? { controller: "playbot-chat", thread: publicThread(row) }
      : { controller: "external-terminal", thread: null };
  }
  const caller = callerMode === "external-terminal" ? null : controllerForTool(name);
  if (name === "post_merge_ticket") return postMergeTicket(args);
  const projects = topology();
  if (name === "list_projects") return { projects };
  if (name === "get_worktree_root" || name === "canonicalize_worktree_root") {
    const before = await playbotInvoke("worktreeSettings:getRoot", undefined);
    if (!before || typeof before.effectivePath !== "string" || !path.isAbsolute(before.effectivePath)) throw new Error("Playbot returned an unreadable worktree root setting");
    if (name === "get_worktree_root") return { before };
    if (args.confirm !== true) throw new Error("canonicalize_worktree_root requires confirm=true");
    const canonical = fs.realpathSync.native(before.effectivePath);
    if (!fs.statSync(canonical).isDirectory()) throw new Error("Playbot's effective worktree root is not a directory");
    if (canonical === before.effectivePath) return { before, after: before, changed: false };
    const after = await playbotInvoke("worktreeSettings:setRoot", { path: canonical });
    if (after?.effectivePath !== canonical) throw new Error(`Playbot did not read back canonical worktree root ${canonical}`);
    return { before, after, changed: true };
  }
  if (name === "list_lanes") return { lanes: loadRoutes().filter((route) => !args.activeOnly || route.active) };
  if (name === "close_lane") {
    const file = routePath(args.laneId);
    const route = updateRouteFile(file, false, (current) => {
      current.active = false;
      current.updatedAt = nowIso();
      return current;
    });
    return { lane: route };
  }

  if (name === "list_parked_threads") {
    const { project, landingBranches } = parkedLandingTargets(args, projects);
    const projectsById = new Map(projects.map((candidate) => [candidate.id, candidate]));
    const freshnessByWorkspace = new Map();
    // No scope-widening parameter: the confirming read this hands back has no
    // matching one, so an archived chat offered here would be a candidate
    // get_thread_card then refuses to resolve.
    const candidates = threadsForProject(project?.id ?? null, null)
      .filter((row) => row.agent_status === "pending_input")
      .map((row) => {
        const candidateProject = project ?? projectsById.get(row.project_id);
        if (!candidateProject) throw new Error(`project ${row.project_id} for parked thread ${row.thread_id} is not readable`);
        const landingBranch = landingBranches.get(candidateProject.id);
        if (!landingBranch) return publicThread(row);
        const freshnessKey = `${candidateProject.id}\0${row.workspace_id}\0${landingBranch}`;
        let freshness = freshnessByWorkspace.get(freshnessKey);
        if (!freshness) {
          const workspace = candidateProject.workspaces.find((candidate) => candidate.id === row.workspace_id);
          if (!workspace) throw new Error(`workspace ${row.workspace_id} for parked thread ${row.thread_id} is not readable`);
          freshness = workspaceFreshness(candidateProject, workspace, landingBranch);
          freshnessByWorkspace.set(freshnessKey, freshness);
        }
        return { ...publicThread(row), freshness };
      });
    return {
      ...(project ? {
        project: { id: project.id, name: project.name },
        landingBranch: landingBranches.get(project.id),
      } : {}),
      candidates,
      confirmWith: "get_thread_card",
      note: "Persisted status only. Playbot reports a rehydrated chat as pending_input even when it is not parked, so confirm each candidate with get_thread_card before answering anything.",
    };
  }

  const project = resolveProject(args.project, projects);
  if (["list_channels", "create_channel", "list_channel_members", "add_channel_member", "read_channel", "read_channel_replies", "post_channel_message", "arm_channel_watch", "ack_channel_watch", "list_channel_watch"].includes(name)) {
    if (args.project !== project.id) throw new Error("Channel tools require an exact Playbot project id");
    if (name === "list_channels") {
      const channels = await playbotChannels();
      return { project: project.id, scope: "organization", sourceCount: channels.length, channels: channels.map((item) => ({ ...item, boundToProject: channelBinding(item.id)?.projectId === project.id })) };
    }
    if (name === "create_channel") {
      if (typeof args.name !== "string" || !args.name.trim()) throw new Error("name must be nonempty");
      if (args.agentIds !== undefined && (!Array.isArray(args.agentIds) || !args.agentIds.every((id) => typeof id === "string"))) throw new Error("agentIds must be agent UUIDs");
      const prior = await playbotChannels();
      const created = channelRecord(await playbotInvoke("conversations:create", { name: args.name, agentIds: args.agentIds ?? [] }));
      const after = await playbotChannels();
      if (!after.some((item) => item.id === created.id)) throw new Error(`Playbot created channel ${created.id}, but it is absent on readback; inspect list_channels before retrying`);
      fs.mkdirSync(channelBindingsDir(), { recursive: true, mode: 0o700 });
      atomicWriteJson(channelBindingPath(created.id), { channelId: created.id, projectId: project.id, createdAt: nowIso() });
      return { channel: created, project: project.id, beforeCount: prior.length, afterCount: after.length, delivery: { state: "confirmed", evidence: "channel id read back from Playbot" } };
    }
    const channel = await boundChannel(project, args.channel);
    if (name === "arm_channel_watch") return armChannelWatch(project, args);
    if (name === "list_channel_watch") {
      const watch = channelWatchState(supervisionStateDir(), args.taskId);
      if (watch.projectId !== project.id || watch.channelId !== channel.id) throw new Error("Channel watch identity does not match project and channel");
      return { taskId: args.taskId, channel: channel.id, cursor: watch.cursor, sourceCount: watch.pending.length, pending: watch.pending };
    }
    if (name === "ack_channel_watch") {
      const state = supervisionStateDir();
      const watch = channelWatchState(state, args.taskId);
      if (watch.projectId !== project.id || watch.channelId !== channel.id) throw new Error("Channel watch identity does not match project and channel");
      if (!Number.isInteger(args.through) || args.through < 1 || !watch.pending.some((item) => item.seq === args.through)) throw new Error("through must name an outstanding addressed post sequence");
      watch.pending = watch.pending.filter((item) => item.seq > args.through);
      channelWatchSave(state, args.taskId, watch);
      return { taskId: args.taskId, channel: channel.id, remaining: watch.pending.length };
    }
    if (name === "list_channel_members") {
      const result = await playbotInvoke("conversations:participants", { conversationId: channel.id });
      if (!result || !Array.isArray(result.participants)) throw new Error("Playbot returned unreadable channel participants");
      const people = await playbotInvoke("conversations:organizationMembers", undefined);
      const agents = await playbotInvoke("conversations:agents", undefined);
      if (!Array.isArray(people?.members) || !Array.isArray(agents)) throw new Error("Playbot returned an unreadable organization roster");
      return {
        channel: channel.id,
        sourceCount: result.participants.length,
        participants: result.participants,
        available: {
          people: people.members.map((item) => ({ id: item.id, name: item.name })),
          agents: agents.map((item) => ({ id: item.id, name: item.name })),
        },
        availableSourceCounts: { people: people.members.length, agents: agents.length },
      };
    }
    if (name === "add_channel_member") {
      if (!["user", "agent"].includes(args.type) || typeof args.id !== "string") throw new Error("member type and id are required");
      const before = await playbotInvoke("conversations:participants", { conversationId: channel.id });
      if (!Array.isArray(before?.participants)) throw new Error("Playbot returned unreadable channel participants");
      if (before.participants.some((item) => item.type === args.type && item.id === args.id)) return { channel: channel.id, member: { type: args.type, id: args.id }, added: false, delivery: { state: "confirmed", evidence: "already in channel" } };
      try {
        await playbotInvoke(args.type === "user" ? "conversations:addMember" : "conversations:joinAgent", { conversationId: channel.id, [args.type === "user" ? "userId" : "agentId"]: args.id });
      } catch (error) {
        return { channel: channel.id, member: { type: args.type, id: args.id }, delivery: { state: "unknown", note: `Playbot did not confirm the member change: ${error instanceof Error ? error.message : String(error)}. Inspect members before retrying.` } };
      }
      let after;
      try { after = await playbotInvoke("conversations:participants", { conversationId: channel.id }); }
      catch { after = null; }
      if (!Array.isArray(after?.participants)) return { channel: channel.id, member: { type: args.type, id: args.id }, delivery: { state: "unknown", note: "Playbot accepted the add but readback was unreadable; inspect members before retrying" } };
      const added = after.participants.some((item) => item.type === args.type && item.id === args.id);
      return { channel: channel.id, member: { type: args.type, id: args.id }, added, delivery: { state: added ? "confirmed" : "unknown", evidence: added ? "participant readback" : undefined } };
    }
    if (name === "read_channel") {
      if (args.after !== undefined && args.before !== undefined) throw new Error("Pass either after or before");
      const page = await readChannelMessages(channel.id, { ...(args.after !== undefined ? { after: args.after } : {}), ...(args.before !== undefined ? { before: args.before } : {}), limit: args.limit ?? 40 });
      return { channel: channel.id, sourceCount: page.messages.length, ...page, taskCards: page.messages.filter((item) => item.kind === "task") };
    }
    if (name === "read_channel_replies") {
      if (typeof args.messageId !== "string") throw new Error("messageId is required");
      const page = await playbotInvoke("conversations:replies", { conversationId: channel.id, messageId: args.messageId, ...(args.after !== undefined ? { after: args.after } : {}), limit: args.limit ?? 40 });
      if (!page || !Array.isArray(page.replies) || typeof page.hasMore !== "boolean") throw new Error("Playbot returned an unreadable channel replies page");
      return { channel: channel.id, sourceCount: page.replies.length, ...page };
    }
    if (name === "post_channel_message") {
      const body = channelText(args.body, args.links ?? []);
      if (args.parentMessageId !== undefined && typeof args.parentMessageId !== "string") throw new Error("parentMessageId must be a message UUID");
      if (args.alsoInChannel && !args.parentMessageId) throw new Error("alsoInChannel requires parentMessageId");
      const participants = await playbotInvoke("conversations:participants", { conversationId: channel.id });
      if (!Array.isArray(participants?.participants)) throw new Error("Playbot returned unreadable channel participants");
      const mentions = args.mentions ?? [];
      if (!Array.isArray(mentions) || !mentions.every((mention) => participants.participants.some((person) => person.type === mention.type && person.id === mention.id))) throw new Error("Every mention must name an exact channel participant");
      const clientMessageId = args.clientMessageId ?? crypto.randomUUID();
      const payload = { conversationId: channel.id, body, mentions, clientMessageId, ...(args.parentMessageId ? { parentMessageId: args.parentMessageId } : {}), ...(args.alsoInChannel ? { alsoInChannel: true } : {}), ...(args.category ? { category: args.category } : {}) };
      let posted;
      try { posted = await playbotInvoke("conversations:post", payload); }
      catch (error) { return { channel: channel.id, clientMessageId, delivery: { state: "unknown", note: `Playbot post was not confirmed: ${error instanceof Error ? error.message : String(error)}. Read the channel before retrying.` } }; }
      if (typeof posted?.id !== "string" || !Number.isInteger(posted.seq)) return { channel: channel.id, clientMessageId, delivery: { state: "unknown", note: "Playbot returned no readable message identity; read the channel before retrying" } };
      try {
        const page = args.parentMessageId
          ? await playbotInvoke("conversations:replies", { conversationId: channel.id, messageId: args.parentMessageId, after: Math.max(0, posted.seq - 1), limit: 40 })
          : await readChannelMessages(channel.id, { after: Math.max(0, posted.seq - 1), limit: 40 });
        const messages = args.parentMessageId ? page?.replies : page?.messages;
        if (Array.isArray(messages) && messages.some((item) => item.id === posted.id)) return { channel: channel.id, clientMessageId, messageId: posted.id, delivery: { state: "confirmed", evidence: "message id read back from Playbot" } };
      } catch { /* The accepted post may exist; never resend automatically. */ }
      return { channel: channel.id, clientMessageId, messageId: posted.id, delivery: { state: "unknown", note: "Playbot accepted the post, but readback did not confirm it; read the channel before retrying" } };
    }
  }
  if (name === "get_engine_readiness") {
    return engineReadiness(project, resolveWorkspace(project, explicitWorkspaceSelector(name, args.workspace)));
  }
  if (name === "prepare_engine_workspace") {
    if (args.confirm !== true) throw new Error("prepare_engine_workspace requires confirm=true");
    const workspace = resolveWorkspace(project, explicitWorkspaceSelector(name, args.workspace));
    if (threadsForProject(project.id, workspace.id).some((row) => row.agent_status !== "ready" || queuedMessageCount(row.pending_queue_json) !== 0)) throw new Error("Cannot prepare the addon while a chat in this workspace is active or queued");
    const before = await engineReadiness(project, workspace);
    if (!["version-verified", "capability-verified"].includes(before.ipc.contract.status) || !before.bundle.confirmed || before.errors.length || before.projects.length !== 1) throw new Error("A compatible engine snapshot, one detected Godot project, and a confirmed bundled addon are required");
    const detected = before.projects[0];
    if (detected.engineKind !== "godot" || detected.storedPath !== detected.canonicalPath) throw new Error("The detected Godot project must have one canonical stored path");
    if (detected.addon.byteIdentical === true) return { before, after: before, changed: false };
    if (detected.addon.version !== before.bundle.version || detected.addon.differingFiles.length || detected.addon.unreadableFiles.length || detected.addon.missingFiles.some((file) => !file.startsWith("native/"))) throw new Error("Addon drift is not limited to missing bundled native files; inspect it before installation");
    await playbotInvoke("engine:activateProject", { workspaceId: workspace.id, projectPath: detected.storedPath, warm: false });
    const installed = await playbotInvoke("engine:installPlugin", { workspacePath: detected.storedPath });
    const after = await engineReadiness(resolveProject(project.id), resolveWorkspace(resolveProject(project.id), workspace.id));
    if (installed?.success !== true || after.errors.length || after.projects.length !== 1 || after.projects[0].addon.byteIdentical !== true) throw new Error("Playbot did not install and verify the complete bundled addon");
    return { before, installed, after, changed: true };
  }
  if (name === "reset_engine_workspace_cache") {
    if (args.confirm !== true) throw new Error("reset_engine_workspace_cache requires confirm=true");
    if (typeof args.expectedHead !== "string" || !/^[0-9a-f]{40}$/.test(args.expectedHead)) throw new Error("expectedHead must be a full Git SHA");
    const workspace = resolveWorkspace(project, explicitWorkspaceSelector(name, args.workspace));
    if (workspace.roots.length !== 1 || project.roots.length !== 1) throw new Error("Cache reset requires one complete registered workspace root");
    const root = workspace.roots[0];
    const actualRoot = canonicalPath(root.path);
    if (actualRoot !== root.path || git(actualRoot, ["rev-parse", "--show-toplevel"]).trim() !== actualRoot) throw new Error("Workspace root must be the canonical Git worktree top level");
    if (!root.branch || git(actualRoot, ["branch", "--show-current"]).trim() !== root.branch) throw new Error("Workspace branch differs from Playbot's registered branch");
    if (gitOperationState(actualRoot).length || gitIndexFlags(actualRoot).length) throw new Error("Workspace has an in-progress Git operation or hidden index flags");
    const head = git(actualRoot, ["rev-parse", "HEAD"]).trim();
    if (head !== args.expectedHead) throw new Error(`Workspace head ${head} differs from expectedHead ${args.expectedHead}`);
    if (git(actualRoot, ["diff", "HEAD", "--name-only", "-z", "--"]).length) throw new Error("Workspace has uncommitted tracked changes; commit the exact head before resetting its engine cache");
    const before = await engineReadiness(project, workspace);
    if (before.ipc.bridge.status !== "reachable" || !["version-verified", "capability-verified"].includes(before.ipc.contract.status) || before.errors.length || before.projects.length !== 1) throw new Error("Playbot did not confirm one Godot project in this workspace");
    const detected = before.projects[0];
    if (detected.engineKind !== "godot" || detected.storedPath !== detected.canonicalPath || !detected.addon.byteIdentical || detected.addon.version !== before.bundle.version) throw new Error("Godot project path or bundled addon is not ready for cache reset");
    if (!detected.session) throw new Error("No existing headless session to reset; start one through Playbot's engine controls");
    if (detected.session.type !== "headless") throw new Error("Cache reset only supports a headless session; use Playbot's editor controls for an interactive session");
    const currentWorkspace = resolveWorkspace(resolveProject(project.id), workspace.id);
    if (currentWorkspace.roots.length !== 1 || currentWorkspace.roots[0].path !== root.path || currentWorkspace.roots[0].branch !== root.branch) throw new Error("Playbot workspace registration changed before cache reset");
    if (head !== git(actualRoot, ["rev-parse", "HEAD"]).trim()) throw new Error("Workspace head changed before cache reset");
    const reset = await playbotInvoke("engine:controlInstance", { action: "reset", instanceType: "headless", workspacePath: detected.storedPath });
    if (reset?.success === false || reset?.failure) throw new Error(`Playbot reported engine cache reset failure: ${JSON.stringify(reset)}`);
    const after = await engineReadiness(project, workspace);
    const headAfter = git(actualRoot, ["rev-parse", "HEAD"]).trim();
    if (headAfter !== head) throw new Error(`Engine cache reset completed but workspace head changed from ${head} to ${headAfter}`);
    return { head, workspaceId: workspace.id, projectPath: detected.storedPath, before, reset, after, ready: after.ready === true };
  }
  if (name === "get_workspace_freshness") {
    const landingBranch = explicitLandingBranch(name, args.landingBranch);
    const workspace = resolveWorkspace(project, explicitWorkspaceSelector(name, args.workspace));
    return { freshness: workspaceFreshness(project, workspace, landingBranch) };
  }
  if (name === "list_retirable_workspaces") {
    const landingBranch = explicitLandingBranch(name, args.landingBranch);
    const landingOptions = registryLandingOptions(project, args.registryProject);
    const selectedWorkspace = args.workspace === undefined ? null : resolveWorkspace(project, args.workspace);
    const workspaces = project.workspaces
      .filter((workspace) => workspace.archiveState === "active" && (!selectedWorkspace || workspace.id === selectedWorkspace.id))
      .map((workspace) => publicRetirementEvidence(workspaceRetirementEvidence(project, workspace, landingBranch, landingOptions)));
    pruneRetirementPathInventories();
    return {
      project: { id: project.id, name: project.name },
      landingBranch,
      landingEvidence: { kind: landingOptions.localLanding ? "local-branch" : "remote", registry: landingOptions.registry },
      trackedChurnAllowlist: PLAYBOT_TRACKED_CHURN_PATHS,
      untrackedBoundary: "Non-ignored untracked files block retirement unless they sit at an exact known Playbot-injected path under prototype-game/addons/playbot/ or are byte-identical to the main clone's copy there; those are reported as discardable.",
      ignoredBoundary: "Ignored build output under .godot/, .import/, __pycache__/, .task_tmp/, or Builds/, Playbot's prototype-game/addons/playbot/native/ tree, and exact or byte-identified injected addon files are discardable; every other ignored path blocks unless an explicit ignored-files authorization covers it.",
      discardableCodes: DISCARDABLE_LOCAL_CHANGE_CODES,
      workspaces,
    };
  }
  if (name === "retire_workspace") {
    if (args.confirm !== true) throw new Error("retire_workspace requires confirm=true after a fresh list_retirable_workspaces inspection");
    const selector = typeof args.workspace === "string" ? args.workspace : "";
    if (!selector) throw new Error("retire_workspace requires one exact workspace selector from list_retirable_workspaces");
    const landingBranch = String(args.landingBranch ?? "").trim();
    if (!landingBranch) throw new Error("retire_workspace requires an explicit landingBranch");
    const authorization = validateDiscardAuthorization(args.discardLocalChanges);
    const landingOptions = registryLandingOptions(project, args.registryProject);
    const workspace = resolveRetirementWorkspace(project, selector);
    return boundedRetirementPaths(await retireWorkspace(project, workspace, landingBranch, landingOptions, authorization));
  }
  if (name === "create_workspace") {
    return { workspace: await createWorkspace(project, args) };
  }
  if (name === "create_chat") {
    const wantsNewWorkspace = assertNewWorkspaceRequest(name, args);
    return { thread: await createChat({ project: project.id, workspace: args.workspace, newWorkspace: wantsNewWorkspace ? args.newWorkspace : undefined, title: args.title, approvalMode: args.approvalMode, planMode: args.planMode, model: args.model, reasoningEffort: args.reasoningEffort }) };
  }
  if (name === "launch_fix_checks") {
    if (!Number.isSafeInteger(args.pullRequestNumber) || args.pullRequestNumber < 1) throw new Error("pullRequestNumber must be a positive integer");
    if (!/^[0-9a-f]{40}$/.test(args.expectedHead ?? "")) throw new Error("expectedHead must be a full Git SHA");
    const workspace = resolveWorkspace(project, args.workspace);
    if (workspace.id !== args.workspace || workspace.archiveState !== "active") throw new Error("launch_fix_checks requires an exact active workspace id");
    const roots = workspace.roots.filter((root) => root.branch === args.expectedBranch);
    if (roots.length !== 1) throw new Error("PR branch must match exactly one workspace root");
    const db = openDb(appDbPath());
    let binding;
    try {
      binding = queryOne(db, "SELECT pull_request_number FROM workspace_roots WHERE workspace_id = ? AND project_root_id = ?", [workspace.id, roots[0].projectRootId]);
    } finally { db.close(); }
    if (binding?.pull_request_number !== args.pullRequestNumber) throw new Error("Playbot workspace is not bound to this PR");
    if (git(roots[0].path, ["rev-parse", "HEAD"]).trim() !== args.expectedHead) throw new Error("Workspace head differs from the failing PR head");
    const activeFix = threadsForProject(project.id, workspace.id).filter((row) => row.ephemeral && !["ready", "error"].includes(row.agent_status));
    if (activeFix.length) throw new Error("A Fix CI checks chat is already active in this workspace");
    const result = await playbotInvoke("git-actions:launch", { workspaceId: workspace.id, projectRootId: roots[0].projectRootId, action: "fix-checks", pullRequestNumber: args.pullRequestNumber, activate: false });
    if (!result?.threadId) throw new Error("Playbot did not return the Fix CI checks chat id; inspect Playbot before retrying");
    const row = resolveThread(project.id, workspace.id, result.threadId);
    if (!row.ephemeral) throw new Error(`Playbot returned chat ${result.threadId} without an ephemeral record`);
    if (row.execution_model !== "gpt-6.2-sol" || row.execution_reasoning_level !== "medium") {
      throw new Error(`Playbot started Fix CI checks chat ${result.threadId} with model ${row.execution_model ?? "null"} and effort ${row.execution_reasoning_level ?? "null"}; expected gpt-6.2-sol medium`);
    }
    return { mechanism: "git-actions:launch", thread: publicThread(row) };
  }
  if (name === "adopt_pr") return adoptPr(project, args);

  if (name === "dispatch") {
    const engineDependent = engineDependentRequest(args);
    const requiresGraphicalCapture = graphicalCaptureRequest(args, engineDependent);
    // Match the scaffold's fixed execution contract before creating or sending.
    // Unmarked legacy/custom task messages retain their existing behavior.
    const workspaceContracts = [...String(args.message ?? "").matchAll(/^Execution contract: workspace=(.*)$/gm)]
      .map((match) => match[1].trim());
    if (workspaceContracts.some((kind) => kind !== "lane")) {
      throw new Error("workspace mismatch: Playbot dispatch requires a lane brief; re-scaffold with --lane instead of sending an ordinary crewmate brief");
    }
    if (workspaceContracts.includes("lane")) freshReaderCheck(args.message, args.freshReaderOverrideReason);
    const wantsNewWorkspace = assertNewWorkspaceRequest(name, args);
    if (!wantsNewWorkspace && args.landingBranch !== undefined) {
      throw new Error("dispatch landingBranch is only valid together with newWorkspace; an existing workspace's freshness is read with get_workspace_freshness or get_thread_status");
    }
    const landingBranch = wantsNewWorkspace ? explicitLandingBranch(name, args.landingBranch) : null;
    if (engineDependent && wantsNewWorkspace) {
      throw new Error("Engine-dependent dispatch cannot target newWorkspace: a workspace created here has no connected engine session, so readiness could never be confirmed before sending. Nothing was created; dispatch file-only work with engineDependent=false, or target an existing workspace whose get_engine_readiness verdict is ready.");
    }
    // Resolved here rather than at the read, so a malformed settle budget is a
    // configuration error before anything is created instead of a refusal that
    // has already left a workspace and chat behind.
    const settleTimeoutMs = wantsNewWorkspace ? workspaceRootsSettleTimeoutMs() : null;
    // Validated before anything is created or sent: a taskId that cannot key a
    // check would otherwise be discovered only after the worker was already
    // working, which is the unwatched-worker case this arming exists to remove.
    // Only a string is a taskId. A JSON null is what a client sends for an
    // optional field it did not set, and coercing it would arm the literal
    // state/null.check.sh - a poll keyed on nothing teardown will ever retire,
    // which the next unset dispatch would then silently retarget off this
    // worker. An absent taskId takes the documented workspace-id fallback so a
    // poll still exists.
    const requestedTaskId = typeof args.taskId === "string" ? args.taskId : null;
    if (requestedTaskId !== null && !supervisionTaskIdValid(requestedTaskId)) {
      throw new Error(`taskId '${requestedTaskId}' cannot key a watcher poll; use a firstmate task id of up to 64 characters from A-Z, a-z, 0-9, dot, dash, and underscore, not starting with a dot`);
    }
    // A task's durable brief must settle its open-question dependencies before
    // anything is created; the register itself is checked on the dispatch base.
    const openQuestionsRoot = requestedTaskId !== null
      ? laneOpenQuestionsCheck(requestedTaskId, laneOpenQuestionsProjectDirs(project))
      : null;
    // Inspect the destination before resolving a title or creating a chat.
    if (engineDependent && !wantsNewWorkspace) {
      const existing = args.thread ? resolveThreadInProject(project, args.workspace, args.thread) : null;
      await requireEngineReadiness(project, resolveWorkspace(project, existing?.workspace_id ?? args.workspace), null, { requiresGraphicalCapture });
    }
    let worker = null;
    const workerProfile = requestedWorkerProfile(args.model, args.reasoningEffort);
    if (!wantsNewWorkspace) {
      if (args.thread) {
        worker = resolveThreadInProject(project, args.workspace, args.thread);
      } else if (args.title) {
        const workspace = resolveWorkspace(project, args.workspace);
        const matches = threadsForProject(project.id, workspace.id).filter((row) => row.title.toLowerCase() === String(args.title).trim().toLowerCase());
        if (matches.length > 1) throw new Error(`Ambiguous worker title '${args.title}': ${matches.map((row) => row.thread_id).join(", ")}`);
        worker = matches[0] ?? null;
      }
    }
    if (worker && workerProfile) {
      throw new Error("dispatch model and reasoningEffort only apply when creating a worker chat; the resolved existing chat was left unchanged");
    }
    // An unconfigured controller still receives the established send result
    // with a loud arming warning; it is not a home that can mint task records.
    const laneIdentityHome = !caller && requestedTaskId !== null && fs.existsSync(path.join(controllerRoot(), "state"));
    if (!laneIdentityHome && args.mode !== undefined) {
      throw new Error("dispatch mode is only valid when taskId arms a firstmate lane identity");
    }
    const routingVerdict = requestedTaskId !== null ? laneRoutingVerdict(requestedTaskId, args, worker, workerProfile) : null;
    const laneCapture = laneIdentityHome ? preflightTerminalLaneIdentity(requestedTaskId, worker) : null;
    const createdChat = !worker;
    if (!worker) {
      const created = await createChat({ project: project.id, workspace: args.workspace, newWorkspace: wantsNewWorkspace ? args.newWorkspace : undefined, title: args.title || "Firstmate task", approvalMode: args.approvalMode || "full-access", planMode: args.planMode, workerProfile, verifyNewWorkspaceCoverage: !wantsNewWorkspace });
      worker = resolveThread(project.id, created.workspaceId, created.id);
    }
    let freshness = null;
    let workspaceSettle = null;
    if (wantsNewWorkspace) {
      const settled = await createdWorkspaceFreshness(project.id, worker.workspace_id, landingBranch, settleTimeoutMs);
      if (!settled.ok) {
        // A refusal that never waited keeps its exact wording, because nothing
        // about it changed. A refusal that did wait says so and states the
        // recovery, because the workspace and chat are already real and
        // dispatching again would create a second pair rather than reach this
        // one. Deleting either is destructive and belongs to the guarded
        // retirement path, never to a failed dispatch.
        const refusal = `Workspace ${worker.workspace_id} and chat ${worker.thread_id} were created, but dispatch stopped before sending because freshness could not be read: ${settled.error}`;
        if (!settled.settle) throw new Error(refusal);
        const waited = settled.settle.outcome === "unregistered"
          ? `Its roots were still unregistered after ${settled.settle.reads} reads over ${settled.settle.waitedMs}ms.`
          : `Dispatch re-read it over ${settled.settle.waitedMs}ms across ${settled.settle.reads} completed read(s) and refused on that reading.`;
        const stop = refusal.endsWith(".") ? "" : ".";
        throw new Error(`${refusal}${stop} ${waited} Both still exist: once workspace ${worker.workspace_id} reads fresh, deliver this task with send_message against chat ${worker.thread_id} rather than dispatching again.`);
      }
      freshness = settled.freshness;
      workspaceSettle = settled.settle ? createdWorkspaceSettleReport(settled.settle) : null;
    }
    // Re-read Playbot's registered roots after creation/settling. Playbot can
    // ignore newWorkspace.branch, so the request is never branch evidence.
    let workspace = null;
    const warnings = [];
    try {
      workspace = resolveWorkspace(resolveProject(project.id), worker.workspace_id);
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      const stop = reason.endsWith(".") ? "" : ".";
      if (createdChat && wantsNewWorkspace) {
        throw new Error(`Workspace ${worker.workspace_id} and chat ${worker.thread_id} were created, but dispatch stopped before sending because their registered branch could not be read back: ${reason}${stop} Both still exist: once workspace ${worker.workspace_id} reads back, deliver this task with send_message against chat ${worker.thread_id} rather than dispatching again.`);
      }
      if (createdChat) {
        throw new Error(`Chat ${worker.thread_id} was created in workspace ${worker.workspace_id}, but dispatch stopped before sending because the workspace's registered branch could not be read back: ${reason}${stop} The chat still exists: once workspace ${worker.workspace_id} reads back, deliver this task with send_message against chat ${worker.thread_id} rather than dispatching again.`);
      }
      warnings.push(`Workspace ${worker.workspace_id} could not be read back (${reason}), so workspace is null and no branch was observed; read it with get_workspace_freshness before relying on a branch name.`);
    }
    if (openQuestionsRoot) {
      try {
        if (!workspace) throw new Error("the dispatch workspace could not be read back, so its open-question register cannot be checked");
        laneOpenQuestionsCheck(requestedTaskId, laneOpenQuestionsProjectDirs(project), laneOpenQuestionsWorktree(project, workspace, openQuestionsRoot));
      } catch (error) {
        if (!createdChat) throw error;
        const reason = supervisionErrorDetail(error);
        const stop = reason.endsWith(".") ? "" : ".";
        const created = wantsNewWorkspace
          ? `Workspace ${worker.workspace_id} and chat ${worker.thread_id} were created`
          : `Chat ${worker.thread_id} was created in workspace ${worker.workspace_id}`;
        const exist = wantsNewWorkspace ? "Both still exist" : "The chat still exists";
        throw new Error(`${created}, but dispatch stopped before sending because the open-question register check failed: ${reason}${stop} ${exist}: once the register on its base names every dependency, dispatch task '${requestedTaskId}' with workspace ${worker.workspace_id} and thread ${worker.thread_id} rather than creating another worker.`);
      }
    }
    const engineReport = engineDependent
      ? await requireEngineReadiness(resolveProject(project.id), resolveWorkspace(resolveProject(project.id), worker.workspace_id), createdChat ? worker : null, { requiresGraphicalCapture })
      : null;
    const lane = caller ? registerLane(caller, worker) : null;
    const armingBaseline = caller ? null : supervisionArmingBaseline(worker);
    if (laneIdentityHome) {
      try {
        await ensureTerminalLaneIdentity(requestedTaskId, worker, landingBranch, args.mode, laneCapture, {
          routing_rule: args.routingRule || "manual",
          routing_reason: args.routingReason || routingVerdict?.reason || "lane dispatch supplied no routing reason",
          ...(args.routingCategory ? { routing_category: args.routingCategory } : {}),
          ...(args.routingApproval ? { routing_approval: args.routingApproval } : {}),
          ...(routingVerdict ? { routing_outcome: routingVerdict.outcome } : {}),
        });
        const state = supervisionStateDir();
        const meta = laneMeta(path.join(state, `${requestedTaskId}.meta`));
        if (meta.kind === "lane") laneWorkspaceBridge("prepare", state, requestedTaskId, meta.worktree);
      } catch (error) {
        if (!createdChat) throw error;
        const reason = supervisionErrorDetail(error);
        const stop = reason.endsWith(".") ? "" : ".";
        const created = wantsNewWorkspace
          ? `Workspace ${worker.workspace_id} and chat ${worker.thread_id} were created`
          : `Chat ${worker.thread_id} was created in workspace ${worker.workspace_id}`;
        const exist = wantsNewWorkspace ? "Both still exist" : "The chat still exists";
        throw new Error(`${created}, but dispatch stopped before sending because the firstmate task identity could not be recorded: ${reason}${stop} ${exist}: once task '${requestedTaskId}' can start, dispatch it with workspace ${worker.workspace_id} and thread ${worker.thread_id} rather than creating another worker.`);
      }
    }
    try {
      const { supervisionAcceptance, ...sent } = await sendMessage(worker, args.message, args.force === true);
      if (caller) {
        return {
          lane,
          ...sent,
          workspace,
          ...(engineReport ? { engineReadiness: engineReport } : {}),
          ...(freshness ? { freshness } : {}),
          ...(workspaceSettle ? { workspaceSettle } : {}),
          supervision: {
            mode: "routed-wake",
            laneId: lane.id,
            note: "This caller is a Playbot chat, so the worker's completed turns wake it through the registered lane and no watcher poll was armed.",
          },
          ...(warnings.length ? { warnings } : {}),
        };
      }
      const acceptedBaseline = supervisionAcceptance?.acceptanceMs === null
        || supervisionAcceptance?.acceptanceMs === undefined
        ? null
        : supervisionAcceptance;
      const supervision = await armSupervisionPoll({
        requestedTaskId,
        worker,
        baseline: acceptedBaseline ?? { ...armingBaseline, acceptanceMs: null },
        delivery: acceptedBaseline ? sent.delivery : null,
      });
      const result = { lane: null, ...sent, workspace, ...(engineReport ? { engineReadiness: engineReport } : {}), ...(freshness ? { freshness } : {}), ...(workspaceSettle ? { workspaceSettle } : {}), supervision };
      if (!supervision.armed) warnings.push(supervisionArmWarning(supervision));
      if (warnings.length) result.warnings = warnings;
      return result;
    } catch (error) {
      // Only a send that never reached Playbot may tear the lane down. When the
      // send was accepted the message may already be with the worker, so the
      // route must survive to carry every later wake even though the refusal
      // still reaches the caller.
      if (lane && !sendReachedPlaybot(error)) {
        updateRouteFile(routePath(lane.id), false, (current) => {
          current.active = false;
          current.updatedAt = nowIso();
          current.error = error instanceof Error ? error.message : String(error);
          return current;
        });
      }
      // The mirror of that rule for an external-terminal caller: a send Playbot
      // ACCEPTED whose verdict could not be read still leaves a worker that may
      // be working, so it gets its poll even though the refusal reaches the
      // caller. The thrown message carries the arming outcome, because a refusal
      // has no result body to report it in.
      if (!lane && sendReachedPlaybot(error)) {
        const supervision = await armSupervisionPoll({ requestedTaskId, worker, baseline: error.supervisionAcceptance ?? armingBaseline });
        const suffix = supervision.armed
          ? `Playbot accepted the task, so its watcher poll was armed as ${supervision.check}.`
          : supervisionArmWarning(supervision);
        throw new Error(`${error instanceof Error ? error.message : String(error)} ${suffix}`);
      }
      throw error;
    }
  }

  if (name === "list_threads") {
    return {
      project: { id: project.id, name: project.name },
      workspaces: threadWorkspaces(project, args.workspace, Boolean(args.includeArchived)),
    };
  }
  const thread = resolveThreadInProject(project, args.workspace, args.thread, name === "archive_chat");
  if (name === "send_message") {
    const { supervisionAcceptance: _supervisionAcceptance, ...sent } = await sendMessage(thread, args.message, args.force === true);
    return sent;
  }
  if (name === "read_thread") return recentConversation(thread, args.turnLimit ?? 8);
  if (name === "get_thread_status") {
    const publicValue = publicThread(thread);
    const landingBranch = explicitLandingBranch(name, args.landingBranch);
    const workspace = project.workspaces.find((candidate) => candidate.id === thread.workspace_id);
    if (!workspace) throw new Error(`workspace ${thread.workspace_id} for thread ${thread.thread_id} is not readable`);
    return {
      thread: publicValue,
      freshness: workspaceFreshness(project, workspace, landingBranch),
      lanes: loadRoutes().filter((route) => route.supervisor?.id === thread.thread_id || route.worker?.id === thread.thread_id),
    };
  }
  if (name === "get_thread_card") {
    const { snapshot, version } = await threadSnapshot(thread);
    const cards = publicCards(snapshot);
    return {
      thread: publicThread(thread),
      playbot: { version, verifiedVersions: SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS },
      parked: cards.length > 0,
      status: snapshot.agentStatus ?? null,
      phase: snapshot.phase ?? null,
      cards,
      queue: publicQueue(snapshot),
      warnings: cards.length === 0 && thread.agent_status === "pending_input"
        ? ["Persisted status says pending_input but the live chat holds no pending card; treat it as not parked."]
        : [],
    };
  }
  if (name === "answer_thread_card") {
    // The re-read is the safety property, not a courtesy: Playbot resolves a
    // request id against one process-wide registry, so a stale or borrowed id
    // paired with this chat would answer a different worker's card. Only an id
    // this read found on THIS chat is ever sent, and it is sent as the value
    // Playbot itself reported.
    const { snapshot, version } = await threadSnapshot(thread);
    const { request, card } = findAnswerableCard(snapshot, args.requestId);
    if (args.expectTurnId !== undefined && String(args.expectTurnId) !== String(card.turnId)) {
      throw new Error(`Request ${card.requestId} now belongs to turn ${card.turnId}, not ${args.expectTurnId}; re-read get_thread_card before answering`);
    }
    if (args.expectItemId !== undefined && String(args.expectItemId) !== String(card.itemId)) {
      throw new Error(`Request ${card.requestId} now belongs to item ${card.itemId}, not ${args.expectItemId}; re-read get_thread_card before answering`);
    }
    const { response, answered, unanswered, partial } = buildCardResponse(card, args.answers, args.skip === true);
    // Playbot's own registry refuses a second response to an already-resolved
    // request, so a response already in flight is reported rather than blocking
    // the answer: refusing here would also refuse a legitimate retry after a
    // response that stalled, which is the likelier case than a genuine race.
    const warnings = [];
    if (card.responding) {
      warnings.push(`Playbot already had a response in flight for request ${card.requestId} when this answer was sent; if a human answered it first, Playbot rejects the duplicate rather than applying it twice.`);
    }
    if (partial) {
      warnings.push(`Partial answer: this card asked ${card.questions.map((question) => question.id).join(", ")} and ${unanswered.join(", ")} received no answer, so the worker resumes with those unanswered.`);
    }
    const after = await cardInvoke("threads:respondToUserInput", {
      threadId: thread.thread_id,
      requestId: request.id,
      response,
    });
    // The answer already reached Playbot, so an unreadable response snapshot is
    // reported, never thrown: throwing would call a completed answer a failure.
    const unreadableAfter = [];
    const remaining = publicCards(after, unreadableAfter);
    // Only the card projections decide whether cardsRemaining could be read. An
    // unreadable respondingRequestIds leaves it populated and correct, and each
    // card already carries responding: null, so claiming otherwise here would
    // contradict the payload shipped beside it.
    if (remaining === null) {
      const unreadableCards = unreadableAfter.filter((key) => CARD_PROJECTIONS.some(([projection]) => projection === key));
      warnings.push(`The answer was sent, but Playbot's response snapshot carried no readable ${unreadableCards.join(", ")}, so cardsRemaining is null rather than empty: whether this chat still holds a card is unknown, and get_thread_card is the way to find out.`);
    }
    return {
      answered: true,
      thread: publicThread(refreshThread(thread)),
      playbot: { version, verifiedVersions: VERIFIED_PLAYBOT_VERSIONS },
      requestId: request.id,
      skipped: args.skip === true,
      partial,
      answeredQuestions: answered,
      unansweredQuestions: unanswered,
      alreadyResponding: card.responding,
      sentAnswers: response.answers,
      statusAfter: snapshotState(after)?.agentStatus ?? null,
      phaseAfter: snapshotState(after)?.phase ?? null,
      cardsRemaining: remaining,
      warnings,
    };
  }
  if (name === "list_queued_messages") {
    const { snapshot, version } = await threadSnapshot(thread);
    return {
      thread: publicThread(thread),
      playbot: { version, verifiedVersions: SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS },
      ...publicQueue(snapshot),
    };
  }
  if (name === "drop_queued_message") {
    const messageId = String(args.messageId ?? "").trim();
    if (!messageId) throw new Error("messageId must not be empty; use list_queued_messages to choose one");
    const version = await playbotVersion();
    const preparedRecalls = await supervisionPrepareRecall(thread.thread_id, messageId);
    const result = await cardInvoke("threads:recallMessage", { threadId: thread.thread_id, messageId });
    const supervisionProblems = await supervisionResolveRecall(preparedRecalls, result?.outcome, thread.thread_id);
    // The recall already happened, so an unreadable queue projection is reported
    // as null and warned about rather than thrown, and never as an empty queue: a
    // supervisor reads an empty queueAfter as "the pile is gone" and acts on it.
    const unreadableAfter = [];
    const queueAfter = publicQueue(result?.snapshot, unreadableAfter);
    return {
      thread: publicThread(refreshThread(thread)),
      playbot: { version, verifiedVersions: VERIFIED_PLAYBOT_VERSIONS },
      messageId,
      outcome: result?.outcome ?? null,
      recalled: result?.outcome === "recalled" ? result.message ?? null : null,
      queueAfter,
      warnings: [
        ...unreadableAfter.length > 0
          ? [`${recallOutcomeClause(result?.outcome)}, and Playbot's response snapshot carried no readable ${unreadableAfter.join(", ")}, so that part of queueAfter is null rather than empty: what remains held is unknown, and list_queued_messages is the way to find out.`]
          : [],
        ...supervisionProblems.length > 0
          ? [`${recallOutcomeClause(result?.outcome)}, but its watcher delivery record could not be finalized and remains fail-safe: ${supervisionProblems.join("; ")}`]
          : [],
      ],
    };
  }
  if (name === "register_lane") {
    if (!caller) throw new Error("register_lane requires a Playbot controller chat; external-terminal callers supervise with get_thread_status and read_thread");
    return { lane: registerLane(caller, thread) };
  }
  if (name === "archive_chat") {
    if (args.confirm !== true) throw new Error("archive_chat requires confirm=true");
    try {
      await playbotInvoke("threads:archiveThread", { threadId: thread.thread_id, nextActiveThreadId: null });
    } catch (error) {
      if (!isMissingIpcChannel(String(error), "threads:archiveThread")) throw error;
      if (await chatCreationApi() !== "launchTask") throw new Error("Playbot has no threads:archiveThread handler and its replacement schema is unconfirmed; refusing to guess");
      await playbotInvoke("threads:archive", { threadId: thread.thread_id });
    }
    withRoutesLock(() => {
      for (const route of loadRoutes().filter((item) => item.supervisor?.id === thread.thread_id || item.worker?.id === thread.thread_id)) {
        route.active = false;
        route.updatedAt = nowIso();
        atomicWriteJson(routePath(route.id), route);
      }
    });
    return { archived: thread.thread_id };
  }
  throw new Error(`Unknown tool: ${name}`);
}

function mcpResult(value) {
  return {
    content: [{ type: "text", text: JSON.stringify(value, null, 2) }],
    structuredContent: value,
  };
}

function writeRpc(message) {
  process.stdout.write(`${JSON.stringify(message)}\n`);
}

async function handleRpc(request) {
  if (request.method === "initialize") {
    return {
      protocolVersion: request.params?.protocolVersion ?? "2025-06-18",
      capabilities: { tools: {} },
      serverInfo: { name: SERVER_NAME, version: SERVER_VERSION },
    };
  }
  if (request.method === "ping") return {};
  if (request.method === "tools/list") return { tools: toolDefinitions() };
  if (request.method === "tools/call") return mcpResult(await handleTool(request.params?.name, request.params?.arguments ?? {}));
  if (request.method?.startsWith("notifications/")) return undefined;
  throw Object.assign(new Error(`Method not found: ${request.method}`), { code: -32601 });
}

async function serve() {
  ensurePrivateDirs();
  process.stdin.setEncoding("utf8");
  let buffer = "";
  for await (const chunk of process.stdin) {
    buffer += chunk;
    for (;;) {
      const newline = buffer.indexOf("\n");
      if (newline < 0) break;
      const line = buffer.slice(0, newline).trim();
      buffer = buffer.slice(newline + 1);
      if (!line) continue;
      let request;
      try {
        request = JSON.parse(line);
      } catch {
        continue;
      }
      if (request.id === undefined) {
        await handleRpc(request).catch(() => undefined);
        continue;
      }
      try {
        const result = await handleRpc(request);
        writeRpc({ jsonrpc: "2.0", id: request.id, result });
      } catch (error) {
        writeRpc({
          jsonrpc: "2.0",
          id: request.id,
          error: {
            code: Number.isInteger(error?.code) ? error.code : -32603,
            message: error instanceof Error ? error.message : String(error),
            ...(error?.data === undefined ? {} : { data: error.data }),
          },
        });
      }
    }
  }
}

async function readStdinJson() {
  let input = "";
  process.stdin.setEncoding("utf8");
  for await (const chunk of process.stdin) input += chunk;
  if (!input.trim()) return {};
  return JSON.parse(input);
}

function cliUsage() {
  return [
    "Usage:",
    "  fm-playbot-lanes.mjs call <tool> [arguments-json]",
    "  fm-playbot-lanes.mjs call <tool> -  # read arguments JSON from stdin",
    "  fm-playbot-lanes.mjs serve",
    "  fm-playbot-lanes.mjs setup|doctor|install",
    "  fm-playbot-lanes.mjs tracked-churn-allowlist",
    "  fm-playbot-lanes.mjs addon-guard verify|check-index|reset <ref>|lane-rebase <target>|remote-checkout <branch> <head>|remote-rebase <target> <from>|stash [--all|--include-untracked] [--message text]",
    "  fm-playbot-lanes.mjs lane-import <arguments-json|->  # operator only; see fm-playbot-lane-import.mjs",
    "  fm-playbot-lanes.mjs lane-task-state <task.meta> [state-dir]",
    "  fm-playbot-lanes.mjs lane-task-branch <task.meta>",
    "  fm-playbot-lanes.mjs lane-task-retirable <task.meta> [state-dir]",
    "  fm-playbot-lanes.mjs lane-task-discard --force <task.meta> <state-dir> <data-dir> <authorization>",
    "  fm-playbot-lanes.mjs lane-task-discard-check --force <task.meta> <state-dir> <data-dir> <authorization>",
    "  fm-playbot-lanes.mjs board-lanes <state-dir>",
    "  fm-playbot-lanes.mjs channel-poll --state <state-dir> --task <task-id>",
    "",
    `MCP tools: ${toolDefinitions().map((tool) => tool.name).join(", ")}`,
  ].join("\n");
}

async function callFromCli(argv) {
  const [name, encodedArgs, ...extra] = argv;
  if (!name || extra.length > 0) throw new Error(cliUsage());
  if (!toolDefinitions().some((tool) => tool.name === name)) {
    throw new Error(`Unknown MCP tool '${name}'.\n${cliUsage()}`);
  }
  let args = {};
  if (encodedArgs === "-") {
    args = await readStdinJson();
  } else if (encodedArgs !== undefined) {
    try {
      args = JSON.parse(encodedArgs);
    } catch (error) {
      throw new Error(`arguments-json must be valid JSON: ${error instanceof Error ? error.message : String(error)}`);
    }
  }
  if (!args || typeof args !== "object" || Array.isArray(args)) {
    throw new Error("arguments-json must decode to a JSON object");
  }
  if (!["get_engine_readiness", "get_worktree_root"].includes(name)) ensurePrivateDirs();
  console.log(JSON.stringify(mcpResult(await handleTool(name, args, "external-terminal")), null, 2));
}

async function doctor() {
  const projects = topology();
  let renderer = false;
  let mcpServer = null;
  let chatCreation = null;
  try {
    renderer = await withPlaybotPage(async () => true);
    const servers = await mcpServersInvoke("list", undefined);
    mcpServer = Array.isArray(servers) ? servers.find((server) => server.name === SERVER_NAME) ?? null : null;
  } catch {
    renderer = false;
  }
  let playbotApp = null;
  if (renderer) {
    try {
      chatCreation = await chatCreationApi();
    } catch {
      chatCreation = null;
    }
    playbotApp = {
      version: await playbotVersion(),
      verifiedVersions: VERIFIED_PLAYBOT_VERSIONS,
      snapshotVerifiedVersions: SNAPSHOT_VERIFIED_PLAYBOT_VERSIONS,
    };
  }
  const buildIdentity = serverBuildIdentity();
  const installation = readJson(path.join(stateDir(), "installation.json"));
  return {
    server: `${SERVER_NAME}@${SERVER_VERSION}`,
    node: process.version,
    controllerRoot: controllerRoot(),
    stateDir: stateDir(),
    appDb: appDbPath(),
    codexDb: codexDbPath(),
    renderer,
    mcpServer,
    mcpServerChannels: detectedMcpServerChannelPrefix,
    buildIdentity,
    installation,
    chatCreation,
    playbotApp,
    hooks: installedHookStatus(),
    projects: projects.map((project) => ({ id: project.id, name: project.name, paths: [...projectPaths(project)] })),
    routes: loadRoutes().length,
  };
}

function readiness(diagnostics) {
  const controllerPresent = diagnostics.projects.some((project) => project.paths.includes(controllerRoot()));
  const expectedToolCount = toolDefinitions().length;
  const configuredSchemaVersion = diagnostics.mcpServer?.env?.PLAYBOT_LANES_SCHEMA_VERSION ?? null;
  const schemaVersion = diagnostics.installation?.schemaVersion ?? null;
  const buildIdentityMatches = diagnostics.installation?.reloadSucceeded === true
    && diagnostics.installation?.buildIdentity === diagnostics.buildIdentity;
  const ready = diagnostics.renderer
    && diagnostics.hooks.ready
    && diagnostics.mcpServer?.enabled === true
    && diagnostics.mcpServer?.error == null
    && diagnostics.mcpServer?.toolCount === expectedToolCount
    && configuredSchemaVersion === MCP_SCHEMA_VERSION
    && schemaVersion === MCP_SCHEMA_VERSION
    && buildIdentityMatches;
  return {
    ready,
    checks: {
      renderer: diagnostics.renderer,
      controllerPresent,
      hooks: diagnostics.hooks,
      mcpEnabled: diagnostics.mcpServer?.enabled === true,
      mcpError: diagnostics.mcpServer?.error ?? null,
      toolCount: diagnostics.mcpServer?.toolCount ?? null,
      expectedToolCount,
      configuredSchemaVersion,
      schemaVersion,
      expectedSchemaVersion: MCP_SCHEMA_VERSION,
      buildIdentity: diagnostics.buildIdentity,
      installedBuildIdentity: diagnostics.installation?.buildIdentity ?? null,
      buildIdentityMatches,
    },
  };
}

async function setup() {
  const initialDiagnostics = await doctor();
  const initial = readiness(initialDiagnostics);
  if (initial.ready) {
    return {
      ...initial,
      changed: false,
      installation: null,
      diagnostics: initialDiagnostics,
    };
  }
  const installation = await install();
  const diagnostics = await doctor();
  return {
    ...readiness(diagnostics),
    changed: true,
    installation,
    diagnostics,
  };
}

async function main() {
  const command = process.argv[2] ?? "serve";
  if (command === "help" || command === "--help" || command === "-h") return console.log(cliUsage());
  if (command === "churn-split") {
    // Reads `git status --porcelain -z` on stdin and prints one `churn` or `block` line per dirty path.
    // Tracked changes use the tracked-churn allowlist; untracked files count only inside Playbot's addon directory.
    let input = "";
    process.stdin.setEncoding("utf8");
    for await (const chunk of process.stdin) input += chunk;
    const fields = input.split("\0");
    const classify = (code, file) => (code === "??" ? file.startsWith(PLAYBOT_ADDON_PREFIX) : isTrackedPlaybotChurn(file)) ? "churn" : "block";
    for (let i = 0; i < fields.length; i += 1) {
      const entry = fields[i];
      if (entry.length < 4) continue;
      const code = entry.slice(0, 2);
      const file = entry.slice(3);
      if (/[RC]/.test(code)) {
        const orig = fields[++i] ?? "";
        console.log(`${classify(code, file) === "churn" && classify(code, orig) === "churn" ? "churn" : "block"}\t${file}`);
      } else console.log(`${classify(code, file)}\t${file}`);
    }
    return;
  }
  if (command === "serve") return serve();
  if (command === "call") return callFromCli(process.argv.slice(3));
  if (command === "install") return console.log(JSON.stringify(await install(), null, 2));
  if (command === "setup") {
    const result = await setup();
    console.log(JSON.stringify(result, null, 2));
    if (!result.ready) process.exitCode = 1;
    return;
  }
  if (command === "doctor") return console.log(JSON.stringify(await doctor(), null, 2));
  if (command === "tracked-churn-allowlist") return console.log(PLAYBOT_TRACKED_CHURN_PATHS.join("\n"));
  if (command === "lane-import") {
    if (process.argv.length !== 4) throw new Error("lane-import requires one arguments JSON object or - for stdin");
    const args = process.argv[3] === "-" ? await readStdinJson() : JSON.parse(process.argv[3]);
    const root = fs.realpathSync.native(process.cwd());
    const environment = () => ({ ...freshnessGitEnvironment(), GIT_OPTIONAL_LOCKS: "0" });
    const runGit = (directory, argv, options = {}) => git(directory, argv, { env: environment(), ...options });
    const identity = (request) => {
      const projects = topology().filter((project) => project.id === request.project);
      if (projects.length !== 1) throw new Error("lane-import requires one exact registered project id");
      const project = projects[0];
      const workspaces = project.workspaces.filter((workspace) => workspace.id === request.workspace && workspace.archiveState === "active");
      if (workspaces.length !== 1 || workspaces[0].kind !== "worktree") throw new Error("lane-import requires one exact active lane workspace id, not the main workspace");
      const workspace = workspaces[0];
      const coverage = workspaceRootCoverage(project, workspace);
      if (!coverage.complete) throw new Error(coverage.message);
      const roots = workspace.roots.filter((entry) => canonicalPath(entry.path) === root);
      if (roots.length !== 1) throw new Error("Run lane-import from the exact canonical registered lane root");
      const selected = roots[0];
      projectAwareWorkspaceRoot(project, selected, runGit);
      const matches = topology().flatMap((candidate) => candidate.workspaces.filter((item) => item.archiveState === "active").flatMap((item) => item.roots.filter((entry) => canonicalPath(entry.path) === root)));
      if (matches.length !== 1) throw new Error("Lane root has ambiguous Playbot ownership");
      return { project: project.id, workspace: workspace.id, root, registeredRoot: selected.path, registeredBranch: selected.branch };
    };
    const guards = () => {
      assertNoGitAncestryOverrides(root, runGit);
      if (runGit(root, ["rev-parse", "--is-shallow-repository"]).trim() !== "false") throw new Error("lane-import refuses shallow ancestry");
      if (gitIndexFlags(root).length) throw new Error("lane-import refuses hidden index flags");
      if (gitOperationState(root).length) throw new Error("lane-import refuses an in-progress Git operation");
    };
    const { laneImport } = await import("./fm-playbot-lane-import.mjs");
    console.log(JSON.stringify(await laneImport(args, { root, git: runGit, gitEnvironment: environment, identity, guards, addonProjects: () => playbotAddonProjects(root) }), null, 2));
    return;
  }
  if (command === "addon-guard") {
    const root = canonicalPath(git(process.cwd(), ["rev-parse", "--show-toplevel"]).trim());
    const expectedWorkspace = process.env.FM_PLAYBOT_EXPECTED_WORKSPACE;
    const expectedBranch = process.env.FM_PLAYBOT_EXPECTED_BRANCH;
    const matches = topology().flatMap((project) => project.workspaces
      .filter((workspace) => workspace.archiveState === "active"
        && (!expectedWorkspace || workspace.id === expectedWorkspace)
        && workspace.roots.some((entry) => canonicalPath(entry.path) === root
          && (!expectedBranch || entry.branch === expectedBranch))));
    if (matches.length !== 1) throw new Error("addon-guard requires one exact registered Playbot workspace in the current Git worktree");
    const verify = () => addonReadiness(root);
    const report = await verify();
    const result = await guardAddon({ root, report, operation: process.argv[3], args: process.argv.slice(4), git, indexFlags: gitIndexFlags(root), operations: gitOperationState(root), trackedChurn: isTrackedPlaybotChurn, verify });
    console.log(JSON.stringify(result, null, 2));
    return;
  }
  if (command === "lane-task-branch") {
    if (process.argv.length !== 4) throw new Error("lane-task-branch requires one lane metadata path");
    console.log(laneTaskBranch(process.argv[3]));
    return;
  }
  if (command === "supervision-poll") return await supervisionPoll(process.argv.slice(3));
  if (command === "channel-poll") {
    const argv = process.argv.slice(3);
    if (argv.length !== 4 || argv[0] !== "--state" || argv[2] !== "--task") throw new Error("channel-poll requires --state <state-dir> --task <task-id>");
    try { await channelWatchPoll(argv[1], argv[3]); }
    catch (error) { console.log(`check: Playbot channel watch ${argv[3]} failed: ${error instanceof Error ? error.message : String(error)}`); }
    return;
  }
  if (command === "board-lanes") {
    if (process.argv.length !== 4) throw new Error("board-lanes requires one state directory");
    return console.log(JSON.stringify(boardLanes(process.argv[3])));
  }
  if (command === "lane-task-state" || command === "lane-task-retirable") {
    const landedVia = process.argv[5] === "--landed-via" && command === "lane-task-retirable" && process.argv.length === 7
      ? process.argv[6] : null;
    if (![4, 5].includes(process.argv.length) && landedVia === null) throw new Error(`${command} requires a lane metadata path and optional state directory`);
    return laneTaskState(process.argv[3], command === "lane-task-retirable", process.argv[4], landedVia);
  }
  if (command === "lane-task-discard" || command === "lane-task-discard-check") {
    if (process.argv.length !== 8 || process.argv[3] !== "--force") throw new Error(`${command} requires --force, metadata, state, data, and authorization`);
    return await laneTaskDiscard(process.argv[4], process.argv[5], process.argv[6], process.argv[7], command === "lane-task-discard-check");
  }
  if (command === "hook-pretool") {
    try {
      recordCaller(await readStdinJson());
    } catch {
      // Hook transport is deliberately fail-open and silent.
    }
    return;
  }
  if (command === "hook-stop") {
    try {
      await processStop(await readStdinJson());
    } catch (error) {
      try {
        ensurePrivateDirs();
        atomicWriteJson(path.join(stateDir(), "last-hook-error.json"), {
          at: nowIso(),
          error: error instanceof Error ? error.message : String(error),
        });
      } catch {
        // A Stop hook must never block the worker from completing.
      }
    }
    return;
  }
  throw new Error(`Unknown command: ${command}`);
}

main().catch((error) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
});
