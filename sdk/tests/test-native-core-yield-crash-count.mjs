#!/usr/bin/env node
// Resuming a yielded turn on the same native engine keeps the open turn's crash
// count instead of resetting it to zero, so a later crash still reaches the
// crash-loop stop.
//
//   node sdk/tests/test-native-core-yield-crash-count.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, createMemoryPersistence } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const nativeAddon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const MODEL = "sdk/yield-crash-model";
const decoder = new TextDecoder();
const decodeEvents = (data) => JSON.parse(decoder.decode(data)).events;

function toolResultCount(prompt) {
  let count = 0;
  for (const message of prompt) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content) {
      if (part.type === "tool-result") count += 1;
    }
  }
  return count;
}

const sse = (...frames) => new Response(
  [...frames.map((frame) => `data: ${JSON.stringify(frame)}\n\n`), "data: [DONE]\n\n"].join(""),
  { headers: { "content-type": "text/event-stream" } },
);

const chatRequests = [];
let nextCall = 1;
async function fakeFetch(_url, init = {}) {
  if (String(init.method ?? "GET").toUpperCase() === "GET") {
    return Response.json({ object: "list", data: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
  }
  const body = JSON.parse(decoder.decode(init.body));
  chatRequests.push(body);
  if (toolResultCount(body.prompt) < 4) {
    const id = `call-${nextCall++}`;
    return sse(
      { type: "tool-call", toolCallId: id, toolName: "lookup", input: { key: id } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    );
  }
  return sse(
    { type: "text-delta", delta: "done" },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  );
}

const lookup = {
  name: "lookup",
  description: "Looks up a test key",
  inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
  execute: async ({ key }) => `value:${key}`,
};

function recordStates(store) {
  const states = [];
  const allEvents = [];
  const append = store.append.bind(store);
  store.append = async (input) => {
    const out = await append(input);
    const events = decodeEvents(input.data);
    allEvents.push(...events);
    states.push({
      events,
      records: store.records.map((record) => ({ ...record, data: record.data.slice() })),
    });
    return out;
  };
  return { states, allEvents };
}

function cloneStore(state) {
  const copy = createMemoryPersistence();
  copy.records.push(...state.records.map((record) => ({ ...record, data: record.data.slice() })));
  return copy;
}

const engineOptions = (persistence) => ({
  backend: "native",
  nativeAddon,
  fetch: fakeFetch,
  apiKey: "yield-crash-count-key",
  model: MODEL,
  tools: [lookup],
  persistence,
});

async function drainTurn(turn) {
  for await (const _ of turn) {}
  return turn.result;
}

// 1. Capture a turn right after its first tool_intent (simulating crash 1).
const first = createMemoryPersistence();
const firstLog = recordStates(first);
const origin = await createFxEngine(engineOptions(first));
assert.equal((await drainTurn(origin.prompt("keep using the tool"))).stopReason, "end_turn");
await origin.close();
const crashedOnce = firstLog.states.find((state) => state.events.some((event) => event.type === "tool_intent"));
assert.ok(crashedOnce, "expected tool_intent in initial journal");

// 2. Resume once to record turn_resumed { crashes: 1 }, then stop there (simulating crash 2).
const second = cloneStore(crashedOnce);
const secondLog = recordStates(second);
const firstResume = await createFxEngine(engineOptions(second));
assert.equal((await drainTurn(firstResume.resume())).stopReason, "end_turn");
await firstResume.close();
const withOneCrash = secondLog.states.find((state) => state.events.some(
  (event) => event.type === "turn_resumed" && event.data?.crashes === 1,
));
assert.ok(withOneCrash, "expected turn_resumed with crashes: 1");

// 3. Resume on one engine with yieldAt: Date.now(), then resume again on the same engine.
const third = cloneStore(withOneCrash);
const thirdLog = recordStates(third);
const sameEngine = await createFxEngine(engineOptions(third));
const yielded = await drainTurn(sameEngine.resume({ yieldAt: Date.now() }));
assert.equal(yielded.stopReason, "yielded");
assert.ok(
  thirdLog.allEvents.some((event) => event.type === "turn_resumed" && event.data?.crashes === 2),
  "expected turn_resumed with crashes: 2 before yield",
);

const beforeSameEngineResume = thirdLog.allEvents.length;
const beforeSameEngineStates = thirdLog.states.length;
const finished = await drainTurn(sameEngine.resume());
assert.equal(finished.stopReason, "end_turn");
await sameEngine.close();

const resumedAfterYield = thirdLog.allEvents
  .slice(beforeSameEngineResume)
  .filter((event) => event.type === "turn_resumed");
assert.equal(resumedAfterYield.length, 1, "expected one turn_resumed on same-engine resume");
assert.equal(
  resumedAfterYield[0].data?.crashes,
  2,
  `expected crashes: 2 after yield on same engine, got ${JSON.stringify(resumedAfterYield[0].data)}`,
);

// 4. Reopen right after that in-process resume (simulating crash 3) and expect crash_loop.
const crashedAfterYieldResume = thirdLog.states
  .slice(beforeSameEngineStates)
  .find((state) => state.events.some((event) => event.type === "turn_resumed"));
assert.ok(crashedAfterYieldResume, "expected state containing post-yield turn_resumed");

const fourth = cloneStore(crashedAfterYieldResume);
const fourthLog = recordStates(fourth);
const guarded = await createFxEngine(engineOptions(fourth));
const requestsBeforeGuard = chatRequests.length;
const isCrashLoop = (error) => error?.code === "crash_loop" && /crashed fx three times/.test(error.message);
const guardedTurn = guarded.resume();
await assert.rejects((async () => { for await (const _ of guardedTurn) {} })(), isCrashLoop);
await assert.rejects(guardedTurn.result, isCrashLoop);
assert.equal(chatRequests.length, requestsBeforeGuard, "expected no model request on crash_loop");
assert.ok(
  fourthLog.allEvents.some((event) => event.type === "turn_resumed" && event.data?.crashes === 3),
  "expected turn_resumed with crashes: 3 at crash_loop",
);
await guarded.close();

console.log("native yield crash count passed");
