#!/usr/bin/env node
// Folding a journal keeps a yielded turn yielded across queued input and
// history compaction, and drops earlier tool intents once a later progress
// replaces or supersedes them while preserving in-flight tool intents.
//
//   node sdk/tests/test-native-core-fold-yield.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const fixture = JSON.parse(readFileSync(resolve(scriptDir, "fixtures/libfx-journal-v1.json"), "utf8"));
const baseProgress = structuredClone(fixture.plain.events[0].data);
baseProgress.authority.model = "native/test-model";
const committedTurn = structuredClone(fixture.plain.events[2].data);
const MODEL = "native/test-model";
const STEP_MS = 10_000;

const encodeRecord = (events) => new TextEncoder().encode(JSON.stringify({ format: "libfx-journal-v1", events }));
const decodeRecord = (data) => JSON.parse(new TextDecoder().decode(data)).events;
const lookup = {
  name: "lookup",
  description: "Looks up a key",
  idempotent: false,
  inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
  execute: async ({ key }) => `value of ${key}`,
};

function makeJournal(initial) {
  const events = initial.map((event) => structuredClone(event));
  const headOf = () => (events.length ? String(events.at(-1).seq) : null);
  return {
    events,
    persistence: {
      async load() {
        return { journal: events.length ? [{ cursor: headOf(), data: encodeRecord(events) }] : [] };
      },
      async append({ data }) {
        const batch = decodeRecord(data);
        events.push(...batch);
        return { cursor: String(batch.at(-1).seq) };
      },
    },
  };
}

function progressEvent(seq, turn, extra = {}) {
  return { v: 1, seq, turn, type: "turn_progress", data: structuredClone(baseProgress), model: MODEL, ...extra };
}

