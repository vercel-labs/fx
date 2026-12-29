#!/usr/bin/env node
// Once the host calls `abort()`, `exited` has settled and the host may start
// another fx on the same stores, so a module that still runs reaches no host
// effect: no request, no workspace command or read, no session, sign-in,
// configuration, or prompt history write, no host tool call, no journal
// flush, no opened URL, and no clipboard copy. Each refused effect gets the
// status an abort gives it. The abort also closes steering: the module reads
// it as closed, and a later steer, handoff, or yield finds no running turn.
import { strict as assert } from "node:assert";
import { instantiate } from "../wasm-runtime.js";

const sleb = (value) => {
  const out = [];
  for (;;) {
    const byte = value & 0x7f;
    value >>= 7;
    if ((value === 0 && (byte & 0x40) === 0) || (value === -1 && (byte & 0x40) !== 0)) {
      out.push(byte);
      return out;
    }
    out.push(byte | 0x80);
  }
};
const uleb = (value) => {
  const out = [];
  do {
    let byte = value & 0x7f;
    value >>>= 7;
    if (value !== 0) byte |= 0x80;
    out.push(byte);
  } while (value !== 0);
  return out;
};
const name = (text) => {
  const bytes = [...new TextEncoder().encode(text)];
  return [...uleb(bytes.length), ...bytes];
};
const section = (id, body) => [id, ...uleb(body.length), ...body];
const vector = (items) => [...uleb(items.length), ...items.flat()];
const i32Type = 0x7f;
const i64Type = 0x7e;
const i32Params = (count) => Array(count).fill(i32Type);
const i32 = (value) => [0x41, ...sleb(value)];
const i64 = (value) => [0x42, ...sleb(value)];
const storeI32 = (address, value) => [...i32(address), ...i32(value), 0x36, 0x02, 0x00];
const loadI32 = (address) => [...i32(address), 0x28, 0x02, 0x00];
const funcType = (params) => [0x60, ...uleb(params.length), ...params, 1, i32Type];

const text = {
  method: { at: 16, value: "GET" },
  url: { at: 32, value: "https://example.invalid/after-abort" },
  command: { at: 96, value: "echo after-abort" },
  path: { at: 128, value: "/workspace/AGENTS.md" },
  session: { at: 160, value: "s1" },
  bytes: { at: 164, value: "x" },
  tool: { at: 168, value: "t" },
  args: { at: 172, value: "{}" },
  callId: { at: 176, value: "c" },
  configId: { at: 180, value: "theme" },
  configValue: { at: 188, value: "dark" },
  workspaceRoot: { at: 196, value: "/workspace" },
};
const span = (key) => [...i32(text[key].at), ...i32(new TextEncoder().encode(text[key].value).length)];
const statusOut = 256;
const responseBuffer = 512;
const workspaceOutput = 1024;
const execRecord = 1100;
const readRecord = 1140;
const revisionBuffer = 1200;
const revisionLength = 1270;
const results = 2048;
const handleSlot = 2200;
const stdoutIovec = 2300;

// The imports, in function index order, with their parameter types.
const imports = [
  ["wasi_snapshot_preview1", "fd_read", i32Params(4)],
  ["wasi_snapshot_preview1", "fd_write", i32Params(4)],
  ["fx", "fx_http_request", i32Params(11)],
  ["fx", "fx_http_stream_open", i32Params(8)],
  ["fx", "fx_http_stream_status", i32Params(2)],
  ["fx", "fx_workspace_exec", i32Params(6)],
  ["fx", "fx_workspace_read_file", i32Params(5)],
  ["fx", "fx_session_commit", i32Params(9)],
  ["fx", "fx_session_remove", i32Params(2)],
  ["fx", "fx_host_tool_call", i32Params(9)],
  ["fx", "fx_permission_ask", i32Params(2)],
  ["fx", "fx_oauth_session_commit", i32Params(7)],
  ["fx", "fx_oauth_session_remove", i32Params(2)],
  ["fx", "fx_config_set", i32Params(4)],
  ["fx", "fx_prompt_history_append", [i64Type, ...i32Params(4)]],
  ["fx", "fx_prompt_history_clear", i32Params(2)],
  ["fx", "fx_journal_flush", []],
  ["fx", "fx_open_url", i32Params(2)],
  ["fx", "fx_clipboard_copy", i32Params(2)],
  ["fx", "fx_steering_state", []],
  ["fx", "fx_steering_yield", []],
];
const call = (importName) => [0x10, imports.findIndex(([, entry]) => entry === importName)];

