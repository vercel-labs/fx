#!/usr/bin/env node
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";
import { createFxEngine as createRawEngine } from "../fx-sdk.js";
import { wasmRuntimeFactory } from "../wasm-runtime.js";

const backend = process.argv[2] ?? "native";
if (!new Set(["native", "wasm"]).has(backend)) {
  throw new Error("usage: test-core-steer-id-turn-isolation.mjs [native|wasm]");
}
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const repoRoot = fileURLToPath(new URL("../..", import.meta.url));
const addonPath = process.argv[3] ?? resolve(repoRoot, "zig-out/lib/libfx.node");
const wasmBytes = backend === "wasm" ? await readFile(resolve(repoRoot, "zig-out/bin/fx-core.wasm")) : undefined;

const deferred = () => {
  let resolvePromise;
  let rejectPromise;
  const promise = new Promise((res, rej) => {
    resolvePromise = res;
    rejectPromise = rej;
  });
  return { promise, resolve: resolvePromise, reject: rejectPromise };
};

const flushTicks = async (count = 8) => {
  for (let i = 0; i < count; i++) await new Promise((r) => setTimeout(r, 0));
};

const track = (promise) => {
  const state = { status: "pending", value: undefined, error: undefined };
  promise.then(
    (value) => { state.status = "resolved"; state.value = value; },
    (error) => { state.status = "rejected"; state.error = error; },
  );
  return state;
};

