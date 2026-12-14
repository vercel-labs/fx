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
// The last module's own steering state, which the test reads without the
// core, and that state each time the core closed its steering itself.
let hostSteeringState = null;
let coreCloseStates = null;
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
    hostSteeringState = steeringState;
    imports.fx.fx_steering_state = () => {
      const state = steeringState();
      readsAfterAbort?.push(state);
      return state;
    };
  }
  const steeringClose = imports?.fx?.fx_steering_close;
  if (typeof steeringClose === "function" && typeof steeringState === "function") {
    imports.fx.fx_steering_close = () => {
      coreCloseStates?.push(steeringState());
      return steeringClose();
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

// A steer the host queued before its steering closed never reaches the model:
// the closed turn takes nothing, and the turn's end hands the steer back
// (`tests/tla/sdk/DurableSteer.tla` Cancel, HandBack, NothingLost), so its
// promise rejects, with or without a journal. With a journal, the journal
// never says the turn accepted it, so a durable session runs it next. Each
// way the host closes steering runs while the turn's tool runs, so the steer
// waits in the host's queue, and so does the core's own exit (`exit`, through
// `markExited`, which `proc_exit` and a module that throws call). An exit
// ends the turn first, so its end hands the steer back before the engine
// fails what still waits with the exit's error. The core closes steering
// itself only as a turn ends with nothing queued, so its close never drops a
// steer.
const queuedSteerText = "QUEUED_STEER_NEVER_SENT";

function memoryJournal() {
  const events = [];
  return {
    events,
    async load() { return { journal: [] }; },
    async append({ data }) {
      events.push(...JSON.parse(new TextDecoder().decode(data)).events);
      return { cursor: String(events.length) };
    },
  };
}

async function queuedSteerThroughClose(close, journaled) {
  const label = `${close} ${journaled ? "with" : "without"} a journal`;
  modelRequests.length = 0;
  streamOpens = 0;
  coreCloseStates = [];
  const journal = journaled ? memoryJournal() : null;
  const id = `queued-${close}-${journaled ? "journal" : "plain"}`;
  const closeError = new Error(`the host gave up on the core (${label})`);
  let closingRuntime;
  let turn;
  let steer;
  let queuedAtClose = null;
  let stateAfterClose = null;
  const agent = await createFxEngine({
    apiKey: "steering-close-key",
    model: "steering/model",
    fetch,
    ...(journal ? { persistence: journal } : {}),
    runtimeFactory: async (options) => (closingRuntime = await wasmRuntimeFactory(wasm)(options)),
    tools: [{
      name: "work",
      description: "Work while a steer waits and the host closes steering",
      inputSchema: { type: "object", properties: {} },
      async execute() {
        steer = turn.steer(queuedSteerText, id);
        steer.catch(() => {});
        queuedAtClose = hostSteeringState();
        if (close === "cancel") turn.cancel();
        else if (close === "closeSteering") closingRuntime.closeSteering();
        else if (close === "closeStdin") closingRuntime.closeStdin();
        else if (close === "exit") closingRuntime.markExited(1);
        else closingRuntime.abort(closeError);
        stateAfterClose = hostSteeringState();
        return "WORK_DONE";
      },
    }],
  });
  try {
    turn = agent.prompt("do the work");
    const events = [];
    const drain = (async () => { try { for await (const event of turn) events.push(event); } catch {} })();
    const ended = await withTimeout(turn.result.then((value) => value.stopReason, (error) => error), `the turn (${label})`);
    await drain;
    assert.equal(queuedAtClose, 2, `the steer waited in the host's queue as steering closed (${label})`);
    assert.equal(stateAfterClose, -1, `steering reads closed at once, before the engine reacts (${label})`);
    if (close === "exit") {
      assert.match(String(ended?.message), /fx-core exited with code 1/, `the turn fails with the exit's error (${label})`);
    } else {
      assert.equal(ended, close === "abort" ? closeError : "cancelled", `how the turn ended (${label})`);
    }
    await withTimeout(
      assert.rejects(steer, /the turn ended before it took the steer/, `the steer is handed back (${label})`),
      `the steer's hand-back (${label})`,
    );
    if (journaled) {
      assert.ok(
        !journal.events.some((event) => event.type === "input_accepted" && event.data?.id === id),
        `the journal never says the turn accepted the steer (${label})`,
      );
      assert.ok(
        !journal.events.some((event) => (event.inputs ?? []).includes(id)),
        `no progress places the steer (${label})`,
      );
    }
    assert.ok(!events.some((event) => event.type === "user_message"), `no steer joined the closed turn (${label})`);
    assert.ok(modelRequests.every((body) => !body.includes(queuedSteerText)), `no model request carries the steer (${label})`);
    if (close === "cancel" || close === "closeSteering") {
      const next = agent.prompt("go on");
      await withTimeout((async () => { for await (const _event of next) {} })(), `the next prompt (${label})`);
      assert.equal((await next.result).stopReason, "end_turn", `the next prompt answers (${label})`);
      assert.equal(modelRequests.length, 2, `only the next prompt's request follows the close (${label})`);
      assert.ok(!modelRequests[1].includes(queuedSteerText), `the next prompt does not carry the steer (${label})`);
      assert.ok(coreCloseStates.length > 0, `the next prompt's end closed its steering (${label})`);
    } else {
      assert.equal(modelRequests.length, 1, `no model request follows the close (${label})`);
    }
    assert.ok(
      coreCloseStates.every((state) => state === 0),
      `the core closed its steering only with nothing queued (${label}): ${JSON.stringify(coreCloseStates)}`,
    );
  } finally {
    await withTimeout(agent.close().catch(() => {}), `close (${label})`);
  }
}

const closePaths = ["cancel", "closeSteering", "closeStdin", "abort", "exit"];
for (const journaled of [true, false]) {
  for (const close of closePaths) await queuedSteerThroughClose(close, journaled);
}
console.log(`core steering hand-back passed: a steer queued before ${closePaths.join(", ")} was handed back with or without a journal, never reached the model or the next prompt, and was never accepted`);

// Steering closed, and the turn has not ended yet: the steer still waits in
// the host's queue, so `withdraw()` takes it back as one the model never saw,
// and the steer settles as withdrawn.
async function withdrawnAfterClose(close, journaled) {
  const label = `withdraw after ${close} ${journaled ? "with" : "without"} a journal`;
  modelRequests.length = 0;
  const journal = journaled ? memoryJournal() : null;
  const id = `withdrawn-${close}-${journaled ? "journal" : "plain"}`;
  let closingRuntime;
  let turn;
  let steer;
  let withdrawal = null;
  const agent = await createFxEngine({
    apiKey: "steering-close-key",
    model: "steering/model",
    fetch,
    ...(journal ? { persistence: journal } : {}),
    runtimeFactory: async (options) => (closingRuntime = await wasmRuntimeFactory(wasm)(options)),
    tools: [{
      name: "work",
      description: "Work while a steer waits, then close steering and take the steer back",
      inputSchema: { type: "object", properties: {} },
      async execute() {
        steer = turn.steer(queuedSteerText, id);
        steer.catch(() => {});
        if (close === "cancel") turn.cancel();
        else closingRuntime.closeSteering();
        withdrawal = await turn.withdraw(id);
        return "WORK_DONE";
      },
    }],
  });
  try {
    turn = agent.prompt("do the work");
    const drain = (async () => { try { for await (const _event of turn) {} } catch {} })();
    await withTimeout(turn.result.catch(() => {}), `the turn (${label})`);
    await drain;
    assert.equal(withdrawal, "withdrawn", `the model never saw the steer (${label})`);
    assert.deepEqual(await withTimeout(steer, `the withdrawn steer (${label})`), { id, withdrawn: true }, `the steer settles as withdrawn (${label})`);
    assert.ok(modelRequests.every((body) => !body.includes(queuedSteerText)), `no model request carries the steer (${label})`);
    if (journal) {
      assert.ok(!journal.events.some((event) => event.type === "input_accepted" && event.data?.id === id), `the journal never says the turn accepted it (${label})`);
    }
  } finally {
    await withTimeout(agent.close().catch(() => {}), `close (${label})`);
  }
}

for (const journaled of [true, false]) {
  for (const close of ["cancel", "closeSteering"]) await withdrawnAfterClose(close, journaled);
}
console.log("core steering withdraw after close passed: a steer withdrawn after steering closed, before the turn ended, settled as withdrawn and never reached the model");

// The core takes a steer queued while the tool ran, and exits before the
// journal stores that it accepted it: here the core's message with
// `input_accepted` never reaches the engine, and nothing more does. The turn
// took the steer, so its end hands nothing back; once the turn and the
// journal end, the steer's wait for its acceptance fails with the exit's
// error instead of waiting forever.
{
  const label = "exit between the take and its acceptance";
  modelRequests.length = 0;
  const journal = memoryJournal();
  const id = "taken-then-exit";
  let dyingRuntime;
  let turn;
  let steer;
  let acceptDropped = false;
  let takeSeen = false;
  const agent = await createFxEngine({
    apiKey: "steering-close-key",
    model: "steering/model",
    fetch,
    persistence: journal,
    runtimeFactory: async (options) => {
      dyingRuntime = await wasmRuntimeFactory(wasm)(options);
      const setLineHandler = dyingRuntime.setLineHandler.bind(dyingRuntime);
      dyingRuntime.setLineHandler = (handler) => setLineHandler((message, size) => {
        if (dyingRuntime.exitCode !== null) return undefined;
        const events = message.method === "libfx/journal_append" ? message.params?.events ?? [] : [];
        let handled;
        if (events.some((event) => event.type === "input_accepted" && event.data?.id === id)) acceptDropped = true;
        else {
          handled = handler(message, size);
          if (message.params?.update?._meta?.fx?.steering?.inputId === id) takeSeen = true;
        }
        if (acceptDropped && takeSeen) dyingRuntime.markExited(1);
        return handled;
      });
      return dyingRuntime;
    },
    tools: [{
      name: "work",
      description: "Work while a steer waits for the next boundary",
      inputSchema: { type: "object", properties: {} },
      async execute() {
        steer = turn.steer(queuedSteerText, id);
        steer.catch(() => {});
        return "WORK_DONE";
      },
    }],
  });
  try {
    turn = agent.prompt("do the work");
    const drain = (async () => { try { for await (const _event of turn) {} } catch {} })();
    const ended = await withTimeout(turn.result.then(() => "ended", (error) => error), `the turn (${label})`);
    await drain;
    assert.ok(takeSeen && acceptDropped, `the core took the steer and exited before its acceptance was stored (${label})`);
    assert.match(String(ended?.message), /fx-core exited with code 1/, `the turn fails with the exit's error (${label})`);
    await withTimeout(
      assert.rejects(steer, /fx-core exited with code 1/, `the steer fails with the exit's error (${label})`),
      `the steer after the exit (${label})`,
    );
    assert.ok(!journal.events.some((event) => event.type === "input_accepted" && event.data?.id === id), `the journal never says the turn accepted the steer (${label})`);
    console.log("core steering exit after a take passed: a steer the core took before it exited, with its acceptance never stored, failed with the exit's error");
  } finally {
    await withTimeout(agent.close().catch(() => {}), `close (${label})`);
  }
}

// The host hands the session off as the core takes a steer queued while the
// tool ran: the core's message with `input_accepted` reaches the engine after
// the handoff, so no journal stores it, and the core names the steer it took
// right after. The steer fails with the handoff's error instead of waiting
// forever for an acceptance no journal will store.
{
  const label = "handoff between the acceptance and the take";
  modelRequests.length = 0;
  const journal = memoryJournal();
  const id = "taken-then-handoff";
  let turn;
  let steer;
  let handedOffAtAccept = false;
  let takeSeen = false;
  const agent = await createFxEngine({
    apiKey: "steering-close-key",
    model: "steering/model",
    fetch,
    persistence: journal,
    runtimeFactory: async (options) => {
      const handingOff = await wasmRuntimeFactory(wasm)(options);
      const setLineHandler = handingOff.setLineHandler.bind(handingOff);
      handingOff.setLineHandler = (handler) => setLineHandler((message, size) => {
        const events = message.method === "libfx/journal_append" ? message.params?.events ?? [] : [];
        if (!handedOffAtAccept && events.some((event) => event.type === "input_accepted" && event.data?.id === id)) {
          handedOffAtAccept = true;
          turn.cancel({ reason: "handoff" });
        }
        if (message.params?.update?._meta?.fx?.steering?.inputId === id) takeSeen = true;
        return handler(message, size);
      });
      return handingOff;
    },
    tools: [{
      name: "work",
      description: "Work while a steer waits for the next boundary",
      inputSchema: { type: "object", properties: {} },
      async execute() {
        steer = turn.steer(queuedSteerText, id);
        steer.catch(() => {});
        return "WORK_DONE";
      },
    }],
  });
  try {
    turn = agent.prompt("do the work");
    const drain = (async () => { try { for await (const _event of turn) {} } catch {} })();
    const ended = await withTimeout(turn.result.then((value) => value.stopReason, (error) => error), `the turn (${label})`);
    await drain;
    assert.ok(handedOffAtAccept && takeSeen, `the core sent the steer's acceptance after the handoff, then took the steer (${label})`);
    assert.equal(ended, "cancelled", `the handed-off turn ends as a cancel (${label})`);
    await withTimeout(
      assert.rejects(steer, /this agent handed its session off; open it again to continue/, `the steer fails with the handoff's error (${label})`),
      `the steer after the handoff (${label})`,
    );
    assert.ok(!journal.events.some((event) => event.type === "input_accepted" && event.data?.id === id), `the journal never says the turn accepted the steer (${label})`);
    console.log("core steering handoff at a take passed: a steer the core took after the handoff dropped its acceptance failed with the handoff's error");
  } finally {
    await withTimeout(agent.close().catch(() => {}), `close (${label})`);
  }
}

// The core exits while a follow-up waits for the turn ahead of it. No turn
// starts once the core exited, so the follow-up and its acceptance fail with
// the exit's error instead of waiting forever, also after close().
for (const journaled of [false, true]) {
  const label = `a follow-up queued at the core's exit ${journaled ? "with" : "without"} a journal`;
  modelRequests.length = 0;
  let dying;
  let agent;
  let later = null;
  agent = await createFxEngine({
    apiKey: "steering-close-key",
    model: "steering/model",
    fetch,
    ...(journaled ? { persistence: memoryJournal() } : {}),
    runtimeFactory: async (options) => (dying = await wasmRuntimeFactory(wasm)(options)),
    tools: [{
      name: "work",
      description: "Queue a follow-up, then the core exits",
      inputSchema: { type: "object", properties: {} },
      async execute() {
        later = agent.followUp("LATER_FOLLOW_UP");
        later.catch(() => {});
        later.accepted.catch(() => {});
        dying.markExited(1);
        return "WORK_DONE";
      },
    }],
  });
  try {
    const turn = agent.prompt("do the work");
    const drain = (async () => { try { for await (const _event of turn) {} } catch {} })();
    const ended = await withTimeout(turn.result.then(() => "ended", (error) => error), `the turn (${label})`);
    await drain;
    assert.match(String(ended?.message), /fx-core exited with code 1/, `the turn fails with the exit's error (${label})`);
    await withTimeout(agent.close().catch(() => {}), `close (${label})`);
    await withTimeout(
      assert.rejects(later, /fx-core exited with code 1/, `the queued follow-up fails with the exit's error (${label})`),
      `the queued follow-up (${label})`,
    );
    await withTimeout(
      assert.rejects(later.accepted, /fx-core exited with code 1/, `the follow-up's acceptance fails with the exit's error (${label})`),
      `the follow-up's acceptance (${label})`,
    );
    assert.equal(modelRequests.length, 1, `no request follows the exit (${label})`);
  } finally {
    await withTimeout(agent.close().catch(() => {}), `close again (${label})`);
  }
}
console.log("core steering follow-up at an exit passed: a follow-up queued when the core exited failed with the exit's error, with or without a journal");

// abort() while no prompt runs, then a prompt and a steer at once, before the
// engine sees the exit: the aborted runtime opens no steering for that
// prompt, so the steer is refused instead of taken in and lost, and a handoff
// or yield finds no running turn.
modelRequests.length = 0;
let idleRuntime;
const idleAbort = new Error("the host gave up on the idle core");
const idle = await createFxEngine({
  apiKey: "steering-close-key",
  model: "steering/model",
  fetch,
  runtimeFactory: async (options) => (idleRuntime = await wasmRuntimeFactory(wasm)(options)),
});
try {
  idleRuntime.abort(idleAbort);
  const lateTurn = idle.prompt("after the abort");
  const sneaky = lateTurn.steer("sneaky steer", "in_sneaky");
  sneaky.catch(() => {});
  const lateHandOff = idleRuntime.handOffSteering();
  const lateYield = idleRuntime.requestYield();
  await withTimeout(assert.rejects(sneaky, /no prompt is running/, "a steer after abort() is refused"), "the steer after abort()");
  assert.equal(lateHandOff, false, "a handoff after abort() finds no running turn");
  assert.equal(lateYield, false, "a yield after abort() finds no running turn");
  assert.equal(hostSteeringState(), -1, "steering reads closed after abort()");
  await withTimeout(assert.rejects(lateTurn.result), "the prompt after abort()");
  assert.equal(modelRequests.length, 0, "no model request follows the abort");
  console.log("core steering idle abort passed: a prompt and a steer right after abort() opened no steering, the steer was refused, and a handoff or yield found no turn");
} finally {
  await withTimeout(idle.close().catch(() => {}), "close the idle agent");
}

// The host queue takes an input id once per turn, as a journal does
// (`src/core/agent/runtime/journal.zig` input_accepted), for any client that
// steers through the runtime, not only the engine: a queued or withdrawn id is
// refused, and the next turn takes it again.
let idsRuntime;
const hostRefusals = [];
let hostWithdrew = null;
const steerAgain = (id) => {
  try {
    idsRuntime.steer(`AGAIN_${id}`, id);
    return null;
  } catch (error) {
    return error.message;
  }
};
const ids = await createFxEngine({
  apiKey: "steering-close-key",
  model: "steering/model",
  fetch,
  runtimeFactory: async (options) => (idsRuntime = await wasmRuntimeFactory(wasm)(options)),
  tools: [{
    name: "work",
    description: "Steer through the host",
    inputSchema: { type: "object", properties: {} },
    async execute() {
      if (hostWithdrew === null) {
        idsRuntime.steer("HOST_QUEUED", "host-queued");
        idsRuntime.steer("HOST_WITHDRAWN", "host-withdrawn");
        hostWithdrew = idsRuntime.withdrawSteering("host-withdrawn");
      }
      hostRefusals.push([steerAgain("host-queued"), steerAgain("host-withdrawn")]);
      return "WORK_DONE";
    },
  }],
});
try {
  const requestsOfTurn = [];
  for (const prompt of ["steer through the host", "steer through the host again"]) {
    modelRequests.length = 0;
    const turn = ids.prompt(prompt);
    await withTimeout((async () => { for await (const _event of turn) {} })(), `the turn (${prompt})`);
    assert.equal((await turn.result).stopReason, "end_turn", `the turn ends (${prompt})`);
    requestsOfTurn.push(modelRequests.slice());
  }
  assert.equal(hostWithdrew, true, "the host withdraws a queued steer");
  assert.deepEqual(hostRefusals[0], ["Invalid or repeated input id", "Invalid or repeated input id"], "the turn refuses its queued and withdrawn ids");
  assert.deepEqual(hostRefusals[1], [null, null], "the next turn takes both ids again");
  assert.ok(requestsOfTurn[0][1].includes("HOST_QUEUED") && !requestsOfTurn[0][1].includes("AGAIN_"), "the first turn takes only the first steer");
  assert.ok(requestsOfTurn[1][1].includes("AGAIN_host-queued") && requestsOfTurn[1][1].includes("AGAIN_host-withdrawn"), "the next turn takes both steers with the reused ids");
  console.log("core steering input ids passed: the host refused a queued or withdrawn input id in its turn, and the next turn took both again");
} finally {
  await withTimeout(ids.close().catch(() => {}), "close the steering ids agent");
}