// Each effect, in the order `_start` calls it, with the code that pushes its
// arguments and calls it. The stream's status reads a handle that the open
// before it stored.
const effects = [
  ["http_request", [...span("method"), ...span("url"), ...i32(0), ...i32(0), ...i32(0), ...i32(0), ...i32(statusOut), ...i32(responseBuffer), ...i32(64), ...call("fx_http_request")]],
  ["stream_status", [...loadI32(handleSlot), ...i32(statusOut), ...call("fx_http_stream_status")]],
  ["workspace_exec", [...span("command"), ...i32(1000), ...i32(workspaceOutput), ...i32(64), ...i32(execRecord), ...call("fx_workspace_exec")]],
  ["workspace_read_file", [...span("path"), ...i32(workspaceOutput), ...i32(64), ...i32(readRecord), ...call("fx_workspace_read_file")]],
  ["session_commit", [...span("session"), ...span("bytes"), ...i32(0), ...i32(0), ...i32(revisionBuffer), ...i32(64), ...i32(revisionLength), ...call("fx_session_commit")]],
  ["session_remove", [...span("session"), ...call("fx_session_remove")]],
  ["host_tool_call", [...span("tool"), ...span("args"), ...i32(responseBuffer), ...i32(64), ...i32(statusOut), ...span("callId"), ...call("fx_host_tool_call")]],
  ["permission_ask", [...span("args"), ...call("fx_permission_ask")]],
  ["oauth_session_commit", [...span("bytes"), ...i32(0), ...i32(0), ...i32(revisionBuffer), ...i32(64), ...i32(revisionLength), ...call("fx_oauth_session_commit")]],
  ["oauth_session_remove", [...i32(0), ...i32(0), ...call("fx_oauth_session_remove")]],
  ["config_set", [...span("configId"), ...span("configValue"), ...call("fx_config_set")]],
  ["prompt_history_append", [...i64(1), ...span("workspaceRoot"), ...span("command"), ...call("fx_prompt_history_append")]],
  ["prompt_history_clear", [...span("workspaceRoot"), ...call("fx_prompt_history_clear")]],
  ["journal_flush", call("fx_journal_flush")],
  ["open_url", [...span("url"), ...call("fx_open_url")]],
  ["clipboard_copy", [...span("bytes"), ...call("fx_clipboard_copy")]],
  ["steering_state", call("fx_steering_state")],
  ["steering_yield", call("fx_steering_yield")],
];
const resultAt = (index, code) => [...i32(results + index * 4), ...code, 0x36, 0x02, 0x00];

// `_start` waits on stdin, then calls each host effect once, keeps each
// status, and writes the statuses to stdout as little-endian i32s.
function effectsModule() {
  const body = [
    0x00,
    ...i32(0), ...i32(0), ...i32(0), ...i32(8), ...call("fd_read"), 0x1a,
    ...i32(handleSlot), ...span("method"), ...span("url"), ...i32(0), ...i32(0), ...i32(0), ...i32(0), ...call("fx_http_stream_open"), 0x36, 0x02, 0x00,
    ...effects.flatMap(([, code], index) => resultAt(index, code)),
    ...storeI32(stdoutIovec, results),
    ...storeI32(stdoutIovec + 4, effects.length * 4),
    ...i32(1), ...i32(stdoutIovec), ...i32(1), ...i32(stdoutIovec + 8), ...call("fd_write"), 0x1a,
    0x0b,
  ];
  const signature = (params) => params.join(",");
  const types = [...new Set(imports.map(([, , params]) => signature(params)))];
  const startType = types.length;
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([...types.map((key) => funcType(key ? key.split(",").map(Number) : [])), [0x60, 0, 0]])),
    ...section(2, vector(imports.map(([module, entry, params]) => [...name(module), ...name(entry), 0x00, types.indexOf(signature(params))]))),
    ...section(3, vector([[startType]])),
    ...section(5, vector([[0x00, 1]])),
    ...section(7, vector([[...name("memory"), 0x02, 0x00], [...name("_start"), 0x00, imports.length]])),
    ...section(10, vector([[...uleb(body.length), ...body]])),
    ...section(11, vector(Object.values(text).map(({ at, value }) => {
      const bytes = [...new TextEncoder().encode(value)];
      return [0x00, ...i32(at), 0x0b, ...uleb(bytes.length), ...bytes];
    }))),
  ]);
}