const withTimeout = async (promise, label, ms = 10_000) => {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out after ${ms}ms`)), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
};

function createFakeRuntime(options = {}) {
  let handler = null;
  let exit = null;
  let activePromptId = null;
  const sent = [];
  const runtime = {
    exited: new Promise((res) => { exit = res; }),
    setLineHandler(fn) { handler = fn; },
    write(data) {
      for (const line of data.split("\n")) {
        if (!line) continue;
        const message = JSON.parse(line);
        sent.push(message);
        const deliver = (value, size) => queueMicrotask(() => handler(value, size));
        if (message.method === "initialize") { deliver({ id: message.id, result: {} }); continue; }
        if (message.method === "libfx/new") { deliver({ id: message.id, result: { sessionId: "s1" } }); continue; }
        if (message.method === "libfx/journal_open") { deliver({ id: message.id, result: {} }); continue; }
        if (message.method === "session/cancel" && activePromptId !== null) {
          const id = activePromptId;
          activePromptId = null;
          deliver({ id, result: { stopReason: "cancelled" } });
          continue;
        }
        options.onWrite?.(message, deliver);
        if (message.method === "session/prompt") activePromptId = message.id;
      }
    },
    writeAttachment() {},
    discardAttachments() {},
    abortHostEffects() {},
    closeStdin() { exit(0); },
    deliver(value, size) { return handler(value, size); },
    exit(code = 0) { exit(code); },
    sent,
    ...(options.extra ?? {}),
  };
  return runtime;
}

const steerTakenUpdate = (id, text = "msg") => ({
  method: "session/update",
  params: {
    sessionId: "s1",
    update: {
      sessionUpdate: "user_message_chunk",
      content: { type: "text", text },
      _meta: { fx: { steering: { inputId: id } } },
    },
  },
});

const journalAppendMsg = (events, barrier = true) => ({
  method: "libfx/journal_append",
  params: { sessionId: "s1", barrier, events },
});

function createGatedJournal() {
  let seq = 0;
  const stored = [];
  const pending = [];
  let onAppend = null;
  return {
    stored,
    pending,
    setOnAppend(fn) { onAppend = fn; },
    releaseAll() {
      onAppend = null;
      while (pending.length) pending.shift().gate.resolve();
    },
    persistence: {
      async load() { return { journal: [] }; },
      async append({ data }) {
        const events = JSON.parse(new TextDecoder().decode(data)).events;
        const gate = onAppend ? onAppend(events) : null;
        if (gate) {
          pending.push({ events, gate });
          await gate.promise;
        }
        stored.push(...events);
        return { cursor: String(++seq) };
      },
    },
  };
}

// --- Part 1: Deterministic fake-runtime tests ---

// 1a. Core-answered RPC error waits for journalSettled(), and a held Turn 1 steer reply
//     keeps Turn 1's stored acceptance isolated from Turn 2 reusing the same id.
async function testDelayedAcceptedAfterRpcError() {
  const id = "shared-accept-taken";
  const journal = createGatedJournal();
  const gates = [];
  let journalSeq = 0;
  let steerCount = 0;
  let heldSteer1Id = null;
  const promptIds = [];
  journal.setOnAppend((events) => {
    if (events.some((e) => e.type === "input_accepted" && e.data?.id === id)) {
      const gate = deferred();
      gates.push(gate);
      return gate;
    }
    return null;
  });
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        const n = ++steerCount;
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: msg.params.id, kind: "steer", text: msg.params.text } }]));
        if (n === 1) heldSteer1Id = msg.id;
        else deliver({ id: msg.id, result: null });
        deliver(steerTakenUpdate(msg.params.id, msg.params.text));
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    const turn1State = track(turn1.result);
    const s1 = turn1.steer("first", id);
    const s1State = track(s1);
    await flushTicks();
    assert.equal(gates.length, 1, "turn 1 append should be paused");
    assert.ok(heldSteer1Id !== null);
    assert.equal(s1State.status, "pending");

    runtime.deliver({ id: promptIds[0], error: { code: -32000, message: "upstream failed" } });
    await flushTicks();
    assert.equal(turn1State.status, "pending", "core-answered error must wait for journalSettled()");

    gates[0].resolve();
    await assert.rejects(turn1.result, /upstream failed/);
    assert.equal(s1State.status, "pending", "turn 1 steer still waits for held reply");

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();
    assert.equal(gates.length, 2, "turn 2 append should now be in flight");
    assert.equal(s2State.status, "pending", "turn 1 input_accepted must not resolve turn 2 steer");

    runtime.deliver({ id: heldSteer1Id, result: null });
    assert.deepEqual(await withTimeout(s1, "turn 1 steer"), { id });
    await flushTicks();
    assert.equal(s2State.status, "pending", "releasing turn 1 steer must not resolve turn 2 steer");

    gates[1].resolve();
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    runtime.deliver({ id: promptIds[1], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    journal.releaseAll();
    await agent.close();
  }
}

// 1b. Delayed Turn 1 input_accepted after a non-core-answered write failure does not resolve Turn 2.
async function testDelayedAcceptedAfterWriteError() {
  const id = "shared-accept-write-error";
  const journal = createGatedJournal();
  const gates = [];
  let journalSeq = 0;
  let promptCalls = 0;
  const promptIds = [];
  journal.setOnAppend((events) => {
    if (events.some((e) => e.type === "input_accepted" && e.data?.id === id)) {
      const gate = deferred();
      gates.push(gate);
      return gate;
    }
    return null;
  });
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        if (++promptCalls === 1) {
          runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: "first" } }]));
          throw new Error("write failed");
        }
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: msg.params.id, kind: "steer", text: msg.params.text } }]));
        deliver({ id: msg.id, result: null });
        deliver(steerTakenUpdate(msg.params.id, msg.params.text));
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    await assert.rejects(turn1.result, /write failed/);
    await flushTicks();
    assert.equal(gates.length, 1, "turn 1 append remains in flight after write error");

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();

    gates[0].resolve();
    await flushTicks();
    assert.equal(gates.length, 2);
    assert.equal(s2State.status, "pending", "stale turn 1 input_accepted must not resolve turn 2 steer");

    gates[1].resolve();
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    journal.releaseAll();
    await agent.close();
  }
}

// 2. Delayed Turn 1 input_withdrawn after a write failure does not prematurely resolve Turn 2's withdraw.
async function testDelayedWithdrawnIsolation() {
  const id = "shared-withdraw";
  const journal = createGatedJournal();
  const withdrawGates = [];
  let journalSeq = 0;
  let promptCalls = 0;
  const promptIds = [];
  journal.setOnAppend((events) => {
    if (events.some((e) => e.type === "input_withdrawn" && e.data?.id === id)) {
      const gate = deferred();
      withdrawGates.push(gate);
      return gate;
    }
    return null;
  });
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        if (++promptCalls === 1) {
          runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_withdrawn", data: { id } }]));
          throw new Error("write failed");
        }
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: msg.params.id, kind: "steer", text: msg.params.text } }]));
        deliver({ id: msg.id, result: null });
      } else if (msg.method === "libfx/withdraw") {
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_withdrawn", data: { id: msg.params.id } }]));
        deliver({ id: msg.id, result: { result: "withdrawn" } });
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    await assert.rejects(turn1.result, /write failed/);
    await flushTicks();
    assert.equal(withdrawGates.length, 1, "turn 1 withdraw append remains in flight");

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    const w2 = turn2.withdraw(id);
    const w2State = track(w2);
    await flushTicks();

    withdrawGates[0].resolve();
    await flushTicks();
    assert.equal(withdrawGates.length, 2);
    assert.equal(w2State.status, "pending", "turn 1 input_withdrawn must not resolve turn 2 withdraw");
    assert.equal(s2State.status, "pending", "turn 1 withdraw must not reject turn 2 taken waiter");

    withdrawGates[1].resolve();
    assert.equal(await withTimeout(w2, "turn 2 withdraw"), "withdrawn");
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id, withdrawn: true });

    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    journal.releaseAll();
    await agent.close();
  }
}

// 3. Held Turn 1 libfx/steer RPC reply keeps Turn 1 and Turn 2 isolated in both directions.
async function testHeldSteerReplyIsolation() {
  const id = "shared-held-steer";
  const journal = createGatedJournal();
  let journalSeq = 0;
  let steerCount = 0;
  let heldSteer1Id = null;
  const promptIds = [];
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        const n = ++steerCount;
        if (n === 1) {
          heldSteer1Id = msg.id;
          deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: "first" } }]));
          deliver(steerTakenUpdate(id, "first"));
        } else {
          deliver({ id: msg.id, result: null });
        }
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    const s1 = turn1.steer("first", id);
    const s1State = track(s1);
    await flushTicks();
    assert.ok(heldSteer1Id !== null);

    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    assert.equal((await turn1.result).stopReason, "end_turn");
    assert.equal(s1State.status, "pending");

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();
    assert.equal(s2State.status, "pending", "turn 2 must not consume turn 1 held taken/accepted");

    runtime.deliver({ id: heldSteer1Id, result: null });
    assert.deepEqual(await withTimeout(s1, "turn 1 steer"), { id });
    await flushTicks();
    assert.equal(s2State.status, "pending", "turn 1 cleanup must not settle turn 2 steer");

    runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: "second" } }]));
    runtime.deliver(steerTakenUpdate(id, "second"));
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    runtime.deliver({ id: promptIds[1], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
}

// 4. Held Turn 1 libfx/withdraw reply does not reject Turn 2's pending taken waiter.
async function testHeldWithdrawReplyDoesNotCancelTurn2() {
  const id = "shared-held-withdraw";
  const journal = createGatedJournal();
  let journalSeq = 0;
  let heldWithdraw1Id = null;
  const promptIds = [];
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: msg.params.text } }]));
        deliver({ id: msg.id, result: null });
      } else if (msg.method === "libfx/withdraw") {
        heldWithdraw1Id = msg.id;
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_withdrawn", data: { id } }]));
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    const s1 = turn1.steer("first", id);
    const w1 = turn1.withdraw(id);
    await flushTicks();
    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    await turn1.result;
    await assert.rejects(s1, /the turn ended before it took the steer/);

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();

    runtime.deliver({ id: heldWithdraw1Id, result: { result: "withdrawn" } });
    assert.equal(await withTimeout(w1, "turn 1 withdraw"), "withdrawn");
    await flushTicks();
    assert.equal(s2State.status, "pending", "late turn 1 withdraw must not withdraw turn 2 steer");

    runtime.deliver(steerTakenUpdate(id, "second"));
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    runtime.deliver({ id: promptIds[1], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
}

// 5. Calling turn1.withdraw(id) after turn1 finished does not hit Turn 2 or hang.
async function testWithdrawAfterFinishedTurn() {
  const id = "shared-stale-withdraw";
  const journal = createGatedJournal();
  let journalSeq = 0;
  let withdrawRpcs = 0;
  let steerCount = 0;
  const promptIds = [];
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        const n = ++steerCount;
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: msg.params.text } }]));
        deliver({ id: msg.id, result: null });
        if (n === 1) deliver(steerTakenUpdate(id, "first"));
      } else if (msg.method === "libfx/withdraw") {
        withdrawRpcs++;
        deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_withdrawn", data: { id } }]));
        deliver({ id: msg.id, result: { result: "withdrawn" } });
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    await withTimeout(turn1.steer("first", id), "turn 1 steer");
    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    await turn1.result;

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();

    assert.equal(await withTimeout(turn1.withdraw(id), "stale withdraw"), "already_placed");
    assert.equal(withdrawRpcs, 0, "finished turn must not send libfx/withdraw to active turn");
    await flushTicks();
    assert.equal(s2State.status, "pending");

    runtime.deliver(steerTakenUpdate(id, "second"));
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    runtime.deliver({ id: promptIds[1], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
}

// 6. Backpressured turn1.push replay after turn1 ended does not pollute Turn 2's taken slot.
async function testBackpressuredPushDoesNotPolluteTurn2() {
  const id = "shared-backpressure";
  const promptIds = [];
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") promptIds.push(msg.id);
      else if (msg.method === "libfx/steer") deliver({ id: msg.id, result: null });
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime });
  try {
    const turn1 = agent.prompt("turn 1");
    const s1 = turn1.steer("first", id);
    await flushTicks();
    // Seed queue with one unread event, then push the steering update above the byte limit.
    runtime.deliver({ method: "session/update", params: { sessionId: "s1", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "a" } } } }, 16);
    const replay = runtime.deliver(steerTakenUpdate(id, "first"), 2 * 1024 * 1024);
    assert.ok(replay && typeof replay.then === "function", "expected backpressure promise");
    assert.deepEqual(await withTimeout(s1, "turn 1 steer"), { id });

    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    await turn1.result;
    await replay;

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();
    assert.equal(s2State.status, "pending", "stale backpressured turn 1 taken must not resolve turn 2 steer");

    runtime.deliver(steerTakenUpdate(id, "second"));
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    runtime.deliver({ id: promptIds[1], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
}

// 7. Coalesced journalQueue batch preserves Turn 1 sequence captured at queue time.
async function testCoalescedBatchPreservesQueueSeq() {
  const id = "shared-coalesced";
  const journal = createGatedJournal();
  const gates = [];
  let journalSeq = 0;
  let promptCalls = 0;
  const promptIds = [];
  journal.setOnAppend(() => {
    const gate = deferred();
    gates.push(gate);
    return gate;
  });
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        if (++promptCalls === 1) {
          // Queued while turn 1 is active, sitting in journalQueue behind turn_progress.
          runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: "first" } }]));
          throw new Error("boom");
        }
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/steer") {
        deliver({ id: msg.id, result: null });
        deliver(steerTakenUpdate(id, "second"));
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "turn_progress" }], false));
    await flushTicks();
    assert.equal(gates.length, 1, "turn_progress append in flight");

    const turn1 = agent.prompt("turn 1");
    await assert.rejects(turn1.result, /boom/);

    const turn2 = agent.prompt("turn 2");
    const s2 = turn2.steer("second", id);
    const s2State = track(s2);
    await flushTicks();

    // Release turn_progress -> flushes turn 1's queued input_accepted while turn 2 is active.
    gates[0].resolve();
    await flushTicks();
    assert.equal(gates.length, 2);
    gates[1].resolve();
    await flushTicks();
    assert.equal(s2State.status, "pending", "turn 1 queued input_accepted must not resolve turn 2 steer");

    // Now send turn 2's own input_accepted.
    runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id, kind: "steer", text: "second" } }]));
    await flushTicks();
    assert.equal(gates.length, 3);
    gates[2].resolve();
    assert.deepEqual(await withTimeout(s2, "turn 2 steer"), { id });

    journal.setOnAppend(null);
    runtime.deliver({ id: promptIds[0], result: { stopReason: "end_turn" } });
    assert.equal((await turn2.result).stopReason, "end_turn");
  } finally {
    journal.releaseAll();
    await agent.close();
  }
}

// 8. followUp accepted arriving between turns resolves without colliding with a steer reusing its id;
//    same-process yield -> resume stays isolated.
async function testFollowUpAndYieldResumeIsolation() {
  const journal = createGatedJournal();
  let journalSeq = 0;
  let followUpReq = null;
  let heldSteer1Id = null;
  let steerCount = 0;
  const promptIds = [];
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") {
        promptIds.push(msg.id);
      } else if (msg.method === "libfx/follow_up") {
        followUpReq = msg;
      } else if (msg.method === "libfx/steer") {
        const n = ++steerCount;
        if (n === 1) {
          heldSteer1Id = msg.id;
          deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: msg.params.id, kind: "steer", text: "y1" } }]));
          deliver(steerTakenUpdate(msg.params.id, "y1"));
        } else {
          deliver({ id: msg.id, result: null });
        }
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  try {
    const turn1 = agent.prompt("turn 1");
    const y1 = turn1.steer("y1", "yield-id");
    const follow = agent.followUp("follow-up prompt");
    await flushTicks();
    assert.ok(followUpReq);

    // Yield turn 1 while both follow_up and steer 1 replies are still in flight.
    runtime.deliver({ id: promptIds[0], result: { stopReason: "yielded" } });
    await flushTicks();
    assert.equal((await turn1.result).stopReason, "yielded");

    // Emit follow_up input_accepted after turn 1 ended (activeTurn is null or follow-up's turn).
    const resumedOrFollow = await withTimeout(follow, "follow-up turn started");
    runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: follow.id, kind: "follow_up", text: "follow-up prompt" } }]));
    runtime.deliver({ id: followUpReq.id, result: null });
    assert.deepEqual(await withTimeout(follow.accepted, "follow-up accepted"), { id: follow.id });

    // A steer on turn 2 reusing follow.id must not inherit follow-up acceptance.
    const reuseFollow = resumedOrFollow.steer("reuse follow id", follow.id);
    const reuseFollowState = track(reuseFollow);
    runtime.deliver(steerTakenUpdate(follow.id, "reuse follow id"));
    await flushTicks();
    assert.equal(reuseFollowState.status, "pending", "steer reusing followUp id must not consume followUp acceptance");
    runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: follow.id, kind: "steer", text: "reuse follow id" } }]));
    assert.deepEqual(await withTimeout(reuseFollow, "steer reusing followUp id"), { id: follow.id });

    // Finish follow-up turn, then resume the yielded turn and verify steer isolation across yield -> resume.
    runtime.deliver({ id: promptIds[1], result: { stopReason: "end_turn" } });
    await resumedOrFollow.result;

    const resumed = agent.resume();
    assert.ok(resumed);
    const y2 = resumed.steer("y2", "yield-id");
    const y2State = track(y2);
    await flushTicks();
    assert.equal(y2State.status, "pending", "resumed turn must not consume pre-yield held steer");

    runtime.deliver({ id: heldSteer1Id, result: null });
    assert.deepEqual(await withTimeout(y1, "pre-yield steer"), { id: "yield-id" });
    assert.equal(y2State.status, "pending");

    runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: "yield-id", kind: "steer", text: "y2" } }]));
    runtime.deliver(steerTakenUpdate("yield-id", "y2"));
    assert.deepEqual(await withTimeout(y2, "resumed steer"), { id: "yield-id" });

    runtime.deliver({ id: promptIds[2], result: { stopReason: "end_turn" } });
    await resumed.result;
  } finally {
    await agent.close();
  }
}

// 9. No leak in durableInputs or inputWaiters across 1,000 turns with late appends after finished,
//    plus follow-ups whose input_accepted resolves while waitForInput is waiting.
async function testBoundedMapsAcross1000Turns() {
  const origSet = Map.prototype.set;
  const origDelete = Map.prototype.delete;
  let durableMap = null;
  const trackedKeys = new Map();
  const isTracked = (key) => typeof key === "string" && (key.includes(":leak-") || key.startsWith("accepted:in_") || key.startsWith("0:accepted:in_"));
  let agent;
  Map.prototype.set = function (key, value) {
    if (key === 0 && value instanceof Map) durableMap = this;
    if (isTracked(key)) {
      let set = trackedKeys.get(this);
      if (!set) { set = new Set(); origSet.call(trackedKeys, this, set); }
      set.add(key);
    }
    return origSet.call(this, key, value);
  };
  Map.prototype.delete = function (key) {
    if (isTracked(key)) {
      const set = trackedKeys.get(this);
      if (set) {
        set.delete(key);
        if (set.size === 0) origDelete.call(trackedKeys, this);
      }
    } else if (typeof key === "number") {
      const inner = this.get(key);
      if (inner instanceof Map) origDelete.call(trackedKeys, inner);
    }
    return origDelete.call(this, key);
  };
  try {
    const journal = createGatedJournal();
    let journalSeq = 0;
    let promptId = null;
    let pendingLeakId = null;
    const runtime = createFakeRuntime({
      onWrite(msg, deliver) {
        if (msg.method === "session/prompt") {
          if (pendingLeakId !== null) {
            const leakId = pendingLeakId;
            pendingLeakId = null;
            runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: leakId, kind: "steer", text: "x" } }]));
            throw new Error("write failed");
          }
          promptId = msg.id;
        } else if (msg.method === "libfx/steer") deliver({ id: msg.id, result: null });
      },
    });
    agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
    for (let i = 0; i < 1000; i++) {
      const gate = deferred();
      journal.setOnAppend(() => gate);
      pendingLeakId = `leak-${i}`;
      const turn = agent.prompt(`t${i}`);
      await assert.rejects(turn.result, /write failed/);
      await Promise.resolve();
      // Append resolves strictly after the turn finished and local calls hit zero.
      gate.resolve();
      await Promise.resolve();
      await Promise.resolve();
    }
    journal.setOnAppend(null);
    for (let i = 0; i < 100; i++) {
      const follow = agent.followUp(`f${i}`);
      const turn = await follow;
      await Promise.resolve();
      runtime.deliver(journalAppendMsg([{ seq: ++journalSeq, type: "input_accepted", data: { id: follow.id, kind: "follow_up", text: `f${i}` } }]));
      await follow.accepted;
      runtime.deliver({ id: promptId, result: { stopReason: "end_turn" } });
      await turn.result;
    }
    await flushTicks();
    let remaining = 0;
    for (const set of trackedKeys.values()) remaining += set.size;
    assert.equal(remaining, 0, `expected 0 leaked map entries after 1,100 turns, found ${remaining}`);
    assert.ok(durableMap instanceof Map, "expected per-turn durableInputs map");
    assert.equal(durableMap.size, 1, `expected only bucket 0 in durableInputs, found ${durableMap.size}`);
    assert.equal(durableMap.get(0).size, 0, `expected empty follow-up bucket, found ${durableMap.get(0).size}`);
  } finally {
    Map.prototype.set = origSet;
    Map.prototype.delete = origDelete;
    await agent?.close();
  }
}

// 10. runtime.exited rejects remaining waiters across all turn sequences.
async function testRuntimeExitRejectsAllSequences() {
  const id = "shared-exit";
  const journal = createGatedJournal();
  const promptIds = [];
  const runtime = createFakeRuntime({
    onWrite(msg, deliver) {
      if (msg.method === "session/prompt") promptIds.push(msg.id);
      else if (msg.method === "libfx/steer") {
        deliver({ id: msg.id, result: null });
        // Taken without input_accepted yet, so both turns wait on accepted in inputWaiters.
        deliver(steerTakenUpdate(id, msg.params.text));
      }
    },
  });
  const agent = await createRawEngine({ apiKey: "fixture", runtimeFactory: () => runtime, persistence: journal.persistence });
  const turn1 = agent.prompt("turn 1");
  const s1 = turn1.steer("one", id);
  await flushTicks();
  runtime.deliver({ id: promptIds[0], error: { code: -32000, message: "fail-1" } });
  await assert.rejects(turn1.result, /fail-1/);

  const turn2 = agent.prompt("turn 2");
  const s2 = turn2.steer("two", id);
  await flushTicks();

  runtime.exit(7);
  await assert.rejects(turn2.result, /exited with code 7/);
  await assert.rejects(withTimeout(s1, "turn 1 steer on exit"), /exited with code 7/);
  await assert.rejects(withTimeout(s2, "turn 2 steer on exit"), /exited with code 7/);
  await agent.close();
}

await testDelayedAcceptedAfterRpcError();
await testDelayedAcceptedAfterWriteError();
await testDelayedWithdrawnIsolation();
await testHeldSteerReplyIsolation();
await testHeldWithdrawReplyDoesNotCancelTurn2();
await testWithdrawAfterFinishedTurn();
await testBackpressuredPushDoesNotPolluteTurn2();
await testCoalescedBatchPreservesQueueSeq();
await testFollowUpAndYieldResumeIsolation();
await testBoundedMapsAcross1000Turns();
await testRuntimeExitRejectsAllSequences();
console.log("fake-runtime steer id turn isolation passed");

// --- Part 2: Real native / Wasm runtime tests ---

const usage = { inputTokens: { total: 1 }, outputTokens: { total: 1 } };
const toolCall = (toolCallId, toolName) => [
  { type: "tool-call", toolCallId, toolName, input: {} },
  { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage },
];
const reply = (text) => [
  { type: "text-delta", id: "reply", delta: text },
  { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage },
];

const bodies = [];
const server = createServer((req, res) => {
  let body = "";
  req.setEncoding("utf8");
  req.on("data", (chunk) => { body += chunk; });
  req.on("end", () => {
    if (req.method === "GET") {
      res.writeHead(200, { "content-type": "application/json" });
      res.end(JSON.stringify({ object: "list", data: [{ id: "iso/model", type: "language", tags: ["tool-use"] }] }));
      return;
    }
    bodies.push(body);
    let events = reply("DONE");
    if (body.includes("ISO_TWO") && !body.includes("iso_two_call")) events = toolCall("iso_two_call", "hold");
    else if (body.includes("ISO_TWO")) events = reply("ISO_TWO_DONE");
    else if (body.includes("ISO_ONE") && !body.includes("iso_one_call")) events = toolCall("iso_one_call", "hold");
    else if (body.includes("ISO_ONE")) events = reply("ISO_ONE_DONE");
    res.writeHead(200, { "content-type": "text/event-stream" });
    res.end(`${events.map((e) => `data: ${JSON.stringify(e)}\n\n`).join("")}data: [DONE]\n\n`);
  });
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const gatewayChatUrl = `http://127.0.0.1:${server.address().port}/chat`;

try {
  if (backend === "native") {
    const realAddon = createRequire(import.meta.url)(addonPath);
    const holdFirstAnswer = (method) => {
      let targetId = null;
      const held = [];
      let carry = Buffer.alloc(0);
      let released = false;
      const holding = Object.create(realAddon);
      holding.writeCore = (core, data) => {
        for (const line of Buffer.from(data).toString("utf8").split("\n")) {
          if (!line) continue;
          const msg = JSON.parse(line);
          if (targetId === null && msg.method === method) targetId = msg.id;
        }
        return realAddon.writeCore(core, data);
      };
      holding.drainCore = (core) => {
        for (;;) {
          const chunk = realAddon.drainCore(core);
          const bytes = Buffer.concat([carry, chunk]);
          const end = bytes.lastIndexOf(10) + 1;
          carry = bytes.subarray(end);
          const lines = bytes.subarray(0, end).toString("utf8").split("\n").slice(0, -1).filter((line) => {
            const msg = JSON.parse(line);
            if (released || msg.method !== undefined || msg.id !== targetId) return true;
            held.push(line);
            return false;
          });
          if (released) lines.unshift(...held.splice(0));
          if (lines.length || !chunk.length) return Buffer.from(lines.map((l) => `${l}\n`).join(""));
        }
      };
      return { addon: holding, held, release() { released = true; } };
    };

    // Native A: Held Turn 1 libfx/steer reply does not resolve Turn 2's same-id steer before Turn 2 takes it.
    {
      const id = "native-reused-steer";
      const hold = holdFirstAnswer("libfx/steer");
      const journal = createGatedJournal();
      let turn = null;
      let turnNum = 0;
      let s1;
      let s2;
      const turn2ToolReady = deferred();
      const releaseTurn2Tool = deferred();
      const agent = await createFxEngine({
        backend: "native",
        nativeAddon: hold.addon,
        fetch,
        apiKey: "iso-key",
        gatewayChatUrl,
        model: "iso/model",
        persistence: journal.persistence,
        tools: [{
          name: "hold",
          description: "hold",
          inputSchema: { type: "object", properties: {} },
          async execute() {
            turnNum++;
            if (turnNum === 1) {
              s1 = turn.steer("NATIVE_STEER_ONE", id);
              s1.catch(() => {});
              return "ONE_OK";
            }
            s2 = turn.steer("NATIVE_STEER_TWO", id);
            s2.catch(() => {});
            turn2ToolReady.resolve();
            await releaseTurn2Tool.promise;
            return "TWO_OK";
          },
        }],
      });
      try {
        turn = agent.prompt("ISO_ONE please");
        for await (const _ of turn) {}
        assert.equal((await turn.result).stopReason, "end_turn");
        assert.equal(hold.held.length, 1, "turn 1 libfx/steer reply must be held");

        turn = agent.prompt("ISO_TWO please");
        const drain2 = (async () => { for await (const _ of turn) {} })();
        await withTimeout(turn2ToolReady.promise, "turn 2 tool start");
        const s2State = track(s2);
        // Wait for Turn 2's libfx/steer RPC + input_accepted to settle while Turn 2's tool still holds the turn.
        await new Promise((r) => setTimeout(r, 100));
        assert.equal(s2State.status, "pending", "native turn 2 steer must not consume turn 1 held taken/accepted");

        hold.release();
        // Send an unrelated steer on turn 2 to flush stdout drain so the held Turn 1 reply arrives mid-turn.
        const helper = turn.steer("NATIVE_HELPER", "native-helper-id");
        helper.catch(() => {});
        assert.deepEqual(await withTimeout(s1, "native turn 1 steer"), { id });
        await flushTicks();
        assert.equal(s2State.status, "pending", "releasing turn 1 steer must not settle turn 2 steer");

        releaseTurn2Tool.resolve();
        await drain2;
        assert.equal((await turn.result).stopReason, "end_turn");
        assert.deepEqual(await withTimeout(s2, "native turn 2 steer"), { id });
        await withTimeout(helper, "native helper steer");
      } finally {
        releaseTurn2Tool.resolve();
        await agent.close().catch(() => {});
      }
    }

    // Native B: Held Turn 1 libfx/withdraw reply does not prematurely resolve Turn 2's withdraw
    //           while Turn 2's input_withdrawn append is still pending.
    {
      const id = "native-reused-withdraw";
      const hold = holdFirstAnswer("libfx/withdraw");
      const journal = createGatedJournal();
      let withdrawAppends = 0;
      const turn2WithdrawGate = deferred();
      const turn2WithdrawAppendStarted = deferred();
      journal.setOnAppend((events) => {
        if (events.some((e) => e.type === "input_withdrawn" && e.data?.id === id)) {
          withdrawAppends++;
          if (withdrawAppends === 2) {
            turn2WithdrawAppendStarted.resolve();
            return turn2WithdrawGate;
          }
        }
        return null;
      });
      let turn = null;
      let turnNum = 0;
      let s1, w1, s2, w2;
      const turn2WithdrawIssued = deferred();
      const releaseTurn2Tool = deferred();
      const agent = await createFxEngine({
        backend: "native",
        nativeAddon: hold.addon,
        fetch,
        apiKey: "iso-key",
        gatewayChatUrl,
        model: "iso/model",
        persistence: journal.persistence,
        tools: [{
          name: "hold",
          description: "hold",
          inputSchema: { type: "object", properties: {} },
          async execute() {
            turnNum++;
            if (turnNum === 1) {
              s1 = turn.steer("NW_ONE", id);
              s1.catch(() => {});
              w1 = turn.withdraw(id);
              w1.catch(() => {});
              return "ONE_OK";
            }
            s2 = turn.steer("NW_TWO", id);
            s2.catch(() => {});
            w2 = turn.withdraw(id);
            w2.catch(() => {});
            turn2WithdrawIssued.resolve();
            await releaseTurn2Tool.promise;
            return "TWO_OK";
          },
        }],
      });
      try {
        turn = agent.prompt("ISO_ONE please");
        for await (const _ of turn) {}
        assert.equal((await turn.result).stopReason, "end_turn");
        assert.equal(hold.held.length, 1, "turn 1 libfx/withdraw reply must be held");
        await assert.rejects(s1, /the turn ended before it took the steer/);

        turn = agent.prompt("ISO_TWO please");
        const drain2 = (async () => { for await (const _ of turn) {} })();
        await withTimeout(turn2WithdrawIssued.promise, "turn 2 withdraw issued");
        await withTimeout(turn2WithdrawAppendStarted.promise, "turn 2 withdraw append started");
        const w2State = track(w2);
        await new Promise((r) => setTimeout(r, 100));
        assert.equal(w2State.status, "pending", "native turn 2 withdraw must wait for turn 2 append");

        hold.release();
        const helper = turn.steer("NW_HELPER", "nw-helper-id");
        helper.catch(() => {});
        assert.equal(await withTimeout(w1, "native turn 1 withdraw"), "withdrawn");
        await flushTicks();
        assert.equal(w2State.status, "pending", "releasing turn 1 withdraw must not resolve turn 2 withdraw");

        turn2WithdrawGate.resolve();
        assert.equal(await withTimeout(w2, "native turn 2 withdraw"), "withdrawn");
        assert.deepEqual(await withTimeout(s2, "native turn 2 steer"), { id, withdrawn: true });

        releaseTurn2Tool.resolve();
        await drain2;
        assert.equal((await turn.result).stopReason, "end_turn");
        await withTimeout(helper, "native helper steer");
      } finally {
        turn2WithdrawGate.resolve();
        releaseTurn2Tool.resolve();
        await agent.close().catch(() => {});
      }
    }
    console.log("native steer id turn isolation passed");
  } else {
    // Wasm: Backpressured turn1.push replay after turn1 ends must not resolve turn2's same-id steer early.
    const id = "wasm-reused-steer";
    let sawFirstUpdate = false;
    let injectedBackpressure = false;
    let replayPromise = null;
    const baseFactory = wasmRuntimeFactory(wasmBytes);
    const wrappedFactory = async (opts) => {
      const rt = await baseFactory(opts);
      const origSet = rt.setLineHandler.bind(rt);
      rt.setLineHandler = (fn) => origSet((msg, size) => {
        if (!injectedBackpressure && msg.method === "session/update") {
          const isTaken = msg.params?.update?.sessionUpdate === "user_message_chunk"
            && msg.params?.update?._meta?.fx?.steering?.inputId === id;
          if (isTaken && sawFirstUpdate) {
            injectedBackpressure = true;
            replayPromise = fn(msg, 2 * 1024 * 1024);
            return undefined;
          }
          sawFirstUpdate = true;
        }
        return fn(msg, size);
      });
      return rt;
    };
    let turn = null;
    let turnNum = 0;
    let s1, s2;
    const turn2ToolReady = deferred();
    const releaseTurn2Tool = deferred();
    const agent = await createRawEngine({
      apiKey: "iso-key",
      fetch,
      gatewayChatUrl,
      model: "iso/model",
      runtimeFactory: wrappedFactory,
      tools: [{
        name: "hold",
        description: "hold",
        inputSchema: { type: "object", properties: {} },
        async execute() {
          turnNum++;
          if (turnNum === 1) {
            s1 = turn.steer("WASM_STEER_ONE", id);
            s1.catch(() => {});
            return "ONE_OK";
          }
          s2 = turn.steer("WASM_STEER_TWO", id);
          s2.catch(() => {});
          turn2ToolReady.resolve();
          await releaseTurn2Tool.promise;
          return "TWO_OK";
        },
      }],
    });
    try {
      // Do not consume turn1's iterator so the unread queue stays non-empty when the steer update arrives.
      turn = agent.prompt("ISO_ONE please");
      assert.equal((await withTimeout(turn.result, "wasm turn 1 result")).stopReason, "end_turn");
      assert.equal(injectedBackpressure, true, "expected backpressure on wasm turn 1 steering update");
      await replayPromise;
      assert.deepEqual(await withTimeout(s1, "wasm turn 1 steer"), { id });

      turn = agent.prompt("ISO_TWO please");
      const drain2 = (async () => { for await (const _ of turn) {} })();
      await withTimeout(turn2ToolReady.promise, "wasm turn 2 tool start");
      const s2State = track(s2);
      await flushTicks();
      assert.equal(s2State.status, "pending", "wasm turn 2 steer must not consume turn 1 stale taken entry");

      releaseTurn2Tool.resolve();
      await drain2;
      assert.equal((await withTimeout(turn.result, "wasm turn 2 result")).stopReason, "end_turn");
      assert.deepEqual(await withTimeout(s2, "wasm turn 2 steer"), { id });
    } finally {
      releaseTurn2Tool.resolve();
      await agent.close().catch(() => {});
    }

    // Wasm with persistence: steer reuse across two turns plus yield -> resume and followUp.
    const journal = createGatedJournal();
    let jTurn = null;
    let jTurnNum = 0;
    let js1, js2, follow;
    const jAgent = await createFxEngine({
      backend: "wasm",
      wasm: wasmBytes,
      fetch,
      apiKey: "iso-key",
      gatewayChatUrl,
      model: "iso/model",
      persistence: journal.persistence,
      tools: [{
        name: "hold",
        description: "hold",
        inputSchema: { type: "object", properties: {} },
        async execute() {
          jTurnNum++;
          if (jTurnNum === 1) {
            js1 = jTurn.steer("WJ_ONE", "wasm-j-id");
            js1.catch(() => {});
            follow = jAgent.followUp("WJ_FOLLOW");
            follow.catch(() => {});
            follow.accepted.catch(() => {});
            return "ONE_OK";
          }
          js2 = jTurn.steer("WJ_TWO", "wasm-j-id");
          js2.catch(() => {});
          return "TWO_OK";
        },
      }],
    });
    try {
      jTurn = jAgent.prompt("ISO_ONE please");
      for await (const _ of jTurn) {}
      assert.equal((await jTurn.result).stopReason, "end_turn");
      assert.deepEqual(await withTimeout(js1, "wasm journal turn 1 steer"), { id: "wasm-j-id" });

      const fTurn = await withTimeout(follow, "wasm follow-up turn");
      for await (const _ of fTurn) {}
      assert.equal((await fTurn.result).stopReason, "end_turn");
      assert.deepEqual(await withTimeout(follow.accepted, "wasm follow-up accepted"), { id: follow.id });

      jTurn = jAgent.prompt("ISO_TWO please");
      for await (const _ of jTurn) {}
      assert.equal((await jTurn.result).stopReason, "end_turn");
      assert.deepEqual(await withTimeout(js2, "wasm journal turn 2 steer"), { id: "wasm-j-id" });
    } finally {
      await jAgent.close().catch(() => {});
    }
    console.log("wasm steer id turn isolation passed");
  }
} finally {
  server.closeAllConnections();
  await new Promise((r) => server.close(r));
}
