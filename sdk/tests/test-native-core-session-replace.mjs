#!/usr/bin/env node
// Sending `libfx/new` through `writeCore` while a `session/prompt` is in flight
// must cancel and finish the active prompt before answering `libfx/new` and
// replacing the active session, and must leave the runtime usable afterward.
//
//   node sdk/tests/test-native-core-session-replace.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = createRequire(import.meta.url)(addonPath);
const MODEL = "native/test-model";
const STEP_MS = 10_000;

function deferred() {
  let resolveFn;
  let rejectFn;
  const promise = new Promise((res, rej) => {
    resolveFn = res;
    rejectFn = rej;
  });
  return { promise, resolve: resolveFn, reject: rejectFn };
}

function withTimeout(promise, label, ms = STEP_MS) {
  const signal = AbortSignal.timeout(ms);
  return new Promise((res, rej) => {
    const onAbort = () => rej(new Error(`timed out waiting for ${label}`));
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener("abort", onAbort);
        res(value);
      },
      (err) => {
        signal.removeEventListener("abort", onAbort);
        rej(err);
      },
    );
  });
}

function createFakeGateway() {
  const chatQueue = [];
  const openResponses = new Set();
  const nextChat = () => {
    if (chatQueue.length > 0) return chatQueue.shift();
    return { mode: "complete", text: "ok" };
  };
  const server = createServer((req, res) => {
    req.resume();
    req.once("end", () => {
      if (req.method === "GET" && req.url.endsWith("/models")) {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] }));
        return;
      }
      if (req.method === "POST" && req.url === "/chat") {
        const plan = nextChat();
        openResponses.add(res);
        res.once("close", () => openResponses.delete(res));
        if (plan.mode === "complete") {
          res.writeHead(200, { "content-type": "text/event-stream" });
          res.write(`data: ${JSON.stringify({ type: "text-delta", delta: plan.text })}\n\n`);
          res.end('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n');
          return;
        }
        if (plan.mode === "hold-stream") {
          res.writeHead(200, { "content-type": "text/event-stream" });
          res.write(`data: ${JSON.stringify({ type: "text-delta", delta: plan.firstDelta })}\n\n`);
          plan.started.resolve();
          plan.release.promise.then(() => {
            if (res.writableEnded || res.destroyed) return;
            res.write('data: {"type":"text-delta","delta":" tail"}\n\n');
            res.end('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n');
          });
          return;
        }
        if (plan.mode === "hold-before-status") {
          plan.started.resolve();
          plan.release.promise.then(() => {
            if (res.writableEnded || res.destroyed) return;
            res.destroy();
          });
          return;
        }
        res.writeHead(500);
        res.end("unexpected plan");
        return;
      }
      res.writeHead(404);
      res.end("not found");
    });
  });
  return {
    server,
    queueComplete(text = "ok") {
      chatQueue.push({ mode: "complete", text });
    },
    queueHoldStream(firstDelta = "part") {
      const started = deferred();
      const release = deferred();
      chatQueue.push({ mode: "hold-stream", firstDelta, started, release });
      return { started: started.promise, release: () => release.resolve() };
    },
    queueHoldBeforeStatus() {
      const started = deferred();
      const release = deferred();
      chatQueue.push({ mode: "hold-before-status", started, release });
      return { started: started.promise, release: () => release.resolve() };
    },
    async start() {
      await new Promise((res) => server.listen(0, "127.0.0.1", res));
      const { port } = server.address();
      return { port, origin: `http://127.0.0.1:${port}`, chatUrl: `http://127.0.0.1:${port}/chat` };
    },
    close() {
      for (const res of openResponses) res.destroy();
      openResponses.clear();
      server.closeAllConnections();
      server.close();
    },
  };
}

