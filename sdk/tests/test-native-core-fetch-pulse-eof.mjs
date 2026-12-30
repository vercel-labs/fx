#!/usr/bin/env node
// Verifies FetchBridge.statusFn pulses with 0 while waiting for HTTP headers
// and endOfInput aborts an active host fetch when stdin closes.
//
//   node sdk/tests/test-native-core-fetch-pulse-eof.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = createRequire(import.meta.url)(addonPath);
const MODEL = "native/test-model";
const STEP_MS = 5000;

function deferred() {
  let resolvePromise;
  let rejectPromise;
  const promise = new Promise((res, rej) => {
    resolvePromise = res;
    rejectPromise = rej;
  });
  void promise.catch(() => {});
  return { promise, resolve: resolvePromise, reject: rejectPromise };
}

async function bounded(promise, label, ms) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label}: exceeded ${ms} ms`)), ms);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function waitFor(predicate, label, ms = STEP_MS) {
  const deadline = performance.now() + ms;
  while (true) {
    const value = predicate();
    if (value) return value;
    if (performance.now() >= deadline) throw new Error(`timed out waiting for ${label} (${ms} ms)`);
    await new Promise((res) => setTimeout(res, 2));
  }
}

function catalogResponse() {
  return Response.json({
    object: "list",
    data: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

function sseReply(text) {
  return new Response([
    `data: ${JSON.stringify({ type: "text-delta", delta: text })}`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":2},"outputTokens":{"total":1}}}',
    "data: [DONE]",
    "",
  ].join("\n\n"), {
    status: 200,
    headers: { "content-type": "text/event-stream" },
  });
}

function openRawCore(home) {
  mkdirSync(home, { recursive: true });
  const core = addon.createCore({
    apiKey: "fetch-pulse-eof-key",
    model: MODEL,
    home,
    workspaceRoot: home,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const pumpOutput = () => {
    buffered += addon.drainCore(core).toString("utf8");
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      const message = JSON.parse(line);
      if (message.id !== undefined && message.method === undefined) answers.set(message.id, message);
    }
  };
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const request = async (method, params = {}) => {
    const id = nextId++;
    send({ id, method, params });
    return waitFor(() => {
      pumpOutput();
      return answers.get(id);
    }, method);
  };
  let catalogAnswered = false;
  const answerCatalogGet = () => {
    const taken = addon.takeCoreFetch(core);
    if (!taken) return null;
    const req = JSON.parse(taken.request.toString("utf8"));
    if (req.method === "GET") {
      addon.startCoreFetchResponse(core, req.handle, 200);
      addon.pushCoreFetchResponse(core, req.handle, Buffer.from(JSON.stringify({
        object: "list",
        data: [{ id: MODEL, type: "language" }],
      })));
      addon.finishCoreFetch(core, req.handle);
      catalogAnswered = true;
      return null;
    }
    return req;
  };
  return { core, send, request, answerCatalogGet, isCatalogAnswered: () => catalogAnswered };
}

async function testCloseCoreWhileAwaitingHeaders(home) {
  const { core, send, request, answerCatalogGet } = openRawCore(home);
  try {
    assert.ok((await request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    const created = await request("session/new");
    send({
      id: 100,
      method: "session/prompt",
      params: { sessionId: created.result.sessionId, prompt: [{ type: "text", text: "close while awaiting headers" }] },
    });
    const post = await waitFor(answerCatalogGet, "model POST fetch");
    assert.equal(post.method, "POST");
    assert.equal(addon.coreFetchActive(core, post.handle), true, "POST should be active before closeCore");
    const started = performance.now();
    addon.closeCore(core);
    await waitFor(() => addon.coreExited(core), "core exit after closeCore", 1000);
    const elapsedMs = performance.now() - started;
    assert.ok(elapsedMs < 1000, `closeCore exit took ${elapsedMs.toFixed(1)} ms`);
    assert.equal(addon.coreFetchActive(core, post.handle), false, "POST should be retired after closeCore");
    assert.equal(addon.coreExitCode(core), 0, "core should exit with code 0");
    return `exited in ${elapsedMs.toFixed(1)} ms`;
  } finally {
    try { addon.abortCoreFetch(core); } catch {}
    try { addon.closeCore(core); } catch {}
    try { addon.destroyCore(core); } catch {}
  }
}

async function testCloseCoreWhileRequestPending(home) {
  const { core, send, request, answerCatalogGet, isCatalogAnswered } = openRawCore(home);
  try {
    assert.ok((await request("initialize", { protocolVersion: 1, clientCapabilities: {} })).result);
    const created = await request("session/new");
    send({
      id: 100,
      method: "session/prompt",
      params: { sessionId: created.result.sessionId, prompt: [{ type: "text", text: "close while request pending" }] },
    });
    // Answer handle 1 (catalog GET), then leave handle 2 (model POST) untaken.
    await waitFor(() => {
      if (!isCatalogAnswered()) {
        const req = answerCatalogGet();
        assert.equal(req, null, "expected catalog GET before POST");
        return false;
      }
      return addon.coreFetchActive(core, 2);
    }, "pending POST handle 2");
    const started = performance.now();
    addon.closeCore(core);
    await waitFor(() => addon.coreExited(core), "core exit after closeCore on pending request", 1000);
    const elapsedMs = performance.now() - started;
    assert.ok(elapsedMs < 1000, `closeCore exit took ${elapsedMs.toFixed(1)} ms`);
    assert.equal(addon.coreFetchActive(core, 2), false, "pending POST should be retired after closeCore");
    assert.equal(addon.coreExitCode(core), 0, "core should exit with code 0");
    return `exited in ${elapsedMs.toFixed(1)} ms`;
  } finally {
    try { addon.abortCoreFetch(core); } catch {}
    try { addon.closeCore(core); } catch {}
    try { addon.destroyCore(core); } catch {}
  }
}

async function testSteerInterruptsWhileAwaitingHeaders() {
  let postCount = 0;
  let coreHandle = null;
  const firstStarted = deferred();
  const firstAborted = deferred();
  const secondReceived = deferred();
  const wrappedAddon = {
    ...addon,
    createCore(options) {
      coreHandle = addon.createCore(options);
      return coreHandle;
    },
  };
  const agent = await createFxEngine({
    backend: "native",
    nativeAddon: wrappedAddon,
    apiKey: "fetch-pulse-steer-key",
    model: MODEL,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    fetch(_input, { method, signal, body }) {
      if (method === "GET") return Promise.resolve(catalogResponse());
      postCount += 1;
      if (postCount === 1) {
        firstStarted.resolve();
        return new Promise((_res, reject) => {
          const onAbort = () => {
            firstAborted.resolve(performance.now());
            reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
          };
          if (signal.aborted) onAbort();
          else signal.addEventListener("abort", onAbort, { once: true });
        });
      }
      const text = Buffer.from(body).toString("utf8");
      secondReceived.resolve({ at: performance.now(), body: text });
      return Promise.resolve(sseReply("steered-ok"));
    },
  });
  try {
    const turn = agent.prompt("initial work");
    let output = "";
    const reading = (async () => {
      for await (const event of turn) {
        if (event.type === "text_delta") output += event.delta;
      }
    })();
    void reading.catch(() => {});
    await bounded(firstStarted.promise, "first POST start", STEP_MS);
    const steeredAt = performance.now();
    const steerPromise = turn.steer("change direction");
    void steerPromise.catch(() => {});
    const [steered, abortedAt, second] = await bounded(
      Promise.all([steerPromise, firstAborted.promise, secondReceived.promise]),
      "steer wake while awaiting headers",
      500,
    );
    const wakeMs = Math.max(abortedAt, second.at) - steeredAt;
    assert.ok(steered?.id, "steer should resolve with an id once placed");
    assert.ok(wakeMs < 500, `steer wake took ${wakeMs.toFixed(1)} ms`);
    assert.ok(second.body.includes("change direction"), "second POST omitted steering text");
    const result = await bounded(turn.result, "steered turn result", STEP_MS);
    await bounded(reading, "steered turn reader", STEP_MS);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(output, "steered-ok");
    return `woke in ${wakeMs.toFixed(1)} ms`;
  } finally {
    if (coreHandle) {
      try { addon.abortCoreFetch(coreHandle); } catch {}
    }
    await agent.close().catch(() => {});
  }
}

async function testSlowHeadersAcrossPulsesSucceed() {
  let postCount = 0;
  let aborted = false;
  const agent = await createFxEngine({
    backend: "native",
    nativeAddon: addonPath,
    apiKey: "fetch-pulse-slow-key",
    model: MODEL,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
    fetch(_input, { method, signal }) {
      if (method === "GET") return Promise.resolve(catalogResponse());
      postCount += 1;
      return new Promise((res, reject) => {
        const timer = setTimeout(() => res(sseReply("slow-headers-ok")), 160);
        const onAbort = () => {
          aborted = true;
          clearTimeout(timer);
          reject(signal.reason ?? new DOMException("Aborted", "AbortError"));
        };
        if (signal.aborted) onAbort();
        else signal.addEventListener("abort", onAbort, { once: true });
      });
    },
  });
  try {
    const started = performance.now();
    const turn = agent.prompt("wait for slow headers");
    let output = "";
    for await (const event of turn) {
      if (event.type === "text_delta") output += event.delta;
    }
    const result = await bounded(turn.result, "slow-header turn result", STEP_MS);
    const elapsedMs = performance.now() - started;
    assert.equal(aborted, false, "slow-header fetch must not be aborted by timeout pulse");
    assert.equal(postCount, 1, "slow-header fetch must succeed on the first attempt");
    assert.equal(result.stopReason, "end_turn");
    assert.equal(output, "slow-headers-ok");
    assert.ok(elapsedMs >= 150, `expected >= 150 ms delay, saw ${elapsedMs.toFixed(1)} ms`);
    return `succeeded in ${elapsedMs.toFixed(1)} ms`;
  } finally {
    await agent.close();
  }
}

const tempRoot = mkdtempSync(join(tmpdir(), "fx-fetch-pulse-eof-"));
const cases = [
  ["closeCore while awaiting headers", () => testCloseCoreWhileAwaitingHeaders(join(tempRoot, "c1"))],
  ["closeCore while request pending", () => testCloseCoreWhileRequestPending(join(tempRoot, "c2"))],
  ["steer interrupts while awaiting headers", testSteerInterruptsWhileAwaitingHeaders],
  ["slow headers across multiple pulses", testSlowHeadersAcrossPulsesSucceed],
];
let failures = 0;
try {
  for (const [name, fn] of cases) {
    try {
      const detail = await fn();
      console.log(`PASS: ${name} (${detail})`);
    } catch (error) {
      failures += 1;
      console.error(`FAIL: ${name}: ${error?.message ?? error}`);
    }
  }
} finally {
  rmSync(tempRoot, { recursive: true, force: true });
}
if (failures > 0) process.exit(1);
console.log("native fetch pulse and EOF abort passed");
