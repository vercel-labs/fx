#!/usr/bin/env node
// Prompt frame sizing, journal settlement on answered errors, resume state
// preservation on validation throws, idempotent close, and cancel cleanup.
//
//   node sdk/tests/test-native-core-engine-lifecycle.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, createMemoryPersistence } from "../node.js";
import { createFxEngine as createScriptedEngine, coreAnswered, engineInternals, persistenceImages } from "../fx-sdk.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const realAddon = createRequire(import.meta.url)(addonPath);
const MAX_FRAME = 8 * 1024 * 1024;
const MODEL = "native/test-model";
const PNG_BYTES = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=",
  "base64",
);
const decoder = new TextDecoder();
const encoder = new TextEncoder();

const deadline = setTimeout(() => {
  console.error("engine lifecycle test timed out");
  process.exit(1);
}, 25_000);
deadline.unref();

const root = mkdtempSync(resolve(tmpdir(), "libfx-engine-lifecycle-"));
let passed = 0;
const failures = [];

async function run(name, fn) {
  try {
    await fn();
    passed += 1;
    console.log(`ok - ${name}`);
  } catch (error) {
    failures.push({ name, error });
    console.error(`FAIL - ${name}: ${error?.stack || error}`);
  }
}

function makeRng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function deferred() {
  let resolvePromise;
  let rejectPromise;
  const promise = new Promise((res, rej) => {
    resolvePromise = res;
    rejectPromise = rej;
  });
  return { promise, resolve: resolvePromise, reject: rejectPromise };
}

function makeImageStore() {
  const blobs = new Map();
  return {
    blobs,
    async put(name, bytes) { blobs.set(name, new Uint8Array(bytes)); },
    async get(name) { return blobs.get(name); },
  };
}

function makeGatedPersistence({ onAppend, images } = {}) {
  const base = createMemoryPersistence();
  const store = {
    records: base.records,
    load: (args) => base.load(args),
    saveCheckpoint: (args) => base.saveCheckpoint(args),
    async append(args) {
      if (onAppend) await onAppend(args);
      return base.append(args);
    },
  };
  if (images) store[persistenceImages] = images;
  return store;
}

function createScriptedRuntime(config = {}) {
  let handler = null;
  let resolveExit;
  let isExited = false;
  let closeStdinCalls = 0;
  let discardAttachmentCalls = 0;
  let cancelHostFetchCalls = 0;
  let abortHostEffectsCalls = 0;
  const attachments = new Map();
  const writes = [];
  const exited = new Promise((res) => { resolveExit = res; });
  const exit = (code = 0) => {
    if (isExited) return;
    isExited = true;
    resolveExit(code);
  };
  const deliver = (message) => queueMicrotask(() => handler?.(message));
  const runtime = {
    exited,
    setLineHandler(fn) { handler = fn; },
    write(data) {
      const message = JSON.parse(data);
      writes.push({ raw: data, bytes: Buffer.byteLength(data, "utf8"), message });
      if (config.onWrite) {
        const handled = config.onWrite(message, { data, deliver, exit, runtime });
        if (handled === true) return;
      }
      if (message.method === "initialize") deliver({ id: message.id, result: {} });
      else if (message.method === "libfx/new") deliver({ id: message.id, result: { sessionId: config.sessionId ?? message.params?.sessionId ?? "session-1" } });
      else if (message.method === "libfx/journal_open") deliver({ id: message.id, result: config.journalOpen ?? { turns: 0, resumable: false } });
      else if (message.method === "session/prompt") deliver({ id: message.id, result: { stopReason: "end_turn" } });
    },
    writeAttachment(id, bytes) { attachments.set(id, new Uint8Array(bytes)); },
    discardAttachments() { discardAttachmentCalls += 1; attachments.clear(); },
    closeStdin() {
      closeStdinCalls += 1;
      if (config.throwClosedOnRepeat && (isExited || closeStdinCalls > 1)) {
        const error = new Error("native runtime is closed");
        error.code = "LIBFX_NATIVE_CLOSED";
        throw error;
      }
      if (!config.deferExitOnClose) exit(0);
    },
    cancelHostFetch() {
      cancelHostFetchCalls += 1;
      config.onCancelHostFetch?.();
    },
    abortHostEffects() {
      abortHostEffectsCalls += 1;
      config.onAbortHostEffects?.();
    },
  };
  return {
    runtime,
    deliver,
    exit,
    writes,
    attachments,
    stats: () => ({
      closeStdinCalls,
      discardAttachmentCalls,
      cancelHostFetchCalls,
      abortHostEffectsCalls,
      isExited,
    }),
  };
}

function catalogFetch(onPost) {
  return (input, init) => {
    if (init.method === "GET") {
      return Response.json({ object: "list", data: [{ id: MODEL, type: "language" }] });
    }
    return onPost(input, init);
  };
}

async function flushMicrotasks(count = 12) {
  for (let i = 0; i < count; i += 1) await Promise.resolve();
}

// 1. Prompt frame sizing: envelope with max sessionId, turnId, yieldAt on real native addon.
await run("native prompt rejects frame overflowing 8 MiB with max sessionId, turnId, and yieldAt", async () => {
  const sessionId = "s".repeat(255);
  const turnId = "t".repeat(128);
  let postCalls = 0;
  const agent = await createFxEngine({
    nativeAddon: addonPath,
    backend: "native",
    home: root,
    workspaceRoot: root,
    apiKey: "test-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    sessionId,
    persistence: createMemoryPersistence(),
    fetch: catalogFetch(() => {
      postCalls += 1;
      return new Promise(() => {});
    }),
  });
  try {
    // Fits within the old 128-byte envelope when sessionId/turnId/yieldAt are ignored,
    // but exceeds 8 MiB once serialized into the JSON-RPC prompt frame.
    const text = "a".repeat(MAX_FRAME - 240);
    assert.throws(
      () => agent.prompt(text, { turnId, yieldAt: Date.now() + 60_000 }),
      (error) => error instanceof RangeError && /frame limit/.test(error.message),
    );
    assert.equal(postCalls, 0);
  } finally {
    await agent.close();
  }
});

