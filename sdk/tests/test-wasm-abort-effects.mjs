#!/usr/bin/env node
// Once the host calls `abort()`, `exited` has settled and the host may start
// another fx on the same stores, so a module that still runs reaches no host
// effect: no request, no workspace command or read, no session save, and no
// host tool call. Each refused effect gets the status an abort gives it.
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
const i32 = (value) => [0x41, ...sleb(value)];
const storeI32 = (address, value) => [...i32(address), ...i32(value), 0x36, 0x02, 0x00];
const loadI32 = (address) => [...i32(address), 0x28, 0x02, 0x00];
const funcType = (params) => [0x60, ...uleb(params), ...Array(params).fill(0x7f), 1, 0x7f];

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
};
const span = (key) => [...i32(text[key].at), ...i32(new TextEncoder().encode(text[key].value).length)];
const statusOut = 256;
const responseBuffer = 512;
const workspaceOutput = 1024;
const execRecord = 1100;
const readRecord = 1140;
const revisionBuffer = 1200;
const revisionLength = 1270;
const handleSlot = 2080;
const results = 2048;
const effects = ["http_request", "stream_status", "workspace_exec", "workspace_read_file", "session_commit", "host_tool_call"];
const stdoutIovec = 2100;

// The imports, in function index order, with their parameter counts.
const imports = [
  ["wasi_snapshot_preview1", "fd_read", 4],
  ["wasi_snapshot_preview1", "fd_write", 4],
  ["fx", "fx_http_request", 11],
  ["fx", "fx_http_stream_open", 8],
  ["fx", "fx_http_stream_status", 2],
  ["fx", "fx_workspace_exec", 6],
  ["fx", "fx_workspace_read_file", 5],
  ["fx", "fx_session_commit", 9],
  ["fx", "fx_host_tool_call", 9],
];
const call = (importName) => [0x10, imports.findIndex(([, entry]) => entry === importName)];
const resultAt = (index, code) => [...i32(results + index * 4), ...code, 0x36, 0x02, 0x00];

// `_start` waits on stdin, then calls each host effect once, keeps each
// status, and writes the statuses to stdout as little-endian i32s.
function effectsModule() {
  const body = [
    0x00,
    ...i32(0), ...i32(0), ...i32(0), ...i32(8), ...call("fd_read"), 0x1a,
    ...resultAt(0, [...span("method"), ...span("url"), ...i32(0), ...i32(0), ...i32(0), ...i32(0), ...i32(statusOut), ...i32(responseBuffer), ...i32(64), ...call("fx_http_request")]),
    ...i32(handleSlot), ...span("method"), ...span("url"), ...i32(0), ...i32(0), ...i32(0), ...i32(0), ...call("fx_http_stream_open"), 0x36, 0x02, 0x00,
    ...resultAt(1, [...loadI32(handleSlot), ...i32(statusOut), ...call("fx_http_stream_status")]),
    ...resultAt(2, [...span("command"), ...i32(1000), ...i32(workspaceOutput), ...i32(64), ...i32(execRecord), ...call("fx_workspace_exec")]),
    ...resultAt(3, [...span("path"), ...i32(workspaceOutput), ...i32(64), ...i32(readRecord), ...call("fx_workspace_read_file")]),
    ...resultAt(4, [...span("session"), ...span("bytes"), ...i32(0), ...i32(0), ...i32(revisionBuffer), ...i32(64), ...i32(revisionLength), ...call("fx_session_commit")]),
    ...resultAt(5, [...span("tool"), ...span("args"), ...i32(responseBuffer), ...i32(64), ...i32(statusOut), ...span("callId"), ...call("fx_host_tool_call")]),
    ...storeI32(stdoutIovec, results),
    ...storeI32(stdoutIovec + 4, effects.length * 4),
    ...i32(1), ...i32(stdoutIovec), ...i32(1), ...i32(stdoutIovec + 8), ...call("fd_write"), 0x1a,
    0x0b,
  ];
  const types = [...new Set(imports.map(([, , params]) => params))];
  const startType = types.length;
  return new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    ...section(1, vector([...types.map(funcType), [0x60, 0, 0]])),
    ...section(2, vector(imports.map(([module, entry, params]) => [...name(module), ...name(entry), 0x00, types.indexOf(params)]))),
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
// module's wait on stdin.
async function runEffects(release) {
  const calls = { fetch: 0, exec: 0, readFile: 0, commit: 0, hostTool: 0 };
  let resolveStatuses;
  const statuses = new Promise((resolve) => { resolveStatuses = resolve; });
  const runtime = await instantiate({
    wasm: effectsModule(),
    env: {},
    fetch: async () => {
      calls.fetch += 1;
      return new Response("ok", { status: 200 });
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
      remove() {},
    },
    hostToolExecutor: async () => {
      calls.hostTool += 1;
      return { content: "done", isError: false };
    },
    stdout(chunk) {
      const view = new DataView(chunk.buffer, chunk.byteOffset, chunk.byteLength);
      resolveStatuses(Object.fromEntries(effects.map((effect, index) => [effect, view.getInt32(index * 4, true)])));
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

// The control: stdin gets a byte, so every effect reaches its host.
const live = await runEffects((runtime) => runtime.write("x"));
assert.deepEqual(live.calls, { fetch: 2, exec: 1, readFile: 1, commit: 1, hostTool: 1 }, "a running module reaches every host effect");
assert.equal(live.statuses.workspace_exec, 0, "the live workspace command succeeds");
assert.equal(live.statuses.session_commit, 0, "the live session save succeeds");
assert.equal(live.code, 0, "the live module exits 0");

// abort() closes stdin, and the module, which still runs, calls each effect.
const aborted = await runEffects((runtime) => runtime.abort());
assert.equal(aborted.code, 130, "abort() settles exited with 130");
assert.deepEqual(aborted.calls, { fetch: 0, exec: 0, readFile: 0, commit: 0, hostTool: 0 }, `no host effect runs after abort(): ${JSON.stringify(aborted.statuses)}`);
assert.deepEqual(aborted.statuses, {
  http_request: -1,
  stream_status: -2,
  workspace_exec: -3,
  workspace_read_file: -3,
  session_commit: -1,
  host_tool_call: -2,
}, "each refused effect gets the status an abort gives it");

console.log("wasm abort effects passed: a running module reaches every host effect, and after abort() none runs and each gets an abort's status");
