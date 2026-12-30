#!/usr/bin/env node
// Verifies native libfx steering at journal barriers and turn boundaries:
// 1. A steering interrupt before a journal barrier does not end the turn early;
//    the barrier flushes and the next model request carries the steer.
// 2. An unplaced steer accepted before a non-yield early exit is withdrawn with
//    `input_withdrawn` before the prompt returns its error.
// 3. An unplaced steer accepted at a yield stays pending (not withdrawn while
//    the turn remains open), reaches the model on in-process resume, and is
//    withdrawn before `turn_committed` when the yielded turn is cancelled.
//
//   node sdk/tests/test-native-core-steer-barrier-withdraw.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = createRequire(import.meta.url)(addonPath);
const MODEL = "native/test-model";
const SESSION_ID = "steer-barrier-withdraw";
const STEP_MS = 10_000;
const USAGE = { inputTokens: { total: 2 }, outputTokens: { total: 1 } };

const sse = (events) => `${events.map((event) => `data: ${JSON.stringify(event)}`).join("\n\n")}\n\ndata: [DONE]\n\n`;
const toolCallSse = (toolCallId, toolName) => sse([
  { type: "tool-call", toolCallId, toolName, input: {} },
  { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: USAGE },
]);
const textSse = (delta) => sse([
  { type: "text-delta", delta },
  { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: USAGE },
]);