function projectedBytes(text, imgCount) {
  const projected = [
    { type: "text", text },
    ...Array.from({ length: imgCount }, () => ({
      type: "image",
      mimeType: "image/png",
      _meta: { fx: { attachment: 0xffffffff } },
    })),
  ];
  return encoder.encode(JSON.stringify({ sessionId: "", prompt: projected })).length;
}

// 2. Prompt frame sizing: stored image names and exact UTF-8 byte guard in send().
await run("scripted prompt rejects stored-image overhead and exact UTF-8 overflow before runtime.write", async () => {
  const images = makeImageStore();
  const persistence = makeGatedPersistence({ images });
  const scripted = createScriptedRuntime({ sessionId: "s".repeat(255) });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    sessionId: "s".repeat(255),
    persistence,
    runtimeFactory: () => scripted.runtime,
  });
  try {
    const imageBlocks = Array.from({ length: 8 }, () => ({
      type: "image",
      data: PNG_BYTES,
      mimeType: "image/png",
    }));
    const encodedImageBytes = 8 * Math.ceil(PNG_BYTES.byteLength / 3) * 4;
    // Choose text length so old promptFrameSize (128-byte envelope) is MAX_FRAME - 10,
    // while the real wire frame with 8 stored SHA-256 names + envelope exceeds MAX_FRAME.
    const base = projectedBytes("", 8) + encodedImageBytes;
    const text = "b".repeat(MAX_FRAME - base - 138);
    assert.throws(
      () => agent.prompt([{ type: "text", text }, ...imageBlocks], { turnId: "t".repeat(128), yieldAt: Number.MAX_SAFE_INTEGER }),
      (error) => error instanceof RangeError && /frame limit/.test(error.message),
    );
    assert.equal(scripted.writes.filter((w) => w.message.method === "session/prompt").length, 0);
  } finally {
    await agent.close();
  }

  // Runtime returns an oversized sessionId beyond the envelope allowance: send()
  // must enforce exact UTF-8 byte length before runtime.write() and discard attachments.
  const longSession = createScriptedRuntime({ sessionId: "x".repeat(4096) });
  const agent2 = await createScriptedEngine({
    apiKey: "test-key",
    runtimeFactory: () => longSession.runtime,
  });
  try {
    // 2-byte UTF-8 character: UTF-16 length is half the UTF-8 byte length.
    const utf8Text = "é".repeat((MAX_FRAME - 3000) / 2);
    const turn = agent2.prompt([
      { type: "text", text: utf8Text },
      { type: "image", data: PNG_BYTES, mimeType: "image/png" },
    ]);
    await assert.rejects(
      turn.result,
      (error) => error instanceof RangeError && /frame limit/.test(error.message),
    );
    assert.equal(longSession.writes.filter((w) => w.message.method === "session/prompt").length, 0);
    assert.equal(longSession.attachments.size, 0, "staged attachments discarded after frame rejection");
    assert.ok(longSession.stats().discardAttachmentCalls >= 2);
  } finally {
    await agent2.close();
  }
});

// 3. Fixed-seed fuzz over prompt frame sizes near 8 MiB.
await run("fixed-seed fuzz never emits a session/prompt frame over 8 MiB", async () => {
  const rng = makeRng(0x5eeda11);
  const alphabet = ["a", "é", '"', "\\", "\n", "😀"];
  for (let trial = 0; trial < 20; trial += 1) {
    const sidLen = 1 + Math.floor(rng() * 255);
    const tidLen = 1 + Math.floor(rng() * 128);
    const sessionId = "s".repeat(sidLen);
    const turnId = "t".repeat(tidLen);
    const withYield = rng() < 0.5;
    const withImage = rng() < 0.5;
    const imgCount = withImage ? 1 + Math.floor(rng() * 8) : 0;
    const images = withImage ? makeImageStore() : undefined;
    const persistence = makeGatedPersistence({ images });
    const scripted = createScriptedRuntime({ sessionId });
    const agent = await createScriptedEngine({
      apiKey: "test-key",
      sessionId,
      persistence,
      runtimeFactory: () => scripted.runtime,
    });
    try {
      // Pick a small sample of escaped/multi-byte chars appended to an ASCII body
      // so the total hovers near MAX_FRAME without spending seconds in JSON escaping.
      let suffix = "";
      for (let i = 0; i < 16; i += 1) suffix += alphabet[Math.floor(rng() * alphabet.length)];
      const encodedImageBytes = imgCount * Math.ceil(PNG_BYTES.byteLength / 3) * 4;
      const base = projectedBytes(suffix, imgCount) + encodedImageBytes;
      const targetMargin = trial === 0 ? 4096 : 128 + Math.floor(rng() * 500);
      const padLen = Math.max(1, MAX_FRAME - base - targetMargin);
      const text = "a".repeat(padLen) + suffix;
      const blocks = [
        { type: "text", text },
        ...Array.from({ length: imgCount }, () => ({ type: "image", data: PNG_BYTES, mimeType: "image/png" })),
      ];
      const opts = { turnId, ...(withYield ? { yieldAt: 1_800_000_000_000 } : {}) };
      let syncThrew = false;
      let turn;
      try {
        turn = agent.prompt(blocks, opts);
      } catch (error) {
        syncThrew = true;
        assert.ok(error instanceof RangeError && /frame limit/.test(error.message), `trial ${trial}: ${error}`);
      }
      if (!syncThrew) {
        try {
          const result = await turn.result;
          assert.equal(result.stopReason, "end_turn");
        } catch (error) {
          assert.ok(error instanceof RangeError && /frame limit/.test(error.message), `trial ${trial}: ${error}`);
        }
      }
      const promptWrites = scripted.writes.filter((w) => w.message.method === "session/prompt");
      for (const written of promptWrites) {
        assert.ok(
          written.bytes <= MAX_FRAME,
          `trial ${trial}: wrote ${written.bytes} bytes (limit ${MAX_FRAME})`,
        );
      }
      if (trial === 0) assert.equal(promptWrites.length, 1, "comfortably sized prompt should be sent");
    } finally {
      await agent.close();
    }
  }
});