function makeFetch(requests) {
  return async (_url, init = {}) => {
    if (String(init.method ?? "GET").toUpperCase() === "GET") {
      return Response.json({ object: "list", data: [{ id: MODEL, type: "language" }] });
    }
    requests.push(JSON.parse(String(init.body)));
    const frames = [
      { type: "text-delta", id: "r", delta: "resumed ok" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    ];
    return new Response(frames.map((frame) => `data: ${JSON.stringify(frame)}\n\n`).join("") + "data: [DONE]\n\n", {
      headers: { "content-type": "text/event-stream" },
    });
  };
}

async function openAndResume(home, workspace, initial, { onAmbiguous } = {}) {
  const journal = makeJournal(initial);
  const requests = [];
  const agent = await createFxEngine({
    backend: "native",
    nativeAddon: addonPath,
    apiKey: "fold-yield-test-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    tools: [lookup],
    persistence: journal.persistence,
    fetch: makeFetch(requests),
  });
  try {
    const turn = agent.resume(onAmbiguous ? { onAmbiguous } : undefined);
    if (!turn) return { resumed: false, events: journal.events, turnEvents: [], requests };
    const turnEvents = [];
    for await (const event of turn) turnEvents.push(event);
    const result = await turn.result;
    return { resumed: true, result, events: journal.events, turnEvents, requests };
  } finally {
    await agent.close();
  }
}

function resumeCrashes(events) {
  return events.filter((event) => event.type === "turn_resumed").map((event) => event.data.crashes);
}

// Lightweight raw core helper to check `libfx/journal_open` fields across many seeded sequences.
function openRawCore(home, workspace) {
  const addon = createRequire(import.meta.url)(addonPath);
  const core = addon.createCore({ apiKey: "fold-yield-raw-key", model: MODEL, home, workspaceRoot: workspace, gatewayChatUrl: "http://127.0.0.1:9/chat" });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const waiters = new Set();
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const message = JSON.parse(line);
      if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const call = (method, params) => new Promise((resolveAnswer, rejectAnswer) => {
    const id = nextId++;
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (!answers.has(id)) return;
      settle();
      const answer = answers.get(id);
      assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
      resolveAnswer(answer.result);
    };
    const expire = () => {
      settle();
      rejectAnswer(new Error(`timed out waiting for ${method}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    send({ id, method, params });
    pump();
  });
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return { core, addon, call, close };
}

function mulberry32(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const home = mkdtempSync(join(tmpdir(), "fx-fold-yield-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-fold-yield-workspace-"));
try {
  // 1. Non-advancing events keep a yielded turn yielded (crashes: 0 on resume, no interruption notice).
  for (const [label, tail] of [
    ["input_accepted", [{ v: 1, seq: 3, turn: 1, type: "input_accepted", data: { id: "in-1", kind: "steer", text: "keep it short" } }]],
    ["input_accepted + input_withdrawn", [
      { v: 1, seq: 3, turn: 1, type: "input_accepted", data: { id: "in-1", kind: "steer", text: "keep it short" } },
      { v: 1, seq: 4, turn: 1, type: "input_withdrawn", data: { id: "in-1" } },
    ]],
    ["history_replaced", [{ v: 1, seq: 3, turn: 1, type: "history_replaced", data: [structuredClone(committedTurn)] }]],
  ]) {
    const out = await openAndResume(home, workspace, [
      progressEvent(1, 1),
      { v: 1, seq: 2, turn: 1, type: "turn_yielded" },
      ...tail,
    ]);
    assert.equal(out.resumed, true, label);
    assert.equal(out.result.stopReason, "end_turn", label);
    assert.deepEqual(resumeCrashes(out.events), [0], `${label}: yielded turn must not count as a crash`);
    assert.ok(!JSON.stringify(out.requests[0]).includes("unexpected session interruption"), `${label}: yielded turn must not add interruption notice`);
  }

  // 2. Advancing, resuming, or ending events clear yielded.
  for (const [label, event, expectedCrashes] of [
    ["turn_resumed", { v: 5, seq: 3, turn: 1, type: "turn_resumed", data: { crashes: 0 } }, [0, 1]],
    ["turn_progress", progressEvent(3, 1), [1]],
  ]) {
    const out = await openAndResume(home, workspace, [
      progressEvent(1, 1),
      { v: 1, seq: 2, turn: 1, type: "turn_yielded" },
      event,
    ]);
    assert.equal(out.resumed, true, label);
    assert.equal(out.result.stopReason, "end_turn", label);
    assert.deepEqual(resumeCrashes(out.events), expectedCrashes, `${label}: yield must be cleared`);
  }
  const committed = await openAndResume(home, workspace, [
    progressEvent(1, 1),
    { v: 1, seq: 2, turn: 1, type: "turn_yielded" },
    { v: 1, seq: 3, turn: 1, type: "turn_committed", data: structuredClone(committedTurn) },
  ]);
  assert.equal(committed.resumed, false, "turn_committed ends the yielded turn");

  // 3. Compacted full turn_progress (tool_steps: []) after tool_intent does not resurrect call-1.
  const askedCompacted = [];
  const compacted = await openAndResume(home, workspace, [
    progressEvent(1, 1),
    { v: 1, seq: 2, turn: 1, type: "tool_intent", data: [{ id: "call-1", name: "lookup", arguments_json: "{\"key\":\"alpha\"}", provider_result: null }] },
    { v: 2, seq: 3, turn: 1, type: "tool_result", data: { id: "call-1", name: "lookup", status: "success", output: "value of alpha" } },
    { v: 1, seq: 4, turn: 1, type: "history_replaced", data: [structuredClone(committedTurn)] },
    progressEvent(5, 1),
  ], { onAmbiguous: (call) => { askedCompacted.push(call.executionId); } });
  assert.equal(compacted.resumed, true);
  assert.equal(compacted.result.stopReason, "end_turn");
  assert.deepEqual(askedCompacted, [], "compacted tool intent must not be reported as ambiguous");
  assert.deepEqual(compacted.turnEvents.filter((event) => event.type === "tool_end"), [], "compacted tool intent must not emit tool_end");

  // 4. V1 in-flight tool_intent (no subsequent turn_progress) stays ambiguous.
  const askedInFlight = [];
  const inFlight = await openAndResume(home, workspace, fixture.plain.events, {
    onAmbiguous: (call) => { askedInFlight.push(call.executionId); },
  });
  assert.equal(inFlight.resumed, true);
  assert.equal(inFlight.result.stopReason, "end_turn");
  assert.deepEqual(askedInFlight, ["call-1"], "in-flight v1 tool intent must stay ambiguous");

  // 5. Fixed-seed random sequences of yield/input/withdraw/progress through libfx/journal_open.
  const rng = mulberry32(0x13579bdf);
  const raw = openRawCore(home, workspace);
  try {
    await raw.call("initialize", { protocolVersion: 1, clientCapabilities: {} });
    for (let trial = 0; trial < 30; trial += 1) {
      const length = 1 + Math.floor(rng() * 18);
      const events = [];
      let open = false;
      let expectedYielded = false;
      let nextInput = 0;
      const active = [];
      for (let seq = 1; seq <= length; seq += 1) {
        const pick = Math.floor(rng() * 6);
        if (pick === 0 || (!open && (pick === 1 || pick === 5)) || (pick === 3 && active.length === 0)) {
          open = true;
          expectedYielded = false;
          events.push(progressEvent(seq, 1));
        } else if (pick === 1) {
          expectedYielded = true;
          events.push({ v: 1, seq, turn: 1, type: "turn_yielded" });
        } else if (pick === 2) {
          const id = `in-${nextInput++}`;
          active.push(id);
          events.push({ v: 1, seq, turn: 1, type: "input_accepted", data: { id, kind: rng() < 0.5 ? "steer" : "follow_up", text: "hi" } });
        } else if (pick === 3) {
          const idx = Math.floor(rng() * active.length);
          const [id] = active.splice(idx, 1);
          events.push({ v: 1, seq, turn: 1, type: "input_withdrawn", data: { id } });
        } else if (pick === 4) {
          events.push({ v: 1, seq, turn: 1, type: "history_replaced", data: [structuredClone(committedTurn)] });
        } else {
          expectedYielded = false;
          events.push({ v: 5, seq, turn: 1, type: "turn_resumed", data: { crashes: 0 } });
        }
      }
      const sessionId = `fuzz-${trial}`;
      await raw.call("libfx/new", { sessionId });
      raw.addon.writeCoreAttachment(raw.core, 1, Buffer.from(JSON.stringify(events)));
      const opened = await raw.call("libfx/journal_open", { sessionId, journalAttachment: 1 });
      assert.equal(opened.yielded === true, expectedYielded, `trial ${trial}: ${events.map((e) => e.type).join(",")}`);
    }
  } finally {
    await raw.close();
  }
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
console.log("native journal fold yield and tool intent tests passed");