function openCore(home, workspace, hooks = {}) {
  const core = addon.createCore({
    apiKey: "steer-barrier-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const journalEvents = [];
  const chatBodies = [];
  const pendingFlushes = [];
  const pendingTools = [];
  const waiters = new Set();
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const notify = () => { for (const waiter of waiters) waiter(); };

  const respondFetch = (handle, status, body) => {
    addon.startCoreFetchResponse(core, handle, status);
    addon.pushCoreFetchResponse(core, handle, Buffer.from(body));
    addon.finishCoreFetch(core, handle);
  };

  const handle = (message) => {
    if (message.method === "libfx/journal_append") {
      journalEvents.push(...message.params.events);
      hooks.onAppend?.(message.params);
    } else if (message.method === "libfx/journal_flush") {
      hooks.onFlush?.(message, journalEvents);
      if (hooks.shouldHoldFlush?.(message, journalEvents)) pendingFlushes.push(message);
      else send({ id: message.id, result: {} });
    } else if (message.method === "libfx/tool_call") {
      pendingTools.push(message);
    } else if (message.method === "libfx/hook") {
      hooks.onHook?.(message.params);
    } else if (message.method === undefined && message.id !== undefined) {
      answers.set(message.id, message);
    }
  };

  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) if (line) handle(JSON.parse(line));
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      const req = JSON.parse(taken.request.toString("utf8"));
      const body = taken.body ? taken.body.toString("utf8") : "";
      if (req.method === "GET") {
        respondFetch(
          req.handle,
          200,
          hooks.catalogBody ?? JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language", tags: ["tool-use", "vision"] }] }),
        );
      } else {
        chatBodies.push(body);
        respondFetch(req.handle, 200, hooks.onChat(body, chatBodies.length));
      }
    }
    notify();
  };

  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });

  const waitUntil = (predicate, label) => new Promise((resolveWait, rejectWait) => {
    const deadline = AbortSignal.timeout(STEP_MS);
    const cleanup = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      const value = predicate();
      if (!value) return;
      cleanup();
      resolveWait(value);
    };
    const expire = () => {
      cleanup();
      rejectWait(new Error(`timed out waiting for ${label}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    check();
  });

  const request = (method, params) => {
    const id = nextId++;
    send({ id, method, params });
    pump();
    return waitUntil(() => answers.get(id), `${method} response`);
  };
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return {
    core,
    send,
    respondFetch,
    request,
    result,
    waitUntil,
    journalEvents,
    chatBodies,
    pendingFlushes,
    pendingTools,
    close,
  };
}

async function initJournaled(fx, tools = [], events = null) {
  await fx.result("initialize", {
    protocolVersion: 1,
    clientCapabilities: tools.length ? { libfx: { tools } } : {},
  });
  await fx.result("libfx/new", { sessionId: SESSION_ID });
  const params = { sessionId: SESSION_ID };
  if (events) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(events)));
    params.journalAttachment = 1;
  }
  return fx.result("libfx/journal_open", params);
}

const loadImageTool = [{ name: "load_image", description: "Load an image", inputSchema: { type: "object" } }];

async function testSteeringInterruptAtBarrier(home, workspace) {
  let flushes = 0;
  let onStepStart = null;
  let onProgress = null;
  const fx = openCore(home, workspace, {
    catalogBody: JSON.stringify({
      object: "list",
      data: [{ id: MODEL, type: "language", context_window: 10_000_000 }],
    }),
    onHook: (event) => { if (event.type === "step.start") onStepStart?.(); },
    onAppend: (params) => {
      if (params.barrier && params.events.some((event) => event.type === "turn_progress")) onProgress?.();
    },
    onFlush: () => { flushes += 1; },
    onChat: () => textSse("done"),
  });
  try {
    await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
    await fx.result("libfx/new", { sessionId: "warm" });
    await fx.result("libfx/journal_open", { sessionId: "warm" });
    await fx.result("session/prompt", { sessionId: "warm", prompt: [{ type: "text", text: "warm" }] });

    const payload = "\"\\\n".repeat(400_000);
    // Calibrate the time from step.start to the pre-request turn_progress barrier.
    await fx.result("libfx/new", { sessionId: "cal", hooks: { captureContent: false } });
    await fx.result("libfx/journal_open", { sessionId: "cal" });
    let stepAt = 0;
    let progressAt = 0;
    onStepStart = () => { if (!stepAt) stepAt = performance.now(); };
    onProgress = () => { if (!progressAt) progressAt = performance.now(); };
    await fx.result("session/prompt", { sessionId: "cal", prompt: [{ type: "text", text: payload }] });
    onProgress = null;
    const spanMs = Math.max(0.5, progressAt - stepAt);
    let waitMs = spanMs * 0.45;
    let stepMs = Math.max(0.05, spanMs * 0.15);
    let lastSide = 0;
    let barrierHits = 0;

    // Bracket the boundary where libfx/steer lands after request preparation and
    // before flushJournal checks outbound refusal.
    const maxTrials = 120;
    const trialDeadline = process.env.REQUIRE_BARRIER_HIT ? Infinity : performance.now() + 8_000;
    for (let i = 0; i < maxTrials; i += 1) {
      if (i >= 4 && performance.now() >= trialDeadline) break;
      const sid = `barrier-${i}`;
      await fx.result("libfx/new", { sessionId: sid, hooks: { captureContent: false } });
      await fx.result("libfx/journal_open", { sessionId: sid });
      const eventsBefore = fx.journalEvents.length;
      const chatsBefore = fx.chatBodies.length;
      flushes = 0;
      const steerId = `steer-barrier-${i}`;
      const steerText = `SURVIVES_BARRIER_${i}`;
      let sent = false;
      onStepStart = () => {
        if (sent) return;
        sent = true;
        const target = performance.now() + waitMs;
        while (performance.now() < target) {}
        fx.send({
          id: 100_000 + i,
          method: "libfx/steer",
          params: { sessionId: sid, id: steerId, text: steerText },
        });
      };
      const outcome = await fx.result("session/prompt", {
        sessionId: sid,
        prompt: [{ type: "text", text: payload }],
      });
      const events = fx.journalEvents.slice(eventsBefore);
      const chats = fx.chatBodies.slice(chatsBefore);
      const types = events.map((event) => event.type).join(",");
      assert.equal(outcome.stopReason, "end_turn", `trial ${i}: ${types}`);
      assert.ok(chats.length >= 1, `trial ${i}: turn ended with stopReason=${outcome.stopReason} and 0 model requests (${types})`);
      assert.ok(flushes >= 1, `trial ${i}: expected journal flush (${types})`);
      assert.ok(
        events.some((event) => event.type === "turn_progress" && (event.inputs ?? []).includes(steerId)),
        `trial ${i}: ${steerId} was not placed (${types})`,
      );
      assert.ok(
        !events.some((event) => event.type === "input_withdrawn" && event.data?.id === steerId),
        `trial ${i}: ${steerId} was withdrawn instead of placed (${types})`,
      );
      assert.ok(chats.at(-1).includes(steerText), `trial ${i}: model request missed ${steerId}`);

      const acceptedAt = events.findIndex((event) => event.type === "input_accepted" && event.data?.id === steerId);
      const firstProgressAt = events.findIndex((event) => event.type === "turn_progress");
      const placedFirst = firstProgressAt >= 0 && (events[firstProgressAt].inputs ?? []).includes(steerId);
      if (acceptedAt >= 0 && firstProgressAt > acceptedAt && !placedFirst) {
        barrierHits += 1;
        break;
      }
      const side = flushes === 1 ? -1 : 1;
      if (lastSide !== 0) {
        stepMs = side !== lastSide
          ? Math.max(0.03, stepMs * 0.6)
          : Math.min(Math.max(0.5, spanMs * 0.15), stepMs * 1.2);
      }
      lastSide = side;
      waitMs = Math.max(0.1, waitMs - side * stepMs);
    }
    if (process.env.REQUIRE_BARRIER_HIT) {
      assert.ok(barrierHits >= 1, "did not observe the steer-before-flush barrier window");
    }
  } finally {
    await fx.close();
  }
}

async function testEarlyExitWithdrawsUnplacedSteer(home, workspace) {
  let crashedEvents;
  const seed = openCore(home, workspace, {
    onChat: () => textSse("seed reply"),
  });
  try {
    await initJournaled(seed);
    assert.equal((await seed.result("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [{ type: "text", text: "seed prompt" }],
    })).stopReason, "end_turn");
    const firstProgress = seed.journalEvents.findIndex((event) => event.type === "turn_progress");
    assert.ok(firstProgress >= 0);
    crashedEvents = seed.journalEvents.slice(0, firstProgress + 1);
  } finally {
    await seed.close();
  }

  let heldResumedFlush = false;
  const fx = openCore(home, workspace, {
    shouldHoldFlush: (_msg, events) => {
      if (!heldResumedFlush && events.some((event) => event.type === "turn_resumed")) {
        heldResumedFlush = true;
        return true;
      }
      return false;
    },
    onChat: () => textSse("unexpected"),
  });
  try {
    const opened = await initJournaled(fx, [], crashedEvents);
    assert.equal(opened.resumable, true);
    const resumed = fx.request("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [],
      _meta: { fx: { continueRecovery: true, freshOutput: true } },
    });
    resumed.catch(() => {});
    const flush = await fx.waitUntil(() => fx.pendingFlushes.shift(), "turn_resumed flush");
    await fx.result("libfx/steer", { sessionId: SESSION_ID, id: "steer-early", text: "early steer" });
    await fx.waitUntil(
      () => fx.journalEvents.some((event) => event.type === "input_accepted" && event.data?.id === "steer-early"),
      "steer-early accepted",
    );
    fx.send({ id: flush.id, error: { code: -32000, message: "disk full" } });
    const answer = await resumed;
    assert.ok(answer.error, `expected rpc error on failed flush, got ${JSON.stringify(answer)}`);
    const acceptedAt = fx.journalEvents.findIndex((event) => event.type === "input_accepted" && event.data?.id === "steer-early");
    const withdrawnAt = fx.journalEvents.findIndex((event) => event.type === "input_withdrawn" && event.data?.id === "steer-early");
    assert.ok(acceptedAt >= 0 && withdrawnAt > acceptedAt, `expected input_withdrawn for steer-early: ${JSON.stringify(fx.journalEvents.map((e) => e.type))}`);
  } finally {
    await fx.close();
  }
}

async function runYieldWithSteer(home, workspace, steerId, steerText, cancelOnResume) {
  let heldYieldFlush = false;
  const fx = openCore(home, workspace, {
    shouldHoldFlush: (_msg, events) => {
      if (!heldYieldFlush && events.some((event) => event.type === "turn_yielded")) {
        heldYieldFlush = true;
        return true;
      }
      return false;
    },
    onChat: (_body, count) => (count === 1 ? toolCallSse("call_y1", "load_image") : textSse("resumed ok")),
  });
  try {
    await initJournaled(fx, loadImageTool);
    const prompt = fx.result("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [{ type: "text", text: "yield tool" }],
    });
    prompt.catch(() => {});
    const tool = await fx.waitUntil(() => fx.pendingTools.shift(), "yield tool call");
    await fx.result("libfx/yield", { sessionId: SESSION_ID });
    fx.send({ id: tool.id, result: { content: "ok", isError: false } });
    const flush = await fx.waitUntil(() => fx.pendingFlushes.shift(), "turn_yielded flush");
    await fx.result("libfx/steer", { sessionId: SESSION_ID, id: steerId, text: steerText });
    await fx.waitUntil(
      () => fx.journalEvents.some((event) => event.type === "input_accepted" && event.data?.id === steerId),
      `${steerId} accepted`,
    );
    fx.send({ id: flush.id, result: {} });
    assert.equal((await prompt).stopReason, "yielded");
    assert.ok(
      !fx.journalEvents.some((event) => event.type === "input_withdrawn" && event.data?.id === steerId),
      `${steerId} must remain pending while the yielded turn is open`,
    );

    const chatsBefore = fx.chatBodies.length;
    const resumed = await fx.result("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [],
      _meta: { fx: { continueRecovery: true, ...(cancelOnResume ? { cancelled: true } : {}) } },
    });
    if (cancelOnResume) {
      assert.equal(resumed.stopReason, "cancelled");
      assert.equal(fx.chatBodies.length, chatsBefore, "cancelled resume sent a model request");
      const withdrawnAt = fx.journalEvents.findIndex((event) => event.type === "input_withdrawn" && event.data?.id === steerId);
      const committedAt = fx.journalEvents.findIndex((event) => event.type === "turn_committed");
      assert.ok(withdrawnAt >= 0 && withdrawnAt < committedAt, `expected ${steerId} withdrawn before commit: ${JSON.stringify(fx.journalEvents.map((e) => e.type))}`);
    } else {
      assert.equal(resumed.stopReason, "end_turn");
      assert.equal(fx.chatBodies.length, chatsBefore + 1);
      assert.ok(fx.chatBodies.at(-1).includes(steerText), `resumed request dropped ${steerId}`);
      assert.ok(
        fx.journalEvents.some((event) => event.type === "turn_progress" && (event.inputs ?? []).includes(steerId)),
        `resumed turn_progress did not place ${steerId}`,
      );
    }
  } finally {
    await fx.close();
  }
}

const home = mkdtempSync(join(tmpdir(), "fx-steer-barrier-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-steer-barrier-ws-"));
const cases = [
  ["1: steering interrupt at journal barrier", () => testSteeringInterruptAtBarrier(home, workspace)],
  ["2: early exit withdraws unplaced steer", () => testEarlyExitWithdrawsUnplacedSteer(home, workspace)],
  ["3a: yield keeps unplaced steer for in-process resume", () => runYieldWithSteer(home, workspace, "steer-yield", "kept across yield", false)],
  ["3b: cancelled resume withdraws steer accepted at yield", () => runYieldWithSteer(home, workspace, "steer-yield-cancel", "withdrawn on cancel", true)],
];
let failed = 0;
try {
  for (const [label, run] of cases) {
    try {
      await run();
      console.log(`PASS ${label}`);
    } catch (error) {
      failed += 1;
      console.error(`FAIL ${label}: ${error.message}`);
      if (!process.env.KEEP_GOING) throw error;
    }
  }
  if (failed > 0) process.exit(1);
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