// 4. Core-answered errors (including crash_loop) settle the journal and note turn ended.
await run("crash_loop waits for journalSettled and records turn ended on retry", async () => {
  const gate = deferred();
  let appendCalls = 0;
  const persistence = makeGatedPersistence({
    async onAppend() {
      appendCalls += 1;
      await gate.promise;
    },
  });
  const scripted = createScriptedRuntime({
    journalOpen: { turns: 1, resumable: true, openTurnId: "turn-crash", runningCalls: [] },
    onWrite(message, { deliver }) {
      if (message.method !== "session/prompt") return false;
      deliver({
        jsonrpc: "2.0",
        method: "libfx/journal_append",
        params: {
          sessionId: "session-1",
          barrier: false,
          events: [{ v: 5, seq: 1, turn: 1, type: "turn_committed", data: { kind: "interrupted" } }],
        },
      });
      deliver({
        jsonrpc: "2.0",
        id: message.id,
        error: { code: -32001, message: "stopped after repeated crashes", data: { code: "crash_loop" } },
      });
      return true;
    },
  });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    persistence,
    runtimeFactory: () => scripted.runtime,
  });
  try {
    const turn = agent.resume();
    assert.ok(turn);
    let settled = false;
    const outcome = turn.result.then(
      (value) => { settled = true; return { ok: true, value }; },
      (error) => { settled = true; return { ok: false, error }; },
    );
    await flushMicrotasks();
    assert.equal(appendCalls, 1, "journal append started");
    assert.equal(settled, false, "turn.result must wait for pending journal append");
    gate.resolve();
    const res = await outcome;
    assert.equal(res.ok, false);
    assert.equal(res.error.code, "crash_loop");

    // Retrying the same turnId returns an already-ended turn without sending another prompt.
    const promptsBefore = scripted.writes.filter((w) => w.message.method === "session/prompt").length;
    const retried = agent.prompt("retry", { turnId: "turn-crash" });
    await retried.result;
    assert.equal(scripted.writes.filter((w) => w.message.method === "session/prompt").length, promptsBefore);
  } finally {
    gate.resolve();
    await agent.close().catch(() => {});
  }
});

await run("crash_loop reports journal append failure when pending append fails", async () => {
  const gate = deferred();
  const persistence = makeGatedPersistence({ onAppend: () => gate.promise });
  const scripted = createScriptedRuntime({
    journalOpen: { turns: 1, resumable: true, openTurnId: "turn-crash-fail", runningCalls: [] },
    onWrite(message, { deliver }) {
      if (message.method !== "session/prompt") return false;
      deliver({
        jsonrpc: "2.0",
        method: "libfx/journal_append",
        params: {
          sessionId: "session-1",
          barrier: false,
          events: [{ v: 5, seq: 1, turn: 1, type: "turn_committed", data: { kind: "interrupted" } }],
        },
      });
      deliver({
        jsonrpc: "2.0",
        id: message.id,
        error: { code: -32001, message: "stopped after repeated crashes", data: { code: "crash_loop" } },
      });
      return true;
    },
  });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    persistence,
    runtimeFactory: () => scripted.runtime,
  });
  try {
    const turn = agent.resume();
    await flushMicrotasks();
    gate.reject(new Error("disk full"));
    await assert.rejects(
      turn.result,
      (error) => error.code === "FX_JOURNAL_APPEND_FAILED" && error.cause?.message === "disk full",
    );
  } finally {
    gate.resolve();
    await agent.close().catch(() => {});
  }
});

await run("generic core-answered RPC error waits for journalSettled and records turn ended", async () => {
  const gate = deferred();
  const persistence = makeGatedPersistence({ onAppend: () => gate.promise });
  const scripted = createScriptedRuntime({
    onWrite(message, { deliver }) {
      if (message.method !== "session/prompt") return false;
      deliver({
        jsonrpc: "2.0",
        method: "libfx/journal_append",
        params: {
          sessionId: "session-1",
          barrier: false,
          events: [{ v: 5, seq: 1, turn: 1, type: "turn_progress_cleared", data: {} }],
        },
      });
      deliver({
        jsonrpc: "2.0",
        id: message.id,
        error: { code: -32602, message: "model unavailable" },
      });
      return true;
    },
  });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    persistence,
    runtimeFactory: () => scripted.runtime,
  });
  try {
    const turn = agent.prompt("hello", { turnId: "turn-err" });
    let settled = false;
    const outcome = turn.result.then(
      () => { settled = true; },
      (error) => { settled = true; return error; },
    );
    await flushMicrotasks();
    assert.equal(settled, false, "turn.result must wait for pending journal append");
    gate.resolve();
    const error = await outcome;
    assert.equal(error.message, "model unavailable");
    const promptsBefore = scripted.writes.filter((w) => w.message.method === "session/prompt").length;
    await agent.prompt("hello", { turnId: "turn-err" }).result;
    assert.equal(scripted.writes.filter((w) => w.message.method === "session/prompt").length, promptsBefore);
  } finally {
    gate.resolve();
    await agent.close().catch(() => {});
  }
});