// Runs the module with hosts that count each effect. `release` ends the
// module's wait on stdin; `respond` answers each request.
async function runEffects(release, respond = () => new Response("ok", { status: 200 })) {
  const calls = {
    fetch: 0, exec: 0, readFile: 0, commit: 0, remove: 0, hostTool: 0, permission: 0,
    oauthCommit: 0, oauthRemove: 0, configSet: 0, historyAppend: 0, historyClear: 0,
    journalFlush: 0, openUrl: 0, clipboard: 0,
  };
  let resolveStatuses;
  const statuses = new Promise((resolve) => { resolveStatuses = resolve; });
  const runtime = await instantiate({
    wasm: effectsModule(),
    env: {},
    fetch: async (_url, init) => {
      calls.fetch += 1;
      return respond(init, runtime);
    },
    workspace: {
      info: { version: 1, root: "/workspace", cwd: "/workspace", home: "/home/visitor", gitAvailable: false, ephemeral: true },
      permission: "allow-sandboxed",
      async exec() {
        calls.exec += 1;
        return { stdout: "", stderr: "", exitCode: 0 };
      },
      async readFile() {
        calls.readFile += 1;
        return "rules";
      },
    },
    sessionStore: {
      load: () => null,
      commit() {
        calls.commit += 1;
        return { revision: "r1" };
      },
      list: () => [],
      remove() { calls.remove += 1; },
    },
    hostToolExecutor: async () => {
      calls.hostTool += 1;
      return { content: "done", isError: false };
    },
    permissionAnswerer: () => { calls.permission += 1; return "allow_once"; },
    oauthSessionStore: {
      load: () => null,
      commit() {
        calls.oauthCommit += 1;
        return { revision: "o1" };
      },
      remove() {
        calls.oauthRemove += 1;
        return true;
      },
    },
    configStore: {
      get: () => null,
      set() { calls.configSet += 1; },
    },
    promptHistoryStore: {
      load: () => [],
      append() {
        calls.historyAppend += 1;
        return "appended";
      },
      clear() { calls.historyClear += 1; },
    },
    journalFlush() { calls.journalFlush += 1; },
    openUrl() {
      calls.openUrl += 1;
      return true;
    },
    clipboard: {
      writeText() { calls.clipboard += 1; },
    },
    stdout(chunk) {
      const view = new DataView(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      resolveStatuses(Object.fromEntries(effects.map(([effect], index) => [effect, view.getInt32(index * 4, true)])));
    },
  });
  release(runtime);
  let timer;
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error(`the module never wrote its statuses: calls=${JSON.stringify(calls)}`)), 5000);
  });
  try {
    return { calls, statuses: await Promise.race([statuses, deadline]), code: await runtime.exited };
  } finally {
    clearTimeout(timer);
  }
}

// The control: a prompt opens steering, the host asks for a handoff and a
// yield, and stdin gets a byte, so every effect reaches its host and steering
// reads open with both requests.
const live = await runEffects((runtime) => {
  runtime.openSteering();
  runtime.handOffSteering();
  runtime.requestYield();
  runtime.write("x");
});
assert.deepEqual(live.calls, {
  fetch: 2, exec: 1, readFile: 1, commit: 1, remove: 1, hostTool: 1, permission: 1,
  oauthCommit: 1, oauthRemove: 1, configSet: 1, historyAppend: 1, historyClear: 1,
  journalFlush: 1, openUrl: 1, clipboard: 1,
}, "a running module reaches every host effect");
assert.equal(live.statuses.workspace_exec, 0, "the live workspace command succeeds");
assert.deepEqual({
  session_commit: live.statuses.session_commit,
  session_remove: live.statuses.session_remove,
  oauth_session_commit: live.statuses.oauth_session_commit,
  oauth_session_remove: live.statuses.oauth_session_remove,
  config_set: live.statuses.config_set,
  prompt_history_append: live.statuses.prompt_history_append,
  prompt_history_clear: live.statuses.prompt_history_clear,
  journal_flush: live.statuses.journal_flush,
  open_url: live.statuses.open_url,
  clipboard_copy: live.statuses.clipboard_copy,
}, {
  session_commit: 0,
  session_remove: 0,
  oauth_session_commit: 0,
  oauth_session_remove: 0,
  config_set: 0,
  prompt_history_append: 0,
  prompt_history_clear: 0,
  journal_flush: 0,
  open_url: 1,
  clipboard_copy: 1,
}, "each live write, flush, open, and copy succeeds");
assert.equal(live.statuses.steering_state, 1, "the live module reads steering open, with nothing queued and a handoff waiting");
assert.equal(live.statuses.steering_yield, 1, "the live module reads the host's yield request");
assert.equal(live.code, 0, "the live module exits 0");

