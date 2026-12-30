#!/usr/bin/env node
// Verifies WebAssembly steering input id tracking across yield and resume:
// 1. Same-process resume (including repeated yields and resuming by turnId)
//    rejects repeated steer ids with "Invalid or repeated input id" instead of
//    writing a duplicate `input_accepted`, accepts fresh ids, and reopens the
//    resulting journal cleanly.
// 2. Cross-process reopen of an open journal rejects previously accepted steer
//    ids (placed, withdrawn, or pending) across resume and subsequent yields.
// 3. Starting a new turn (after completion, or by abandoning an open turn)
//    allows reusing prior turn steer ids and writes a valid journal.
// 4. A committed journal omits `openInputIds` and reopens cleanly.
//
//   node --experimental-wasm-jspi sdk/tests/test-wasm-steer-resume-ids.mjs [all|same|cross|pending|abandon]
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, createMemoryPersistence, supportsJspi } from "../fx-sdk.js";

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
const encoder = new TextEncoder();
const decoder = new TextDecoder();
const MODEL = "wasm/test-model";
const STEP_MS = 10_000;
const only = process.argv[2] || "all";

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
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), STEP_MS);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

function encodeRecord(events) {
  return encoder.encode(JSON.stringify({ format: "libfx-journal-v1", events }));
}

function decodeEvents(store) {
  return store.records.flatMap((record) => JSON.parse(decoder.decode(record.data)).events);
}

function storeFromEvents(events) {
  const store = createMemoryPersistence();
  if (events.length > 0) {
    store.records.push({ cursor: String(events.at(-1).seq), data: encodeRecord(events) });
  }
  return store;
}

function cloneStore(store) {
  return storeFromEvents(structuredClone(decodeEvents(store)));
}

function scriptedFetch(responses) {
  let index = 0;
  return async (_input, init = {}) => {
    if ((init.method ?? "GET") === "GET") {
      return new Response(
        JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] }),
        { status: 200, headers: { "content-type": "application/json" } },
      );
    }
    const next = responses[index++];
    assert.ok(next, `unexpected model request #${index}`);
    return sse(next);
  };
}