// Real native addon check for crash_loop journal settlement.
await run("native crash_loop awaits pending journal append before rejecting turn.result", async () => {
  const recorded = [];
  let postIndex = 0;
  const setupPersistence = makeGatedPersistence({
    onAppend({ data }) {
      const parsed = JSON.parse(decoder.decode(data));
      recorded.push(...parsed.events);
    },
  });
  const first = await createFxEngine({
    nativeAddon: addonPath,
    backend: "native",
    home: root,
    workspaceRoot: root,
    apiKey: "test-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    persistence: setupPersistence,
    tools: [{
      name: "lookup",
      description: "look up a key",
      inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
      execute: async () => ({ content: "ok" }),
    }],
    fetch: catalogFetch(() => {
      postIndex += 1;
      const body = postIndex === 1
        ? 'data: {"type":"tool-call","toolCallId":"c1","toolName":"lookup","input":{"key":"k"}}\n\n'
          + 'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\ndata: [DONE]\n\n'
        : 'data: {"type":"text-delta","id":"a","delta":"done"}\n\n'
          + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\ndata: [DONE]\n\n';
      return new Response(body, { status: 200, headers: { "content-type": "text/event-stream" } });
    }),
  });
  try {
    const firstTurn = first.prompt("call lookup", { turnId: "native-crash-turn" });
    for await (const _ of firstTurn) {}
    await firstTurn.result;
  } finally {
    await first.close();
  }

  const intentIdx = recorded.findIndex((e) => e.type === "tool_intent");
  assert.ok(intentIdx >= 0, "expected tool_intent in recorded journal");
  const sliced = recorded.slice(0, intentIdx + 1);
  const last = sliced.at(-1);
  const seedEvents = [
    ...sliced,
    { v: last.v, seq: last.seq + 1, turn: last.turn, type: "turn_resumed", data: { crashes: 1 } },
    { v: last.v, seq: last.seq + 2, turn: last.turn, type: "turn_resumed", data: { crashes: 2 } },
  ];
  const base = createMemoryPersistence();
  await base.append({
    expected: null,
    idempotencyKey: "seed",
    data: encoder.encode(JSON.stringify({ format: "libfx-journal-v1", events: seedEvents })),
    barrier: true,
  });

  const gate = deferred();
  let gated = false;
  let sawAppend = deferred();
  const persistence = {
    load: (args) => base.load(args),
    saveCheckpoint: (args) => base.saveCheckpoint(args),
    async append(args) {
      if (!gated) {
        const text = decoder.decode(args.data);
        if (text.includes("turn_committed")) {
          gated = true;
          sawAppend.resolve();
          await gate.promise;
        }
      }
      return base.append(args);
    },
  };
  const second = await createFxEngine({
    nativeAddon: addonPath,
    backend: "native",
    home: root,
    workspaceRoot: root,
    apiKey: "test-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    persistence,
    fetch: catalogFetch(() => assert.fail("crash_loop must not call gateway")),
  });
  try {
    const turn = second.resume();
    assert.ok(turn);
    let settled = false;
    const outcome = turn.result.then(
      (v) => { settled = true; return { ok: true, v }; },
      (e) => { settled = true; return { ok: false, e }; },
    );
    await sawAppend.promise;
    await new Promise((res) => setImmediate(res));
    assert.equal(settled, false, "native crash_loop must wait for pending journal append");
    gate.resolve();
    const res = await outcome;
    assert.equal(res.ok, false);
    assert.equal(res.e.code, "crash_loop");
    const retried = second.prompt("retry after crash loop", { turnId: "native-crash-turn" });
    assert.equal((await retried.result).stopReason, "end_turn");
    assert.equal(second.resume(), null);
  } finally {
    gate.resolve();
    await second.close().catch(() => {});
  }
});

// 5. prompt() and resume() preserve resumable and ambiguousCalls on synchronous throws.
await run("prompt and resume preserve resumable and ambiguousCalls across throwing validations", async () => {
  const expectedCalls = [
    { executionId: "call-1", name: "lookup", input: { k: "v" } },
    { executionId: "call-2", name: "fetch", input: { u: "x" } },
  ];
  const scripted = createScriptedRuntime({
    journalOpen: {
      turns: 1,
      resumable: true,
      openTurnId: "turn-open",
      runningCalls: [
        { id: "call-1", name: "lookup", arguments: '{"k":"v"}' },
        { id: "call-2", name: "fetch", arguments: '{"u":"x"}' },
      ],
    },
  });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    persistence: createMemoryPersistence(),
    runtimeFactory: () => scripted.runtime,
  });
  try {
    const badCalls = [
      () => agent.resume({ onAmbiguous: () => { throw new Error("hook failed"); } }),
      () => agent.resume({ onAmbiguous: (c) => { if (c.executionId === "call-2") throw new Error("second failed"); return "rerun"; } }),
      () => agent.resume({ signal: "not-a-signal" }),
      () => agent.resume({ yieldAt: -1 }),
      () => agent.resume({ yieldAt: 1.5 }),
      () => agent.prompt("hi", { turnId: "turn-open", onAmbiguous: () => { throw new Error("prompt hook failed"); } }),
      () => agent.prompt("hi", { turnId: "turn-open", signal: 42 }),
      () => agent.prompt("hi", { turnId: "turn-open", yieldAt: 0 }),
      () => agent.prompt(""),
      () => agent.prompt("x".repeat(MAX_FRAME)),
      () => agent.prompt("hi", { signal: {} }),
      () => agent.prompt("hi", { yieldAt: -5 }),
    ];
    const rng = makeRng(0x4e1234);
    for (let i = 0; i < 30; i += 1) {
      const fn = i < badCalls.length ? badCalls[i] : badCalls[Math.floor(rng() * badCalls.length)];
      assert.throws(fn);
      assert.deepEqual(agent[engineInternals].openTurn, { id: "turn-open", calls: expectedCalls }, `step ${i}`);
      assert.equal(scripted.writes.filter((w) => w.message.method === "session/prompt").length, 0);
    }

    // Valid resume after all failed attempts still sees both calls.
    const seen = [];
    const resumed = agent.resume({
      onAmbiguous(call) {
        seen.push(call.executionId);
        return call.executionId === "call-1" ? "rerun" : "stop";
      },
    });
    assert.ok(resumed);
    assert.deepEqual(seen, ["call-1", "call-2"]);
    assert.equal(agent[engineInternals].openTurn, null);
    await resumed.result;
    const promptMsg = scripted.writes.find((w) => w.message.method === "session/prompt")?.message;
    assert.deepEqual(promptMsg.params._meta.fx.rerun, ["call-1"]);
  } finally {
    await agent.close();
  }
});

