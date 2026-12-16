#!/usr/bin/env node
// libfx's in-process core keeps a turn the host cancelled cancelled: the
// core writes the turn's durable cancel mark to its session log, so after a
// kill of the host's process the next start ends the turn as cancelled and
// sends nothing (D108, `tests/tla/recovery/HeadlessClose.tla` CancelKept).
//
// One child process runs the native core, starts a prompt whose model
// request the host never answers, and cancels it with `session/cancel`. The
// core ends that request itself once it takes the cancel, so the turn's end,
// `turn_interrupted{reason: cancel}`, can reach the log before the cancel
// marker, which writes the mark off the reader's thread; either one keeps
// the cancel, and the marker writes no mark into a turn that already ended
// (`tests/tla/turn_cancel/TurnCancel.tla` ShownCancelKept). The parent kills
// that child with SIGKILL once the mark or that end is in the log. A second
// child is the next start: it loads the session and asks it to continue.
//
// The core's "cancelled" answer to the prompt comes only once the turn's own
// end, `turn_interrupted{reason: cancel}`, is synced to the log: an ACP prompt
// answer is the turn's last message, and the agent loop saves the end before
// it returns (`persistCancelledTurn` in `orchestrator.zig`). So a child holds
// the turn's model request after the cancel until the core has taken the
// cancel, which keeps the turn from ending, then lets it go. It reads the log
// in the same step that first sees the answer, and the parent kills it right
// after; the log must hold the turn's end, and the next start must again send
// nothing (D108).
//
// The cancel marker is the process's, shared by every engine in it. Two
// more cancelling children first create a second engine in the same
// process, one with a session of its own and one without, and destroy it
// after the cancelling engine opened its session: the destroyed engine's end
// must leave the session's cancel kept before the kill. That the marker
// itself keeps running is `cancel_marker.zig`'s test "a host's end while
// another host's session watches a cancel keeps the marker running and
// marking".
//
// On Linux a third child creates an engine with a session, which starts the
// cancel marker, then closes and destroys it: the host's process keeps no
// pipe of the engine's (`RULES.md` R3.9). The marker holds no descriptor, and
// the end of the engine's last session stops its task (`session_adapter.zig`
// test "the end of the session that watches a cancel stops the cancel marker
// it started").
//
//   node sdk/tests/test-native-core-cancel-mark.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { spawn } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, readlinkSync, realpathSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const MODEL = "native/test-model";
const STEP_MS = 10_000;

const [mode, ...rest] = process.argv.slice(2);
if (mode === "--cancel") await cancelChild(...rest);
else if (mode === "--answered") await answeredChild(...rest);
else if (mode === "--continue") await continueChild(...rest);
else if (mode === "--destroy") await destroyChild(...rest);
else await parent(resolve(mode || resolve(scriptDir, "../../zig-out/lib/libfx.node")));

function openCore(addonPath, home, workspace) {
  const addon = createRequire(import.meta.url)(addonPath);
  const core = addon.createCore({ apiKey: "cancel-mark-key", model: MODEL, home, workspaceRoot: workspace, gatewayChatUrl: "http://127.0.0.1:9/chat" });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const fetches = [];
  // Reads the core's output and takes its host fetches. A model catalog GET
  // gets one model; a model request is kept and never answered.
  const pump = () => {
    buffered += addon.drainCore(core).toString("utf8");
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const message = JSON.parse(line);
      if (message.id !== undefined && message.method === undefined) answers.set(message.id, message);
    }
    for (;;) {
      const taken = addon.takeCoreFetch(core);
      if (!taken) break;
      const request = JSON.parse(taken.request.toString("utf8"));
      if (request.method === "GET") {
        addon.startCoreFetchResponse(core, request.handle, 200);
        addon.pushCoreFetchResponse(core, request.handle, Buffer.from(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })));
        addon.finishCoreFetch(core, request.handle);
      } else fetches.push(request);
    }
  };
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const waitFor = async (ready, label) => {
    const deadline = Date.now() + STEP_MS;
    while (Date.now() < deadline) {
      pump();
      const value = ready();
      if (value) return value;
      await new Promise((resolveWait) => setTimeout(resolveWait, 2));
    }
    throw new Error(`timed out waiting for ${label}`);
  };
  const request = async (method, params) => {
    const id = nextId++;
    send({ id, method, params });
    return waitFor(() => answers.get(id), method);
  };
  return { addon, core, send, request, waitFor, answers, fetches, pump, nextId: () => nextId++ };
}

