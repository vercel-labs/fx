#!/usr/bin/env node
// libfx's in-process core keeps a turn the host cancelled cancelled: the
// core writes the turn's durable cancel mark to its session log, so after a
// kill of the host's process the next start ends the turn as cancelled and
// sends nothing (D108, `tests/tla/recovery/HeadlessClose.tla` CancelKept).
//
// One child process runs the native core, starts a prompt whose model
// request the host never answers, and cancels it with `session/cancel`. The
// parent kills that child with SIGKILL once the mark is in the log. A second
// child is the next start: it loads the session and asks it to continue.
//
// On Linux a third child creates an engine with a session, which starts the
// cancel marker, then closes and destroys it: the marker's task ends with the
// engine's last session store and closes its wake pipe, so the host's process
// keeps no pipe of the engine's (`RULES.md` R3.9).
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
  return { addon, core, send, request, waitFor, fetches, pump, nextId: () => nextId++ };
}

async function cancelChild(addonPath, home, workspace) {
  const fx = openCore(addonPath, home, workspace);
  assert.ok((await fx.request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
  const sessionId = (await fx.request("session/new", { cwd: workspace, mcpServers: [] })).result.sessionId;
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

async function parent(addonPath) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-cancel-mark-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  try {
    const first = child(["--cancel", addonPath, home, workspace], "the cancelling core");
    const { sessionId } = await first.line((message) => message.sessionId);
    await first.line((message) => message.cancelled);
    const logPath = join(home, ".fx", "sessions", "v2", sessionId, "log.jsonl");
    const read = () => (existsSync(logPath) ? readFileSync(logPath, "utf8") : "");
    // Killed as soon as the mark is in the log.
    const deadline = Date.now() + STEP_MS;
    while (!kinds(read()).includes("turn_cancelling") && Date.now() < deadline) await new Promise((resolveWait) => setTimeout(resolveWait, 1));
    first.proc.kill("SIGKILL");
    assert.equal((await first.exited).signal, "SIGKILL");
    assert.ok(kinds(read()).includes("turn_cancelling"), "the core wrote no cancel mark");

    const next = child(["--continue", addonPath, home, workspace, sessionId], "the next start");
    const answer = await next.line((message) => "requests" in message);
    assert.equal((await next.exited).code, 0);
    assert.deepEqual(answer, { error: "No interrupted turn to resume", requests: 0 });
    const ends = read().split("\n").filter((line) => line.includes('"kind":"turn_interrupted"')).map((line) => JSON.parse(line).reason);
    assert.equal(ends.at(-1), "cancel");
    console.log("native core cancel mark passed: a killed host's cancelled turn ends cancelled and the next start sends nothing");

    if (process.platform === "linux") {
      const destroyed = child(["--destroy", addonPath, home, workspace], "the destroyed engine");
      const pipes = await destroyed.line((message) => "left" in message);
      assert.equal((await destroyed.exited).code, 0);
      // The session started the marker, whose wake pipe is among them.
      assert.ok(pipes.opened >= 2, `the engine opened ${pipes.opened} pipe descriptors`);
      assert.deepEqual(pipes.left, [], "the destroyed engine left pipe descriptors open");
      console.log("native core destroy passed: the cancel marker ends with the engine and keeps no pipe");
    } else {
      console.log("native core destroy skipped: it reads /proc/self/fd");
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
}