function openCore(home, workspace, origin, chatUrl) {
  const core = addon.createCore({
    apiKey: "session-replace-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: chatUrl,
  });
  let nextId = 1;
  let buffered = "";
  let closed = false;
  const answers = new Map();
  const responseOrder = [];
  const updates = [];
  const activeControllers = new Set();
  const waiters = new Set();

  const notifyWaiters = () => {
    for (const fn of [...waiters]) fn();
  };

  const waitFor = (label, predicate, ms = STEP_MS) => {
    if (predicate()) return Promise.resolve();
    const d = deferred();
    const check = () => {
      if (!predicate()) return;
      waiters.delete(check);
      d.resolve();
    };
    waiters.add(check);
    return withTimeout(d.promise, label, ms).finally(() => waiters.delete(check));
  };

  const runFetch = async (meta, body) => {
    if (meta.method === "GET" && new URL(meta.url).pathname.endsWith("/models")) {
      if (closed) return;
      addon.startCoreFetchResponse(core, meta.handle, 200);
      addon.pushCoreFetchResponse(
        core,
        meta.handle,
        Buffer.from(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })),
      );
      addon.finishCoreFetch(core, meta.handle);
      return;
    }
    assert.ok(meta.url.startsWith(`${origin}/`), `refusing non-loopback fetch URL: ${meta.url}`);
    const controller = new AbortController();
    activeControllers.add(controller);
    try {
      const headers = new Headers();
      if (meta.headers) {
        const parsed = typeof meta.headers === "string" ? JSON.parse(meta.headers) : meta.headers;
        for (const [k, v] of Object.entries(parsed)) headers.set(k, String(v));
      }
      const res = await fetch(meta.url, {
        method: meta.method,
        headers,
        body: meta.method === "GET" || meta.method === "HEAD" ? undefined : body,
        signal: controller.signal,
      });
      if (closed) return;
      addon.startCoreFetchResponse(core, meta.handle, res.status);
      if (res.body) {
        const reader = res.body.getReader();
        while (!closed) {
          const { done, value } = await reader.read();
          if (done || closed) break;
          addon.pushCoreFetchResponse(core, meta.handle, Buffer.from(value));
        }
      }
      if (!closed) addon.finishCoreFetch(core, meta.handle);
    } catch {
      if (!closed) {
        try {
          addon.failCoreFetch(core, meta.handle);
        } catch {
          // Core may already be closing during cleanup.
        }
      }
    } finally {
      activeControllers.delete(controller);
    }
  };

  const pump = () => {
    if (closed) return;
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const msg = JSON.parse(line);
      if (msg.method === "session/update") {
        updates.push(msg.params.update);
      } else if (msg.method === undefined && msg.id !== undefined) {
        answers.set(msg.id, msg);
        responseOrder.push(msg.id);
      }
    }
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      const meta = JSON.parse(taken.request.toString("utf8"));
      void runFetch(meta, taken.body);
    }
    notifyWaiters();
  };

  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((res) => readySocket.once("close", res));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });

  const send = (method, params) => {
    const id = nextId++;
    addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`));
    pump();
    return id;
  };

  const request = async (method, params) => {
    const id = send(method, params);
    await waitFor(`${method} response #${id}`, () => answers.has(id));
    return { id, answer: answers.get(id) };
  };

  const close = async () => {
    if (closed) return;
    closed = true;
    for (const controller of activeControllers) controller.abort();
    activeControllers.clear();
    try {
      addon.abortCoreFetch(core);
    } catch {
      // Ignore if already closed.
    }
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };

  return { core, send, request, answers, responseOrder, updates, waitFor, close };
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

const gateway = createFakeGateway();
const home = mkdtempSync(join(tmpdir(), "fx-napi-replace-h-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-napi-replace-w-"));
let fx = null;