function logPathOf(home, sessionId) {
  return join(home, ".fx", "sessions", "v2", sessionId, "log.jsonl");
}

// `other` is "none", or the second engine to destroy first: "idle" opens no
// session, "session" opens one.
async function cancelChild(addonPath, home, workspace, other = "none") {
  const second = other === "none" ? null : openCore(addonPath, home, workspace);
  const fx = openCore(addonPath, home, workspace);
  assert.ok((await fx.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
  const sessionId = (await fx.request("session/new", { cwd: workspace, mcpServers: [] })).result.sessionId;
  if (second) {
    assert.ok((await second.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    if (other === "session") assert.ok((await second.request("session/new", { cwd: workspace, mcpServers: [] })).result.sessionId);
    second.addon.closeCore(second.core);
    second.addon.destroyCore(second.core);
  }
  console.log(JSON.stringify({ sessionId }));
  fx.send({ id: fx.nextId(), method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "a task the host cancels" }] } });
  await fx.waitFor(() => fx.fetches.length > 0, "the prompt's model request");
  fx.send({ method: "session/cancel", params: { sessionId } });
  console.log(JSON.stringify({ cancelled: true }));
  // The parent kills this process; until then the host never answers.
  for (;;) {
    fx.pump();
    await new Promise((resolveWait) => setTimeout(resolveWait, 2));
  }
}

async function answeredChild(addonPath, home, workspace) {
  const fx = openCore(addonPath, home, workspace);
  assert.ok((await fx.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
  const sessionId = (await fx.request("session/new", { cwd: workspace, mcpServers: [] })).result.sessionId;
  console.log(JSON.stringify({ sessionId }));
  const promptId = fx.nextId();
  fx.send({ id: promptId, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "a task the host cancels" }] } });
  await fx.waitFor(() => fx.fetches.length > 0, "the prompt's model request");
  const read = () => readFileSync(logPathOf(home, sessionId), "utf8");
  // The log is read in the same step that first sees the answer, so it holds
  // no line the core wrote after the answer.
  let seen = null;
  let held = true;
  const take = () => {
    if (!seen && fx.answers.has(promptId)) seen = { answer: fx.answers.get(promptId), log: read(), held };
    return seen;
  };
  // As the SDK's `turn.cancel()` does: the cancel, then the end of the host's
  // fetches. Between the two the host still holds the turn's model request,
  // so the turn cannot end. The core reads its input in order, so once it
  // answers a request sent after the cancel, it has taken the cancel and
  // written whatever it writes for it.
  fx.send({ method: "session/cancel", params: { sessionId } });
  const barrier = fx.nextId();
  fx.send({ id: barrier, method: "fx/after_cancel", params: {} });
  await fx.waitFor(() => {
    take();
    return fx.answers.get(barrier);
  }, "the answer to the request after the cancel");
  held = false;
  fx.addon.abortCoreFetch(fx.core);
  const { answer, log } = await fx.waitFor(take, "the prompt's answer");
  console.log(JSON.stringify({ stopReason: answer.result?.stopReason ?? null, error: answer.error?.message ?? null, held: seen.held, log }));
  // The parent kills this process; until then the host never answers.
  for (;;) {
    fx.pump();
    await new Promise((resolveWait) => setTimeout(resolveWait, 2));
  }
}