// abort() during a prompt closes stdin and steering, also after the host asked
// for a handoff and a yield, and the module, which still runs, calls each
// effect and reads steering. A prompt that opens steering after the abort
// opens nothing, and a second abort keeps the first one's error.
let afterAbort;
const firstAbort = new Error("the first abort's reason");
const aborted = await runEffects((runtime) => {
  runtime.openSteering();
  runtime.handOffSteering();
  runtime.requestYield();
  runtime.abort(firstAbort);
  runtime.abort(new Error("a later abort's reason"));
  runtime.abort();
  runtime.openSteering();
  let steer = "queued";
  try { runtime.steer("too late", "in_late"); } catch (error) { steer = error.message; }
  afterAbort = { steer, handoff: runtime.handOffSteering(), yield: runtime.requestYield(), error: runtime.error };
});
assert.equal(aborted.statuses.steering_state, -1, "the module reads steering closed after abort(); -1 is closed, 0 or more is open");
assert.equal(aborted.statuses.steering_yield, 0, "the module reads no yield request after abort()");
assert.deepEqual(afterAbort, { steer: "no prompt is running", handoff: false, yield: false, error: firstAbort }, "after abort() steering stays closed, also when a prompt opens it, and the first abort's error stays");
assert.equal(aborted.code, 130, "abort() settles exited with 130");
assert.deepEqual(aborted.calls, {
  fetch: 0, exec: 0, readFile: 0, commit: 0, remove: 0, hostTool: 0, permission: 0,
  oauthCommit: 0, oauthRemove: 0, configSet: 0, historyAppend: 0, historyClear: 0,
  journalFlush: 0, openUrl: 0, clipboard: 0,
}, `no host effect runs after abort(): ${JSON.stringify(aborted.statuses)}`);
assert.deepEqual(aborted.statuses, {
  http_request: -1,
  stream_status: -2,
  workspace_exec: -3,
  workspace_read_file: -3,
  session_commit: -1,
  session_remove: -1,
  host_tool_call: -2,
  permission_ask: -1,
  oauth_session_commit: -1,
  oauth_session_remove: -1,
  config_set: -1,
  prompt_history_append: -1,
  prompt_history_clear: -1,
  journal_flush: -1,
  open_url: 0,
  clipboard_copy: 0,
  steering_state: -1,
  steering_yield: 0,
}, "each refused effect gets the status an abort gives it, and steering reads closed");

// abort() closes steering and stdin before it stops the requests in flight,
// so an abort listener of a request finds no running turn: its steer is
// refused, its handoff and yield find no turn, it reads steering as closed,
// and a prompt it opens opens nothing.
let duringAbort = null;
let abortSent = false;
const listened = await runEffects((runtime) => {
  runtime.openSteering();
  runtime.write("x");
}, (init, runtime) => {
  init.signal.addEventListener("abort", () => {
    if (duringAbort) return;
    let steer = "queued";
    try { runtime.steer("during the abort", "in_during"); } catch (error) { steer = error.message; }
    const handoff = runtime.handOffSteering();
    const yieldRequested = runtime.requestYield();
    const steeringState = runtime.imports.fx.fx_steering_state();
    runtime.openSteering();
    duringAbort = { steer, handoff, yield: yieldRequested, steeringState, reopenedState: runtime.imports.fx.fx_steering_state() };
  });
  if (!abortSent) {
    abortSent = true;
    queueMicrotask(() => runtime.abort(new Error("abort with a request in flight")));
  }
  return new Promise((_, reject) => init.signal.addEventListener("abort", () => reject(init.signal.reason)));
});
assert.deepEqual(duringAbort, {
  steer: "no prompt is running",
  handoff: false,
  yield: false,
  steeringState: -1,
  reopenedState: -1,
}, "an abort listener finds steering closed, and reopening it opens nothing");
assert.equal(listened.code, 130, "the abort with a request in flight settles exited with 130");
assert.equal(listened.statuses.steering_state, -1, "the module reads steering closed after that abort");

// Every exit closes steering, as abort() does: here the runtime marks itself
// exited as a normal end or `proc_exit` does, while a prompt holds steering
// open with a handoff and a yield. A prompt after that opens nothing.
let afterExit;
const exitedEarly = await runEffects((runtime) => {
  runtime.openSteering();
  runtime.handOffSteering();
  runtime.requestYield();
  runtime.markExited(0);
  runtime.openSteering();
  let steer = "queued";
  try { runtime.steer("too late", "in_late"); } catch (error) { steer = error.message; }
  afterExit = { steer, handoff: runtime.handOffSteering(), yield: runtime.requestYield() };
  runtime.write("x");
});
assert.equal(exitedEarly.code, 0, "the exit keeps its code");
assert.equal(exitedEarly.statuses.steering_state, -1, "the module reads steering closed after the exit");
assert.equal(exitedEarly.statuses.steering_yield, 0, "the module reads no yield request after the exit");
assert.deepEqual(afterExit, { steer: "no prompt is running", handoff: false, yield: false }, "after the exit steering stays closed, also when a prompt opens it");

console.log("wasm abort effects passed: a running module reaches every host effect, and after abort() none runs, each gets an abort's status, steering reads closed after abort() or an exit, stays closed when a prompt opens it, and a second abort keeps the first error");
