#!/usr/bin/env node
// The host's fetch fails in three ways, and the core must end each turn as
// the host said:
//
// - The host's own fetch throws before any response: the turn fails without
//   hanging, after one retry of the transport.
// - The host gives the status, pushes bytes, and its read fails, in one
//   synchronous run: the core reads the status and every pushed byte, then
//   the failure, as on WebAssembly (`sdk/wasm-runtime.js` `streamNext`). The
//   core's thread can read between two addon calls, and every order ends so.
//
// A cancel after such a run gives a result that depends on whether the core
// read before it, so `src/napi_fetch_state.zig` tests that case.
//
//   node sdk/tests/test-native-core-fetch-failure.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdirSync, mkdtempSync, realpathSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const MODEL = "native/test-model";
let timeoutId;
let fetchCalls = 0;
let catalogCalls = 0;
const agent = await createFxEngine({
  nativeAddon: addon,
  backend: "native",
  fetch(_url, init) {
    if (init.method === "GET") {
      catalogCalls += 1;
      return Response.json({ object: "list", data: [{ id: "native/test-model", type: "language" }] });
    }
    assert.equal(init.method, "POST");
    fetchCalls += 1;
    const error = new Error("host timeout");
    error.name = "AbortError";
    throw error;
  },
  apiKey: "native-core-fetch-failure-key",
  model: "native/test-model",
});

let closed = false;
try {
  const turn = agent.prompt("fail host fetch");
  const timeout = new Promise((_, reject) => {
    timeoutId = setTimeout(() => reject(new Error("native host-fetch failure hung")), 5000);
  });
  await assert.rejects(
    Promise.race([turn.result, timeout]),
    (error) => error.message !== "native host-fetch failure hung",
  );
  assert.equal(fetchCalls, 2, "an exhausted host transport must stop after one retry");
  assert.equal(catalogCalls, 1);
  assert.equal(await agent.close(), undefined);
  closed = true;
  console.log("native host-fetch failure passed: independent AbortError fails without hanging");
} finally {
  clearTimeout(timeoutId);
  if (!closed) await agent.close().catch(() => {});
}

// Runs one prompt on a core of its own. The host answers the prompt's model
// request with `answer(addon, core, handle)`, which calls the addon
// synchronously. Resolves with the reply text the core streamed and the
// prompt's answer.
async function promptAnsweredBy(answer) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-fetch-failure-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  const native = createRequire(import.meta.url)(addon);
  const core = native.createCore({ apiKey: "native-core-fetch-failure-key", model: MODEL, home, workspaceRoot: workspace, gatewayChatUrl: "http://127.0.0.1:9/chat" });
  let nextId = 1;
  let buffered = "";
  let text = "";
  let modelRequests = 0;
  const answers = new Map();
  const pump = () => {
    for (;;) {
      const drained = native.drainCore(core);
      if (drained.length === 0) break;
      buffered += drained.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const message = JSON.parse(line);
      if (message.id !== undefined && message.method === undefined) answers.set(message.id, message);
      const update = message.params?.update;
      if (message.method === "session/update" && update?.sessionUpdate === "agent_message_chunk") text += update.content?.text ?? "";
    }
    for (;;) {
      const taken = native.takeCoreFetch(core);
      if (!taken) break;
      const request = JSON.parse(taken.request.toString("utf8"));
      if (request.method === "GET") {
        native.startCoreFetchResponse(core, request.handle, 200);
        native.pushCoreFetchResponse(core, request.handle, Buffer.from(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })));
        native.finishCoreFetch(core, request.handle);
      } else {
        modelRequests += 1;
        answer(native, core, request.handle);
      }
    }
  };
  // The core writes a byte to its readiness socket when output or a fetch
  // waits, as `sdk/node.js` reads it; each byte runs the pump.
  const readyFd = native.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  const waiters = new Map();
  readySocket.on("data", () => {
    pump();
    for (const look of waiters.keys()) look();
  });
  readySocket.on("end", () => {
    for (const [look, label] of waiters) look(new Error(`the core ended before ${label}`));
  });
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const waitFor = (found, label) => new Promise((resolveWait, rejectWait) => {
    const look = (ended) => {
      const value = found();
      if (!value && !ended) return;
      waiters.delete(look);
      if (value) resolveWait(value);
      else rejectWait(ended);
    };
    waiters.set(look, label);
    pump();
    look();
  });
  const request = async (method, params) => {
    const id = nextId++;
    native.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`));
    return waitFor(() => answers.get(id), method);
  };
  try {
    assert.ok((await request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    const sessionId = (await request("session/new", { cwd: workspace, mcpServers: [] })).result.sessionId;
    const reply = await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "a reply whose read fails" }] });
    return { text, modelRequests, stopReason: reply.result?.stopReason ?? null, error: reply.error?.message ?? null };
  } finally {
    native.closeCore(core);
    native.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
    rmSync(root, { recursive: true, force: true });
  }
}

const sse = (delta) => Buffer.from(`data: ${JSON.stringify({ type: "text-delta", delta })}\n\n`);

const failed = await promptAnsweredBy((native, core, handle) => {
  native.startCoreFetchResponse(core, handle, 200);
  native.pushCoreFetchResponse(core, handle, sse("PART"));
  native.failCoreFetch(core, handle);
});
assert.deepEqual(failed, { text: "PART", modelRequests: 1, stopReason: null, error: "HostStreamFailed" },
  "a read that failed after its status and bytes must give the core both");
console.log("native host-fetch failure passed: a read that fails after the status and bytes keeps them");