await run("re-entrant prompt inside throwing onAmbiguous does not restore resumable", async () => {
  let activePromptDeferred = deferred();
  const scripted = createScriptedRuntime({
    journalOpen: {
      turns: 1,
      resumable: true,
      openTurnId: "turn-open",
      runningCalls: [{ id: "call-1", name: "lookup", arguments: "{}" }],
    },
    onWrite(message, { deliver }) {
      if (message.method !== "session/prompt") return false;
      activePromptDeferred.promise.then(() => deliver({ id: message.id, result: { stopReason: "end_turn" } }));
      return true;
    },
  });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    persistence: createMemoryPersistence(),
    runtimeFactory: () => scripted.runtime,
  });
  let replacement;
  try {
    assert.throws(() => agent.resume({
      onAmbiguous() {
        replacement = agent.prompt("replacement");
        throw new Error("after replacement");
      },
    }), /after replacement/);
    assert.ok(replacement);
    assert.equal(agent[engineInternals].openTurn, null);
    activePromptDeferred.resolve();
    await replacement.result;
    assert.equal(agent.resume(), null);
  } finally {
    activePromptDeferred.resolve();
    await agent.close();
  }
});

// 6. close() reuses a single promise, re-checks closing, and ignores settled native core.
await run("concurrent close reuses one promise and invokes closeStdin once", async () => {
  const promptDone = deferred();
  const scripted = createScriptedRuntime({
    throwClosedOnRepeat: true,
    onWrite(message, { deliver }) {
      if (message.method === "session/prompt") {
        promptDone.promise.then(() => deliver({ id: message.id, result: { stopReason: "cancelled" } }));
        return true;
      }
      if (message.method === "session/cancel") {
        promptDone.resolve();
        return true;
      }
      return false;
    },
  });
  const agent = await createScriptedEngine({ apiKey: "test-key", runtimeFactory: () => scripted.runtime });
  agent.prompt("work");
  const p1 = agent.close();
  const p2 = agent.close();
  const p3 = agent.close();
  p1.catch(() => {});
  p2.catch(() => {});
  p3.catch(() => {});
  await Promise.all([p1, p2, p3]);
  assert.equal(p1, p2);
  assert.equal(p2, p3);
  assert.equal(scripted.stats().closeStdinCalls, 1);
});

await run("close skips closeStdin when runtime exits during awaits", async () => {
  const promptDone = deferred();
  let triggerExit;
  const scripted = createScriptedRuntime({
    throwClosedOnRepeat: true,
    onWrite(message, { exit }) {
      triggerExit = exit;
      if (message.method === "session/prompt" || message.method === "session/cancel") return true;
      return false;
    },
  });
  const agent = await createScriptedEngine({ apiKey: "test-key", runtimeFactory: () => scripted.runtime });
  agent.prompt("work");
  const closing = agent.close();
  await flushMicrotasks();
  triggerExit(0);
  promptDone.resolve();
  assert.equal(await closing, undefined);
  assert.equal(scripted.stats().closeStdinCalls, 0);
});

await run("native close does not throw LIBFX_NATIVE_CLOSED when concurrent or racing destroyCore", async () => {
  // Concurrent close across repeated runs (idle and with stalled fetch).
  for (let i = 0; i < 6; i += 1) {
    const withTurn = i % 2 === 1;
    const postStarted = deferred();
    const agent = await createFxEngine({
      nativeAddon: addonPath,
      backend: "native",
      home: root,
      workspaceRoot: root,
      apiKey: "test-key",
      gatewayChatUrl: "http://127.0.0.1:9/chat",
      model: MODEL,
      fetch: catalogFetch((_input, init) => {
        postStarted.resolve();
        return new Promise((_res, rej) => {
          init.signal.addEventListener("abort", () => rej(new Error("aborted")), { once: true });
        });
      }),
    });
    if (withTurn) {
      agent.prompt("stall");
      await postStarted.promise;
    }
    const results = await Promise.all([agent.close(), agent.close(), agent.close()]);
    assert.deepEqual(results, [undefined, undefined, undefined]);
    assert.equal(await agent.close(), undefined);
  }

  // Deterministic race: call agent.close() right after destroyCore runs (settled === true,
  // before readySocket emits close and sets closing === true in engine.js).
  let coreHandle = null;
  let agentRef = null;
  let raceClose = null;
  const wrappedAddon = new Proxy(realAddon, {
    get(target, prop, receiver) {
      const value = Reflect.get(target, prop, receiver);
      if (typeof value !== "function") return value;
      if (prop === "createCore") {
        return (...args) => {
          coreHandle = value.apply(target, args);
          return coreHandle;
        };
      }
      if (prop === "destroyCore") {
        return (...args) => {
          const out = value.apply(target, args);
          if (agentRef && !raceClose) {
            raceClose = agentRef.close();
            raceClose.catch(() => {});
          }
          return out;
        };
      }
      return value.bind(target);
    },
  });
  agentRef = await createFxEngine({
    nativeAddon: wrappedAddon,
    backend: "native",
    home: root,
    workspaceRoot: root,
    apiKey: "test-key",
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    model: MODEL,
    fetch: catalogFetch(() => assert.fail("unexpected POST")),
  });
  // Trigger core thread exit; drainOutput calls finish() -> destroyCore() -> agent.close().
  realAddon.closeCore(coreHandle);
  await agentRef[engineInternals].exited;
  assert.ok(raceClose, "destroyCore hook invoked agent.close()");
  assert.equal(await raceClose, undefined);
});