try {
  const { origin, chatUrl } = await gateway.start();
  fx = openCore(home, workspace, origin, chatUrl);

  const init = await fx.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  assert.equal(init.answer.error, undefined);
  const firstSession = await fx.request("libfx/new", { sessionId: "s-initial" });
  assert.equal(firstSession.answer.error, undefined);

  // Direct reproduction: send libfx/new while session/prompt is streaming from a held gateway.
  const hold = gateway.queueHoldStream("streaming-delta");
  const promptId = fx.send("session/prompt", {
    sessionId: "s-initial",
    prompt: [{ type: "text", text: "hello" }],
  });
  await withTimeout(hold.started, "held chat request start");
  await fx.waitFor("initial streamed chunk", () =>
    fx.updates.some((u) => u.sessionUpdate === "agent_message_chunk" && u.content?.text?.includes("streaming-delta")));

  const orderBefore = fx.responseOrder.length;
  const newId = fx.send("libfx/new", { sessionId: "s-replaced" });
  try {
    await fx.waitFor("libfx/new or prompt response", () => fx.answers.has(newId) || fx.answers.has(promptId));
    if (fx.answers.has(newId) && !fx.answers.has(promptId)) {
      assert.fail(
        `libfx/new #${newId} replied before in-flight session/prompt #${promptId} finished: `
          + `${JSON.stringify(fx.answers.get(newId))}`,
      );
    }
    await fx.waitFor("libfx/new response", () => fx.answers.has(newId));
  } finally {
    hold.release();
  }
  const seen = fx.responseOrder.slice(orderBefore);
  assert.deepEqual(
    seen,
    [promptId, newId],
    `expected prompt #${promptId} to finish before libfx/new #${newId}, got order ${JSON.stringify(seen)} `
      + `prompt=${JSON.stringify(fx.answers.get(promptId))} new=${JSON.stringify(fx.answers.get(newId))}`,
  );
  assert.equal(fx.answers.get(promptId).result?.stopReason, "cancelled");
  assert.equal(fx.answers.get(newId).result?.sessionId, "s-replaced");

  // Confirm the replacement session can run a normal prompt to completion.
  gateway.queueComplete("after-replace");
  const followUp = await fx.request("session/prompt", {
    sessionId: "s-replaced",
    prompt: [{ type: "text", text: "confirm" }],
  });
  assert.equal(followUp.answer.result?.stopReason, "end_turn");

  // Fixed-seed randomized sequence of held-prompt replacements, completed turns, and idle replacements.
  const rand = mulberry32(0x2026d319);
  let activeSessionId = "s-replaced";
  let seq = 1;
  for (let step = 0; step < 8; step++) {
    const choice = Math.floor(rand() * 3);
    if (choice === 0) {
      const marker = `delta-${step}`;
      const stepHold = gateway.queueHoldStream(marker);
      const updatesBefore = fx.updates.length;
      const pId = fx.send("session/prompt", {
        sessionId: activeSessionId,
        prompt: [{ type: "text", text: `held-${step}` }],
      });
      await withTimeout(stepHold.started, `step ${step} held chat`);
      await fx.waitFor(`step ${step} chunk`, () =>
        fx.updates.slice(updatesBefore).some((u) => u.sessionUpdate === "agent_message_chunk" && u.content?.text?.includes(marker)));

      const nextSid = `s-seq-${seq++}`;
      const beforeIdx = fx.responseOrder.length;
      const nId = fx.send("libfx/new", { sessionId: nextSid });
      try {
        await fx.waitFor(`step ${step} replacement or prompt`, () => fx.answers.has(nId) || fx.answers.has(pId));
        if (fx.answers.has(nId) && !fx.answers.has(pId)) {
          assert.fail(`step ${step}: libfx/new #${nId} replied before in-flight session/prompt #${pId} finished`);
        }
        await fx.waitFor(`step ${step} replacement`, () => fx.answers.has(nId));
      } finally {
        stepHold.release();
      }
      const slice = fx.responseOrder.slice(beforeIdx);
      assert.deepEqual(slice, [pId, nId], `step ${step} wrong response order: ${JSON.stringify(slice)}`);
      assert.equal(fx.answers.get(pId).result?.stopReason, "cancelled");
      assert.equal(fx.answers.get(nId).result?.sessionId, nextSid);
      activeSessionId = nextSid;
    } else if (choice === 1) {
      gateway.queueComplete(`done-${step}`);
      const done = await fx.request("session/prompt", {
        sessionId: activeSessionId,
        prompt: [{ type: "text", text: `turn-${step}` }],
      });
      assert.equal(done.answer.result?.stopReason, "end_turn");
    } else {
      const nextSid = `s-seq-${seq++}`;
      const replaced = await fx.request("libfx/new", { sessionId: nextSid });
      assert.equal(replaced.answer.error, undefined);
      assert.equal(replaced.answer.result?.sessionId, nextSid);
      activeSessionId = nextSid;
    }
  }

  // Pre-status stall: send libfx/new before the gateway sends response headers.
  const preStatusHold = gateway.queueHoldBeforeStatus();
  const prePromptId = fx.send("session/prompt", {
    sessionId: activeSessionId,
    prompt: [{ type: "text", text: "before-headers" }],
  });
  await withTimeout(preStatusHold.started, "pre-status chat request start");
  const preOrderBefore = fx.responseOrder.length;
  const preNewId = fx.send("libfx/new", { sessionId: "s-pre-status" });
  try {
    await fx.waitFor("pre-status prompt and libfx/new", () => fx.answers.has(prePromptId) && fx.answers.has(preNewId));
  } finally {
    preStatusHold.release();
  }
  assert.deepEqual(fx.responseOrder.slice(preOrderBefore), [prePromptId, preNewId]);
  assert.equal(fx.answers.get(prePromptId).result?.stopReason, "cancelled");
  assert.equal(fx.answers.get(preNewId).result?.sessionId, "s-pre-status");

  gateway.queueComplete("after-pre-status");
  const afterPre = await fx.request("session/prompt", {
    sessionId: "s-pre-status",
    prompt: [{ type: "text", text: "confirm-pre-status" }],
  });
  assert.equal(afterPre.answer.result?.stopReason, "end_turn");

  await fx.close();
  console.log("native core libfx/new session replacement passed");
} finally {
  if (fx) await fx.close();
  gateway.close();
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