async function continueChild(addonPath, home, workspace, sessionId) {
  const fx = openCore(addonPath, home, workspace);
  try {
    assert.ok((await fx.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    const loaded = await fx.request("session/load", { sessionId, cwd: workspace, mcpServers: [] });
    assert.equal(loaded.error, undefined);
    const answer = await fx.request("session/prompt", { sessionId, prompt: [], _meta: { fx: { continueRecovery: true } } });
    fx.pump();
    console.log(JSON.stringify({ error: answer.error?.message ?? null, requests: fx.fetches.length }));
  } finally {
    fx.addon.closeCore(fx.core);
    fx.addon.destroyCore(fx.core);
  }
}

// This process's pipe descriptors, as "fd:pipe:[inode]": Linux only.
function pipeDescriptors() {
  const pipes = [];
  for (const fd of readdirSync("/proc/self/fd")) {
    let target = "";
    try {
      target = readlinkSync(`/proc/self/fd/${fd}`);
    } catch {
      continue;
    }
    if (target.startsWith("pipe:")) pipes.push(`${fd}:${target}`);
  }
  return pipes;
}

async function destroyChild(addonPath, home, workspace) {
  const before = pipeDescriptors();
  const fx = openCore(addonPath, home, workspace);
  assert.ok((await fx.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
  assert.ok((await fx.request("session/new", { cwd: workspace, mcpServers: [] })).result.sessionId);
  const open = pipeDescriptors().filter((pipe) => !before.includes(pipe));
  fx.addon.closeCore(fx.core);
  fx.addon.destroyCore(fx.core);
  const left = pipeDescriptors().filter((pipe) => !before.includes(pipe));
  console.log(JSON.stringify({ opened: open.length, left }));
}

function child(args, label) {
  const proc = spawn(process.execPath, [scriptPath, ...args], { stdio: ["ignore", "pipe", "inherit"], env: { ...process.env, FX_SOUND: "0" } });
  const lines = [];
  const waiters = new Set();
  let buffered = "";
  proc.stdout.on("data", (chunk) => {
    buffered += chunk.toString("utf8");
    const parts = buffered.split("\n");
    buffered = parts.pop();
    for (const part of parts) if (part) lines.push(JSON.parse(part));
    for (const waiter of waiters) waiter();
  });
  const exited = new Promise((resolveExit) => proc.on("exit", (code, signal) => resolveExit({ code, signal })));
  // Resolves with the first line `ready` takes, looking again on each
  // chunk the child writes; the timer only bounds the wait.
  const line = (ready) =>
    new Promise((resolveLine, rejectLine) => {
      const look = () => {
        const found = lines.find(ready);
        if (!found) return;
        clearTimeout(timer);
        waiters.delete(look);
        resolveLine(found);
      };
      const timer = setTimeout(() => {
        waiters.delete(look);
        rejectLine(new Error(`timed out waiting for ${label}`));
      }, STEP_MS);
      waiters.add(look);
      look();
    });
  return { proc, line, exited };
}

function kinds(log) {
  return log.split("\n").filter((line) => line.endsWith("}")).map((line) => JSON.parse(line).kind);
}

// The log's last turn: whether it is still open, and how it ended.
function lastTurn(log) {
  let open = false;
  let end = null;
  for (const line of log.split("\n")) {
    if (!line.endsWith("}")) continue;
    const record = JSON.parse(line);
    if (record.kind === "turn_started") {
      open = true;
      end = null;
    } else if (record.kind === "turn_committed") {
      open = false;
      end = "committed";
    } else if (record.kind === "turn_interrupted") {
      open = false;
      end = record.reason;
    }
  }
  return { open, end };
}

async function nextStartSendsNothing(addonPath, home, workspace, sessionId) {
  const next = child(["--continue", addonPath, home, workspace, sessionId], "the next start");
  const answer = await next.line((message) => "requests" in message);
  assert.equal((await next.exited).code, 0);
  assert.deepEqual(answer, { error: "No interrupted turn to resume", requests: 0 });
}

// The log keeps the turn's cancel: its mark, or its end as cancelled,
// whichever the core synced first.
function cancelKept(log) {
  return kinds(log).includes("turn_cancelling") || lastTurn(log).end === "cancel";
}

// A cancelling child, killed as soon as the log keeps the cancel; the next
// start ends the turn as cancelled and sends nothing.
async function killedCancelEndsCancelled(addonPath, home, workspace, other) {
  const label = other === "none" ? "" : ` after a second engine (${other}) was destroyed`;
  const first = child(["--cancel", addonPath, home, workspace, other], `the cancelling core${label}`);
  const { sessionId } = await first.line((message) => message.sessionId);
  await first.line((message) => message.cancelled);
  const logPath = logPathOf(home, sessionId);
  const read = () => (existsSync(logPath) ? readFileSync(logPath, "utf8") : "");
  const deadline = Date.now() + STEP_MS;
  while (!cancelKept(read()) && Date.now() < deadline) await new Promise((resolveWait) => setTimeout(resolveWait, 1));
  first.proc.kill("SIGKILL");
  assert.equal((await first.exited).signal, "SIGKILL");
  assert.ok(cancelKept(read()), `the core kept no cancel, neither its mark nor the turn's cancelled end${label}; log: ${kinds(read()).join(",")}`);
  await nextStartSendsNothing(addonPath, home, workspace, sessionId);
  const ends = read().split("\n").filter((line) => line.includes('"kind":"turn_interrupted"')).map((line) => JSON.parse(line).reason);
  assert.equal(ends.at(-1), "cancel");
}

async function parent(addonPath) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-cancel-mark-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  try {
    await killedCancelEndsCancelled(addonPath, home, workspace, "none");
    console.log("native core cancel mark passed: a killed host's cancelled turn ends cancelled and the next start sends nothing");
    for (const other of ["idle", "session"]) {
      const otherHome = join(root, `${other}-engine-home`);
      mkdirSync(join(otherHome, ".fx"), { recursive: true });
      await killedCancelEndsCancelled(addonPath, otherHome, workspace, other);
    }
    console.log("native core shared marker passed: a destroyed second engine, with or without a session, leaves the open session's cancel kept");

    const answeredHome = join(root, "answered-home");
    mkdirSync(join(answeredHome, ".fx"), { recursive: true });
    const answered = child(["--answered", addonPath, answeredHome, workspace], "the answered core");
    const answeredSession = (await answered.line((message) => message.sessionId)).sessionId;
    const seen = await answered.line((message) => "stopReason" in message);
    answered.proc.kill("SIGKILL");
    assert.equal((await answered.exited).signal, "SIGKILL");
    assert.deepEqual({ stopReason: seen.stopReason, error: seen.error }, { stopReason: "cancelled", error: null });
    const heldNote = seen.held ? ", while the host still held the turn's model request" : "";
    assert.deepEqual(lastTurn(seen.log), { open: false, end: "cancel" }, `the core said cancelled before the turn's end was in its log${heldNote}`);
    await nextStartSendsNothing(addonPath, answeredHome, workspace, answeredSession);
    console.log("native core cancel answer passed: the turn's end is in the log when the core says cancelled, and the next start sends nothing");

    if (process.platform === "linux") {
      const destroyed = child(["--destroy", addonPath, home, workspace], "the destroyed engine");
      const pipes = await destroyed.line((message) => "left" in message);
      assert.equal((await destroyed.exited).code, 0);
      assert.deepEqual(pipes.left, [], `the destroyed engine left pipe descriptors open, of ${pipes.opened} it opened`);
      console.log("native core destroy passed: the destroyed engine keeps no pipe");
    } else {
      console.log("native core destroy skipped: it reads /proc/self/fd");
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}