// 7. turn.cancel() aborts tool controllers and host effects even when session/cancel write throws.
await run("turn.cancel aborts tools and host effects when session/cancel throws backpressure", async () => {
  const order = [];
  const toolStarted = deferred();
  let toolSignal = null;
  const scripted = createScriptedRuntime({
    onCancelHostFetch: () => order.push("cancelHostFetch"),
    onAbortHostEffects: () => order.push("abortHostEffects"),
    onWrite(message, { deliver }) {
      if (message.method === "session/prompt") {
        deliver({
          jsonrpc: "2.0",
          id: 99,
          method: "libfx/tool_call",
          params: { sessionId: "session-1", toolCallId: "tc-1", name: "slow", input: {} },
        });
        return true;
      }
      if (message.method === "session/cancel") {
        order.push("sendCancel");
        const error = new Error("native runtime input queue is full");
        error.code = "LIBFX_NATIVE_BACKPRESSURE";
        throw error;
      }
      return false;
    },
  });
  const agent = await createScriptedEngine({
    apiKey: "test-key",
    runtimeFactory: () => scripted.runtime,
    tools: [{
      name: "slow",
      description: "waits until aborted",
      inputSchema: { type: "object", properties: {} },
      execute: (_input, ctx) => {
        toolSignal = ctx.signal;
        toolStarted.resolve();
        return new Promise((_res, rej) => {
          ctx.signal.addEventListener("abort", () => rej(new Error("tool aborted")), { once: true });
        });
      },
    }],
  });
  const turn = agent.prompt("run slow");
  await toolStarted.promise;
  assert.throws(() => turn.cancel(), (error) => error.code === "LIBFX_NATIVE_BACKPRESSURE");
  assert.equal(toolSignal.aborted, true, "tool controller aborted despite backpressure");
  assert.equal(scripted.stats().abortHostEffectsCalls, 1, "abortHostEffects called when cancel write failed");
  assert.equal(scripted.stats().cancelHostFetchCalls, 0);
  assert.deepEqual(order, ["sendCancel", "abortHostEffects"]);
  scripted.exit(0);
  await turn.result.catch(() => {});
  await agent.close();

  // Normal cancel order: send(session/cancel) happens before cancelHostFetch().
  const normalOrder = [];
  const normalPrompt = deferred();
  const normal = createScriptedRuntime({
    onCancelHostFetch: () => normalOrder.push("cancelHostFetch"),
    onAbortHostEffects: () => normalOrder.push("abortHostEffects"),
    onWrite(message, { deliver }) {
      if (message.method === "session/prompt") {
        normalPrompt.promise.then(() => deliver({ id: message.id, result: { stopReason: "cancelled" } }));
        return true;
      }
      if (message.method === "session/cancel") {
        normalOrder.push("sendCancel");
        normalPrompt.resolve();
        return true;
      }
      return false;
    },
  });
  const agent2 = await createScriptedEngine({ apiKey: "test-key", runtimeFactory: () => normal.runtime });
  const turn2 = agent2.prompt("normal");
  turn2.cancel();
  assert.equal((await turn2.result).stopReason, "cancelled");
  assert.deepEqual(normalOrder, ["sendCancel", "cancelHostFetch"]);
  await agent2.close();

  // close() still completes when turn.cancel() throws during session/cancel write.
  let closeDeliver;
  let closePromptId;
  const closeScripted = createScriptedRuntime({
    onAbortHostEffects: () => closeDeliver?.({ id: closePromptId, result: { stopReason: "cancelled" } }),
    onWrite(message, { deliver }) {
      closeDeliver = deliver;
      if (message.method === "session/prompt") {
        closePromptId = message.id;
        return true;
      }
      if (message.method === "session/cancel") {
        const error = new Error("native runtime is closed");
        error.code = "LIBFX_NATIVE_CLOSED";
        throw error;
      }
      return false;
    },
  });
  const agent3 = await createScriptedEngine({ apiKey: "test-key", runtimeFactory: () => closeScripted.runtime });
  agent3.prompt("closing");
  assert.equal(await agent3.close(), undefined);
  assert.equal(closeScripted.stats().closeStdinCalls, 1);
  assert.equal(closeScripted.stats().abortHostEffectsCalls, 1);
});

// 8. Real native core: core-answered RPC error with 0 journal events leaves lastTurnId intact.
await run("native rejected image prompt without journal end events preserves lastTurnId and allows retry", async () => {
  const sseReply = (text) => new Response(
    `data: {"type":"text-delta","id":"a","delta":${JSON.stringify(text)}}\n\n`
      + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\ndata: [DONE]\n\n',
    { status: 200, headers: { "content-type": "text/event-stream" } },
  );
  async function runScenario(retryFirst) {
    const recorded = [];
    let posts = 0;
    const persistence = makeGatedPersistence({
      onAppend({ data }) {
        recorded.push(...JSON.parse(decoder.decode(data)).events);
      },
    });
    const agent = await createFxEngine({
      nativeAddon: addonPath,
      backend: "native",
      home: root,
      workspaceRoot: root,
      apiKey: "test-key",
      gatewayChatUrl: "http://127.0.0.1:9/chat",
      model: MODEL,
      persistence,
      fetch: catalogFetch(() => sseReply(`ok-${++posts}`)),
    });
    try {
      const t1 = agent.prompt("first", { turnId: "t-1" });
      for await (const _ of t1) {}
      assert.equal((await t1.result).stopReason, "end_turn");
      assert.equal(posts, 1);

      const eventsBefore = recorded.length;
      const t2Img = agent.prompt(
        [{ type: "text", text: "look" }, { type: "image", data: PNG_BYTES, mimeType: "image/png" }],
        { turnId: "t-2" },
      );
      await assert.rejects(
        t2Img.result,
        (error) => error?.[coreAnswered] === true && /Image prompts are unavailable for the selected model/.test(error.message),
      );
      assert.equal(posts, 1);
      assert.equal(recorded.length, eventsBefore, "rejected image prompt emitted 0 journal events");

      const retried = agent.prompt("retry", { turnId: retryFirst });
      for await (const _ of retried) {}
      assert.equal((await retried.result).stopReason, "end_turn");
      return { posts, agent };
    } catch (error) {
      await agent.close().catch(() => {});
      throw error;
    }
  }

  const retryT2 = await runScenario("t-2");
  try {
    const retryT1 = await runScenario("t-1");
    try {
      assert.deepEqual(
        { t2RetriedRan: retryT2.posts === 2, t1RetriedDeduped: retryT1.posts === 1 },
        { t2RetriedRan: true, t1RetriedDeduped: true },
      );
    } finally {
      await retryT1.agent.close();
    }
  } finally {
    await retryT2.agent.close();
  }
});

