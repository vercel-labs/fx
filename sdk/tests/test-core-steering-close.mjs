#!/usr/bin/env node
// fx-core.wasm runs on the host's one thread, so while a host tool runs it
// reads no ACP message: the host's steering state is how it learns that the
// host stopped the turn. Here the host closes steering while the turn's first
// tool runs, and the tool still finishes with an ordinary result. The next
// request's pre-open pulse (`pulseHostSteering`) then cancels the turn
// (`cancelOnHostSteeringClosed`), and `openPost` refuses to open it
// (`refuseOnceCancelled`), so the host opens no second model request, the
// gateway gets none, and the turn ends as a cancel. A host that calls
// `abort()` instead, as the engine does when it cannot handle a message from
// the core, closes steering the same way: a later steer is refused, and the
// module, which still runs, reads steering as closed and stops its turn.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { supportsJspi } from "../node.js";
import { createFxEngine } from "../fx-sdk.js";
import { wasmRuntimeFactory } from "../wasm-runtime.js";

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
const encoder = new TextEncoder();

function sse(events) {
  return new Response(
    encoder.encode(`${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`),
    { status: 200, headers: { "content-type": "text/event-stream" } },
  );
}

async function withTimeout(promise, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 10000);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

// The fake gateway answers the first model request with one call of the
// `work` tool, and every later one with text.
const modelRequests = [];
async function fetch(_input, init = {}) {
  if ((init.method ?? "GET") === "GET") {
    return new Response('{"object":"list","data":[]}', { status: 200, headers: { "content-type": "application/json" } });
  }
  modelRequests.push(typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body));
  if (modelRequests.length > 1) {
    return sse([
      { type: "text-delta", id: "answer", delta: `REPLY_${modelRequests.length}` },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ]);
  }
  return sse([
    { type: "tool-call", toolCallId: "work_1", toolName: "work", input: {} },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

// Counts each model request the core opens through the host. A request the
// core opens and then closes before it yields never reaches a fetch, so the
// count is taken at the host import itself.
let streamOpens = 0;
// Once the host aborts, every read of its steering state the core makes.
let readsAfterAbort = null;
const instantiateModule = WebAssembly.instantiate;
WebAssembly.instantiate = (module, imports) => {
  const open = imports?.fx?.fx_http_stream_open;
  if (typeof open === "function") {
    imports.fx.fx_http_stream_open = (...args) => {
      streamOpens += 1;
      return open(...args);
    };
  }
  const steeringState = imports?.fx?.fx_steering_state;
  if (typeof steeringState === "function") {
    imports.fx.fx_steering_state = () => {
      const state = steeringState();
      readsAfterAbort?.push(state);
      return state;
    };
  }
  return instantiateModule.call(WebAssembly, module, imports);
};
// Settles when the last module started returns from `_start` or throws.
let moduleRun = null;
const promisingExport = WebAssembly.promising;
WebAssembly.promising = (exported) => {
  const run = promisingExport.call(WebAssembly, exported);
  return (...args) => {
    const started = run(...args);
    moduleRun = started.then(() => "returned", (error) => `threw ${error}`);
    return started;
  };
};

let runtime;
const tool = { calls: 0, signalAborted: false };
const agent = await createFxEngine({
  apiKey: "steering-close-key",
  model: "steering/model",
  fetch,
  runtimeFactory: async (options) => (runtime = await wasmRuntimeFactory(wasm)(options)),
  tools: [{
    name: "work",
    description: "Work until the host stops the turn",
    inputSchema: { type: "object", properties: {} },
    async execute(_input, { signal }) {
      tool.calls += 1;
      // The host stops the turn by closing steering while the tool runs, and
      // the tool still finishes with an ordinary result.
      runtime.closeSteering();
      await new Promise((resolveTick) => setTimeout(resolveTick, 0));
      tool.signalAborted = signal.aborted;
      return "WORK_DONE";
    },
  }],
});

try {
  const turn = agent.prompt("do the work");
  const drain = (async () => { for await (const _event of turn) {} })();
  const [result] = await withTimeout(Promise.all([turn.result, drain]), "the turn whose steering closed");
  assert.equal(tool.calls, 1, "the turn's tool ran once");
  assert.equal(tool.signalAborted, false, "the tool was not cancelled, so its result was an ordinary one");
  assert.equal(modelRequests.length, 1, "no model request follows once the host closed steering");
  assert.equal(streamOpens, 1, "the core opens no second request through the host once steering closed");
  assert.equal(result.stopReason, "cancelled", "the turn whose steering closed ends as a cancel");

  // The session goes on: the next prompt reaches the model.
  const next = agent.prompt("go on");
  let text = "";
  await withTimeout((async () => { for await (const event of next) if (event.type === "text_delta") text += event.delta; })(), "the next prompt");
  assert.equal((await next.result).stopReason, "end_turn");
  assert.equal(text, "REPLY_2");
  assert.equal(modelRequests.length, 2);
  assert.equal(streamOpens, 2);
  console.log("core steering close passed: steering closed during a tool, no second model request, stopReason=cancelled, the next prompt answered");
} finally {
  await withTimeout(agent.close().catch(() => {}), "close");
}

// The host aborts the runtime while the turn's first tool runs, and the tool
// still finishes with an ordinary result. The module still runs: its next
// pulse reads the host's steering as closed and cancels the turn, so it opens
// no request after the abort and its run ends.
modelRequests.length = 0;
streamOpens = 0;
const abortError = new Error("the host gave up on the core");
const abortTool = { calls: 0 };
let abortRuntime;
let abortTurn;
let lateSteer;
const aborting = await createFxEngine({
  apiKey: "steering-close-key",
  model: "steering/model",
  fetch,
  runtimeFactory: async (options) => (abortRuntime = await wasmRuntimeFactory(wasm)(options)),
  tools: [{
    name: "work",
    description: "Work until the host aborts",
    inputSchema: { type: "object", properties: {} },
    async execute() {
      abortTool.calls += 1;
      readsAfterAbort = [];
      abortRuntime.abort(abortError);
      // A steer sent after the abort, before the engine sees the core exit,
      // is refused, not taken and lost.
      lateSteer = abortTurn.steer("too late");
      lateSteer.catch(() => {});
      await new Promise((resolveTick) => setTimeout(resolveTick, 0));
      return "WORK_DONE";
    },
  }],
});
const abortedRun = moduleRun;

try {
  abortTurn = aborting.prompt("do the work");
  const drain = (async () => { try { for await (const _event of abortTurn) {} } catch {} })();
  const failure = await withTimeout(abortTurn.result.then(() => null, (error) => error), "the aborted turn");
  await drain;
  assert.equal(failure, abortError, "the aborted turn fails with the abort's error");
  assert.equal(abortTool.calls, 1, "the turn's tool ran once");
  await assert.rejects(lateSteer, /no prompt is running/, "a steer after the abort is refused");
  assert.equal(abortRuntime.handOffSteering(), false, "a handoff after the abort finds no running turn");
  assert.equal(abortRuntime.requestYield(), false, "a yield after the abort finds no running turn");
  let timer;
  const ended = await Promise.race([
    abortedRun,
    new Promise((resolveWait) => { timer = setTimeout(() => resolveWait(null), 10000); }),
  ]);
  clearTimeout(timer);
  assert.ok(ended, `the module still ran 10 s after abort(): stream opens ${streamOpens}, steering reads ${JSON.stringify(readsAfterAbort)}`);
  assert.ok(readsAfterAbort.length > 0, "the core read its host's steering after the abort");
  assert.deepEqual([...new Set(readsAfterAbort)], [-1], "the core read steering as closed after the abort");
  assert.equal(streamOpens, 1, "the core opens no request after the abort");
  assert.equal(modelRequests.length, 1, "no model request follows the abort");
  console.log(`core steering abort passed: abort() during a tool closed steering, a later steer was refused, the core read steering as closed ${readsAfterAbort.length} times, opened no request, and its run ${ended}`);
} finally {
  await withTimeout(aborting.close().catch(() => {}), "close the aborted agent");
}