const toolReply = (id) => [
  { type: "tool-call", toolCallId: id, toolName: "work", input: {} },
  { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
];

const textReply = (text) => [
  { type: "text-delta", id: "answer", delta: text },
  { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
];

function startDuplicateSteer(list, turn, text, id, label) {
  const state = { label, outcome: null };
  const promise = turn.steer(text, id).then(
    (value) => (state.outcome = { ok: true, value }),
    (error) => (state.outcome = { ok: false, error }),
  );
  list.push({ state, promise });
}

async function assertDuplicatesRejected(list) {
  for (const { state, promise } of list) {
    await withTimeout(promise, state.label);
    assert.equal(
      state.outcome.ok,
      false,
      `${state.label}: expected rejection, got ${JSON.stringify(state.outcome.value)}`,
    );
    assert.match(state.outcome.error.message, /Invalid or repeated input id/, state.label);
  }
}

async function drainTurn(turn, label) {
  const consume = (async () => { for await (const _event of turn) {} })();
  const [result] = await withTimeout(Promise.all([turn.result, consume]), label);
  return result;
}

async function openAgent(persistence, responses, onWork, onEvent) {
  return createFxEngine({
    apiKey: "wasm-steer-ids-key",
    model: MODEL,
    wasm,
    persistence,
    fetch: scriptedFetch(responses),
    onEvent,
    tools: [{
      name: "work",
      description: "Run one scripted tool step",
      inputSchema: { type: "object", properties: {} },
      async execute() {
        return onWork ? onWork() : "OK";
      },
    }],
  });
}

async function assertJournalReopens(store, label, expectResumable = false) {
  let sawOpenInputIds = false;
  const check = await openAgent(cloneStore(store), [], null, (event) => {
    if (event.type === "acp.receive" && event.message?.result && "openInputIds" in event.message.result) {
      sawOpenInputIds = true;
    }
  });
  try {
    if (!expectResumable) {
      assert.equal(check.resume(), null, `${label}: expected no open turn after reopen`);
      assert.equal(sawOpenInputIds, false, `${label}: committed journal should omit openInputIds`);
    }
  } finally {
    await check.close();
  }
}

// 1. Same-process yield -> repeated resume -> commit -> next turn reuse.
let yieldedSnapshot;
{
  const store = createMemoryPersistence();
  let active;
  let step = 0;
  let steerOne;
  let steerTwo;
  let steerReuseOne;
  let steerReuseTwo;
  const dups = [];
  const agent = await openAgent(
    store,
    [toolReply("w1"), toolReply("w2"), toolReply("w3"), textReply("done-1"), toolReply("w4"), textReply("done-2")],
    async () => {
      step += 1;
      if (step === 1) {
        steerOne = active.steer("first", "s_one");
        steerOne.catch(() => {});
        return "DONE_1";
      }
      if (step === 2) {
        startDuplicateSteer(dups, active, "dup-1", "s_one", "same resume1 dup s_one");
        steerTwo = active.steer("second", "s_two");
        steerTwo.catch(() => {});
        return "DONE_2";
      }
      if (step === 3) {
        startDuplicateSteer(dups, active, "dup-1b", "s_one", "same resume2 dup s_one");
        startDuplicateSteer(dups, active, "dup-2", "s_two", "same resume2 dup s_two");
        return "DONE_3";
      }
      steerReuseOne = active.steer("reuse-1", "s_one");
      steerReuseOne.catch(() => {});
      steerReuseTwo = active.steer("reuse-2", "s_two");
      steerReuseTwo.catch(() => {});
      return "DONE_4";
    },
  );
  try {
    active = agent.prompt("turn one", { yieldAt: 1, turnId: "turn-same" });
    assert.equal((await drainTurn(active, "same turn1")).stopReason, "yielded");
    assert.deepEqual(await withTimeout(steerOne, "same s_one"), { id: "s_one" });
    yieldedSnapshot = cloneStore(store);

    if (only === "all" || only === "same") {
      // A turnId validation failure throws before clearing the open turn or its steer ids.
      assert.throws(() => agent.prompt("bad", { turnId: "bad id with spaces" }), TypeError);

      active = agent.resume({ yieldAt: 1 });
      assert.ok(active, "first resume returns a turn");
      assert.equal((await drainTurn(active, "same resume1")).stopReason, "yielded");
      assert.deepEqual(await withTimeout(steerTwo, "same s_two"), { id: "s_two" });

      // Resuming by matching turnId also retains open steer ids.
      active = agent.prompt("turn one", { turnId: "turn-same" });
      assert.equal((await drainTurn(active, "same resume2")).stopReason, "end_turn");

      await assertJournalReopens(store, "same-process after commit");
      await assertDuplicatesRejected(dups);
      const acceptedTurn1 = decodeEvents(store).filter((e) => e.type === "input_accepted").map((e) => e.data.id);
      assert.deepEqual(acceptedTurn1, ["s_one", "s_two"], "no duplicate input_accepted written");

      // Next turn may reuse both ids.
      active = agent.prompt("turn two");
      assert.equal((await drainTurn(active, "same turn2")).stopReason, "end_turn");
      assert.deepEqual(await withTimeout(steerReuseOne, "reuse s_one"), { id: "s_one" });
      assert.deepEqual(await withTimeout(steerReuseTwo, "reuse s_two"), { id: "s_two" });
      await assertJournalReopens(store, "same-process after next turn reuse");
    }
  } finally {
    await agent.close();
  }
}

// 2. Cross-process reopen -> resume -> yield -> resume -> commit -> next turn reuse.
if (only === "all" || only === "cross") {
  const store = cloneStore(yieldedSnapshot);
  let active;
  let step = 0;
  let steerCross;
  let steerReuse;
  const dups = [];
  const agent = await openAgent(
    store,
    [toolReply("c1"), toolReply("c2"), textReply("done-c1"), toolReply("c3"), textReply("done-c2")],
    async () => {
      step += 1;
      if (step === 1) {
        startDuplicateSteer(dups, active, "dup-cross-1", "s_one", "cross resume1 dup s_one");
        steerCross = active.steer("fresh-cross", "s_cross");
        steerCross.catch(() => {});
        return "DONE_C1";
      }
      if (step === 2) {
        startDuplicateSteer(dups, active, "dup-cross-1b", "s_one", "cross resume2 dup s_one");
        startDuplicateSteer(dups, active, "dup-cross-2", "s_cross", "cross resume2 dup s_cross");
        return "DONE_C2";
      }
      steerReuse = active.steer("reuse-cross", "s_one");
      steerReuse.catch(() => {});
      return "DONE_C3";
    },
  );
  try {
    active = agent.resume({ yieldAt: 1 });
    assert.ok(active, "cross-process resume returns a turn");
    assert.equal((await drainTurn(active, "cross resume1")).stopReason, "yielded");
    assert.deepEqual(await withTimeout(steerCross, "s_cross"), { id: "s_cross" });

    active = agent.resume();
    assert.ok(active, "cross-process second resume returns a turn");
    assert.equal((await drainTurn(active, "cross resume2")).stopReason, "end_turn");

    await assertJournalReopens(store, "cross-process after commit");
    await assertDuplicatesRejected(dups);
    const accepted = decodeEvents(store).filter((e) => e.type === "input_accepted").map((e) => e.data.id);
    assert.deepEqual(accepted, ["s_one", "s_cross"], "cross-process wrote no duplicate input_accepted");

    active = agent.prompt("turn two after reopen");
    assert.equal((await drainTurn(active, "cross turn2")).stopReason, "end_turn");
    assert.deepEqual(await withTimeout(steerReuse, "reuse cross s_one"), { id: "s_one" });
    await assertJournalReopens(store, "cross-process after next turn reuse");
  } finally {
    await agent.close();
  }
}

// 3. Cross-process reopen with placed, withdrawn, and pending steer ids in the open turn.
if (only === "all" || only === "pending") {
  const baseEvents = structuredClone(decodeEvents(yieldedSnapshot));
  const last = baseEvents.at(-1);
  const v = baseEvents.find((e) => e.type === "input_accepted").v;
  baseEvents.push(
    { v, seq: last.seq + 1, turn: last.turn, type: "input_accepted", data: { id: "s_withdrawn", kind: "steer", text: "drop" } },
    { v, seq: last.seq + 2, turn: last.turn, type: "input_withdrawn", data: { id: "s_withdrawn" } },
    { v, seq: last.seq + 3, turn: last.turn, type: "input_accepted", data: { id: "s_pending", kind: "steer", text: "wait" } },
  );
  const store = storeFromEvents(baseEvents);
  let active;
  let steerFresh;
  const dups = [];
  const agent = await openAgent(store, [toolReply("p1"), textReply("done-p")], async () => {
    startDuplicateSteer(dups, active, "dup-placed", "s_one", "pending dup s_one");
    startDuplicateSteer(dups, active, "dup-withdrawn", "s_withdrawn", "pending dup s_withdrawn");
    startDuplicateSteer(dups, active, "dup-pending", "s_pending", "pending dup s_pending");
    steerFresh = active.steer("fresh", "s_fresh");
    steerFresh.catch(() => {});
    return "DONE_P1";
  });
  try {
    active = agent.resume();
    assert.ok(active, "reopen with pending/withdrawn is resumable");
    assert.equal((await drainTurn(active, "pending resume")).stopReason, "end_turn");
    assert.deepEqual(await withTimeout(steerFresh, "s_fresh"), { id: "s_fresh" });
    await assertJournalReopens(store, "cross-process with withdrawn and pending");
    await assertDuplicatesRejected(dups);
  } finally {
    await agent.close();
  }
}

// 4. Abandoning an open turn (non-resume prompt) allows reusing s_one in the new turn
//    and commits the abandoned turn before recording the new input_accepted.
if (only === "all" || only === "abandon") {
  for (const mode of ["cross-process", "same-process"]) {
    let agent;
    let store;
    let active;
    if (mode === "same-process") {
      store = createMemoryPersistence();
      let step = 0;
      let steerOne;
      agent = await openAgent(store, [toolReply("a1"), toolReply("a2"), textReply("done-a")], async () => {
        step += 1;
        if (step === 1) {
          steerOne = active.steer("first", "s_one");
          steerOne.catch(() => {});
        }
        return `DONE_A${step}`;
      });
      active = agent.prompt("turn one", { yieldAt: 1 });
      assert.equal((await drainTurn(active, `${mode} yield`)).stopReason, "yielded");
      assert.deepEqual(await withTimeout(steerOne, `${mode} s_one`), { id: "s_one" });
    } else {
      store = cloneStore(yieldedSnapshot);
      agent = await openAgent(store, [toolReply("a2"), textReply("done-a")], async () => "DONE_A2");
    }
    try {
      active = agent.prompt("abandon and start new");
      // Steer immediately before the core finishes committing the abandoned turn.
      const steerAgain = active.steer("reused after abandon", "s_one");
      steerAgain.catch(() => {});
      assert.equal((await drainTurn(active, `${mode} abandon`)).stopReason, "end_turn");
      assert.deepEqual(await withTimeout(steerAgain, `${mode} reuse s_one`), { id: "s_one" });
      const events = decodeEvents(store);
      const commitIdx = events.findIndex((e) => e.type === "turn_committed");
      const secondAcceptIdx = events.findLastIndex((e) => e.type === "input_accepted" && e.data?.id === "s_one");
      assert.ok(commitIdx >= 0 && secondAcceptIdx > commitIdx, `${mode}: abandoned turn commits before new input_accepted`);
      await assertJournalReopens(store, `${mode} after abandon`);
    } finally {
      await agent.close();
    }
  }
}

console.log(`PASS test-wasm-steer-resume-ids (${only})`);