// 9. Real native core: close() finishes promptly when session/cancel hits backpressure during a host tool call.
async function withTimeout(promise, ms, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_res, rej) => {
        timer = setTimeout(() => rej(new Error(`timed out after ${ms}ms: ${label}`)), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

for (const mode of ["cancel-then-close", "close-directly"]) {
  await run(`native close finishes without deadlock when session/cancel hits backpressure (${mode})`, async () => {
    let coreHandle = null;
    let blockedCancels = 0;
    let closeCoreCalls = 0;
    const wrappedAddon = new Proxy(realAddon, {
      get(target, prop) {
        const value = Reflect.get(target, prop);
        if (typeof value !== "function") return value;
        if (prop === "createCore") {
          return (...args) => {
            coreHandle = value.apply(target, args);
            return coreHandle;
          };
        }
        if (prop === "writeCore") {
          return (handle, buffer) => {
            if (Buffer.isBuffer(buffer) && buffer.toString("utf8").includes('"method":"session/cancel"')) {
              blockedCancels += 1;
              const error = new Error("native runtime input queue is full");
              error.code = "LIBFX_NATIVE_BACKPRESSURE";
              throw error;
            }
            return value.call(target, handle, buffer);
          };
        }
        if (prop === "closeCore") {
          return (...args) => {
            closeCoreCalls += 1;
            return value.apply(target, args);
          };
        }
        return value.bind(target);
      },
    });
    const toolStarted = deferred();
    let toolSignal = null;
    let posts = 0;
    const agent = await createFxEngine({
      nativeAddon: wrappedAddon,
      backend: "native",
      home: root,
      workspaceRoot: root,
      apiKey: "test-key",
      gatewayChatUrl: "http://127.0.0.1:9/chat",
      model: MODEL,
      tools: [{
        name: "slow",
        description: "blocks until aborted",
        inputSchema: { type: "object", properties: {} },
        execute: (_input, ctx) => {
          toolSignal = ctx.signal;
          toolStarted.resolve();
          return new Promise((_res, rej) => {
            ctx.signal.addEventListener("abort", () => rej(new Error("tool aborted")), { once: true });
          });
        },
      }],
      fetch: catalogFetch(() => {
        posts += 1;
        const body = 'data: {"type":"tool-call","toolCallId":"tc-bp","toolName":"slow","input":{}}\n\n'
          + 'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\ndata: [DONE]\n\n';
        return new Response(body, { status: 200, headers: { "content-type": "text/event-stream" } });
      }),
    });
    let closePromise = null;
    try {
      const turn = agent.prompt("run slow tool");
      await withTimeout(toolStarted.promise, 4000, "tool call started");
      assert.equal(posts, 1);
      if (mode === "cancel-then-close") {
        assert.throws(() => turn.cancel(), (error) => error?.code === "LIBFX_NATIVE_BACKPRESSURE");
        assert.equal(toolSignal.aborted, true, "tool aborted despite cancel backpressure");
      }
      closePromise = agent.close();
      assert.equal(await withTimeout(closePromise, 4000, `agent.close (${mode})`), undefined);
      await withTimeout(turn.result.catch(() => {}), 4000, `turn.result (${mode})`);
      assert.equal(toolSignal.aborted, true);
      assert.equal(blockedCancels, 1);
      assert.equal(closeCoreCalls, 1);
    } finally {
      if (coreHandle) {
        try { realAddon.closeCore(coreHandle); } catch {}
      }
      if (closePromise) await closePromise.catch(() => {});
      else await agent.close().catch(() => {});
    }
  });
}

// 10. Real native core: cancel backpressure before the core opens its fetch does not hang turn.result or close().
await run("native close and turn.result finish when session/cancel fails before the core opens its fetch", async () => {
  const rng = makeRng(0xca0ce124);
  for (let trial = 0; trial < 24; trial += 1) {
    // Trial 0 is the exact deterministic regression case; trials 1..23 fuzz timing/order.
    const failCancel = trial === 0 ? true : rng() < 0.8;
    const holdPrompt = failCancel && (trial === 0 ? true : rng() < 0.65);
    const withCatalog = trial === 0 ? true : rng() < 0.5;
    const closeFirst = trial === 0 ? false : rng() < 0.4;
    const spinMs = !holdPrompt && trial > 0 ? Math.floor(rng() * 4) : 0;
    const deferTicks = holdPrompt && trial > 0 ? Math.floor(rng() * 3) : 0;
    let coreHandle = null;
    let blockedCancels = 0;
    let abortCoreFetchCalls = 0;
    let sawFetch = false;
    let heldPrompt = null;
    const fetchTaken = deferred();
    const transportErrored = deferred();
    const wrappedAddon = new Proxy(realAddon, {
      get(target, prop) {
        const value = Reflect.get(target, prop);
        if (typeof value !== "function") return value;
        if (prop === "createCore") return (...args) => (coreHandle = value.apply(target, args));
        if (prop === "writeCore") {
          return (handle, buffer) => {
            const text = Buffer.isBuffer(buffer) ? buffer.toString("utf8") : "";
            if (holdPrompt && text.includes('"method":"session/prompt"') && !heldPrompt) {
              heldPrompt = { handle, buffer };
              return;
            }
            if (failCancel && text.includes('"method":"session/cancel"')) {
              blockedCancels += 1;
              const error = new Error("native input queue is full");
              error.code = "LIBFX_NATIVE_BACKPRESSURE";
              throw error;
            }
            return value.apply(target, [handle, buffer]);
          };
        }
        if (prop === "takeCoreFetch") {
          return (handle) => {
            const taken = value.apply(target, [handle]);
            if (taken) { sawFetch = true; fetchTaken.resolve(); }
            return taken;
          };
        }
        if (prop === "abortCoreFetch") {
          return (handle) => {
            abortCoreFetchCalls += 1;
            return value.apply(target, [handle]);
          };
        }
        return value.bind(target);
      },
    });
    let hostFetchCalls = 0;
    const agent = await createFxEngine({
      nativeAddon: wrappedAddon,
      backend: "native",
      home: root,
      workspaceRoot: root,
      apiKey: "test-key",
      gatewayChatUrl: "http://127.0.0.1:9/chat",
      model: MODEL,
      ...(withCatalog ? { modelCatalogBody: JSON.stringify({ data: [] }) } : {}),
      onEvent(event) {
        if (event.type === "transport.error") transportErrored.resolve();
      },
      fetch: (url, init) => {
        if (!String(url).includes("/models")) hostFetchCalls += 1;
        return new Promise((_res, rej) => {
          init.signal.addEventListener("abort", () => rej(new DOMException("Aborted", "AbortError")), { once: true });
        });
      },
    });
    let closePromise = null;
    try {
      const turn = agent.prompt(`hello-${trial}`);
      if (spinMs > 0) {
        const until = performance.now() + spinMs;
        while (performance.now() < until) {}
      }
      if (failCancel) {
        assert.throws(() => turn.cancel(), (error) => error?.code === "LIBFX_NATIVE_BACKPRESSURE", `trial ${trial}`);
      } else {
        turn.cancel();
      }
      if (heldPrompt) {
        for (let i = 0; i < deferTicks; i += 1) await Promise.resolve();
        realAddon.writeCore(heldPrompt.handle, heldPrompt.buffer);
        await withTimeout(fetchTaken.promise, 3000, `trial ${trial}: takeCoreFetch`);
        await withTimeout(transportErrored.promise, 3000, `trial ${trial}: transport.error`);
      }
      if (closeFirst) {
        closePromise = agent.close();
        assert.equal(await withTimeout(closePromise, 3000, `trial ${trial}: close`), undefined);
        await withTimeout(turn.result.catch(() => {}), 3000, `trial ${trial}: turn.result after close`);
      } else {
        const result = await withTimeout(turn.result.catch((error) => ({ error })), 3000, `trial ${trial}: turn.result before close`);
        assert.ok(result?.stopReason === "cancelled" || result?.error, `trial ${trial}: expected cancelled result`);
        closePromise = agent.close();
        assert.equal(await withTimeout(closePromise, 3000, `trial ${trial}: close after result`), undefined);
      }
      assert.equal(blockedCancels, failCancel ? 1 : 0, `trial ${trial}: blockedCancels`);
      if (failCancel && heldPrompt && sawFetch && !closeFirst) {
        assert.ok(abortCoreFetchCalls >= 2, `trial ${trial}: expected abortCoreFetch >= 2, got ${abortCoreFetchCalls}`);
      }
      if (!failCancel) {
        assert.equal(abortCoreFetchCalls, 0, `trial ${trial}: normal cancel must not call abortCoreFetch`);
      }
      if (holdPrompt) assert.equal(hostFetchCalls, 0, `trial ${trial}: cancelled turn must not invoke host fetch`);
    } finally {
      if (coreHandle) {
        try { realAddon.abortCoreFetch(coreHandle); } catch {}
        try { realAddon.closeCore(coreHandle); } catch {}
      }
      if (closePromise) await closePromise.catch(() => {});
      else await agent.close().catch(() => {});
    }
  }
});

// 11. Scripted runtime: fixed-seed fuzz verifying transportFetch chooses abortHostEffects vs cancelHostFetch across cancel/close orders.
await run("engine transportFetch aborts host effects iff cancelFailed, closing, or cancelHostFetch is absent", async () => {
  const rng = makeRng(0xca0ce140);
  for (let trial = 0; trial < 40; trial += 1) {
    const failCancel = trial === 0 ? true : rng() < 0.5;
    const hasCancelHostFetch = trial === 0 ? true : rng() < 0.65;
    const preClose = trial === 0 ? false : rng() < 0.4;
    const deliverBeforeClose = trial === 0 ? false : (!preClose && rng() < 0.5);
    const order = [];
    let promptDeliver;
    let fetchController = null;
    const scripted = createScriptedRuntime({
      ...(hasCancelHostFetch ? { onCancelHostFetch: () => { order.push("cancelHostFetch"); fetchController?.abort(); } } : {}),
      onAbortHostEffects: () => { order.push("abortHostEffects"); fetchController?.abort(); },
      onWrite(message, { deliver }) {
        if (message.method === "session/prompt") { promptDeliver = () => deliver({ id: message.id, result: { stopReason: "cancelled" } }); return true; }
        if (message.method === "session/cancel") {
          if (failCancel) {
            const error = new Error("backpressure");
            error.code = "LIBFX_NATIVE_BACKPRESSURE";
            throw error;
          }
          return true;
        }
        return false;
      },
    });
    if (!hasCancelHostFetch) delete scripted.runtime.cancelHostFetch;
    let runtimeFetch;
    let closeStdinCalls = 0;
    const origCloseStdin = scripted.runtime.closeStdin;
    scripted.runtime.closeStdin = () => { closeStdinCalls += 1; origCloseStdin(); };
    const agent = await createScriptedEngine({
      apiKey: "test-key",
      runtimeFactory: (opts) => { runtimeFetch = opts.fetch; return scripted.runtime; },
      fetch: () => { throw new Error("host fetch must not run"); },
    });
    const turn = agent.prompt(`hi-${trial}`);
    if (failCancel) assert.throws(() => turn.cancel(), (e) => e?.code === "LIBFX_NATIVE_BACKPRESSURE", `trial ${trial}`);
    else turn.cancel();
    let closeP = null;
    if (preClose) closeP = agent.close();
    order.length = 0;
    fetchController = new AbortController();
    await assert.rejects(() => runtimeFetch("http://127.0.0.1:9/chat", { method: "POST", signal: fetchController.signal }), { name: "AbortError" });
    const closingAtFetch = preClose && failCancel;
    const want = !closingAtFetch && !failCancel && hasCancelHostFetch ? "cancelHostFetch" : "abortHostEffects";
    assert.deepEqual(order, [want], `trial ${trial} (fail=${failCancel}, chf=${hasCancelHostFetch}, preClose=${preClose})`);
    if (deliverBeforeClose) {
      promptDeliver?.();
      await withTimeout(turn.result, 2000, `trial ${trial}: turn.result`);
      await withTimeout(agent.close(), 2000, `trial ${trial}: close`);
    } else {
      closeP ??= agent.close();
      promptDeliver?.();
      await withTimeout(closeP, 2000, `trial ${trial}: close`);
      await withTimeout(turn.result.catch(() => {}), 2000, `trial ${trial}: turn.result`);
    }
    assert.equal(closeStdinCalls, 1, `trial ${trial}: closeStdin called once`);
  }
});

rmSync(root, { recursive: true, force: true });
clearTimeout(deadline);
if (failures.length > 0) {
  console.error(`${failures.length} failed, ${passed} passed`);
  process.exit(1);
}
console.log(`native core engine lifecycle passed (${passed} checks)`);
