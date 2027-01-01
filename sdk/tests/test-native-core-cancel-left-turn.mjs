#!/usr/bin/env node
// Concurrent `session/cancel` and `libfx/snapshot` while `session/prompt`
// resumes or abandons a journal's left-open turn never deadlocks or crashes.
//
//   node sdk/tests/test-native-core-cancel-left-turn.mjs [libfx.node]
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
const SESSION_ID = "cancel-left-turn";
const STEP_MS = 10_000;

function openCore(home, workspace, { onPostFetch, deferFlush = false } = {}) {
  const core = addon.createCore({
    apiKey: "cancel-left-turn-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const journalEvents = [];
  let closed = false;
  const send = (message) => {
    if (!closed) addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  };
  const answerModel = (request, text) => {
    addon.startCoreFetchResponse(core, request.handle, 200);
    const body = `data: ${JSON.stringify({ type: "text-delta", delta: text })}\n\n`
      + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
    addon.pushCoreFetchResponse(core, request.handle, Buffer.from(body));
    addon.finishCoreFetch(core, request.handle);
  };
  const answerFetch = (request) => {
    if (request.method === "GET") {
      addon.startCoreFetchResponse(core, request.handle, 200);
      addon.pushCoreFetchResponse(core, request.handle, Buffer.from(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })));
      addon.finishCoreFetch(core, request.handle);
      return;
    }
    if (onPostFetch) onPostFetch(request, answerModel);
    else answerModel(request, "ok");
  };
  const handle = (message) => {
    if (message.method === "libfx/journal_append") {
      journalEvents.push(...message.params.events);
    } else if (message.method === "libfx/journal_flush") {
      if (deferFlush) {
        setImmediate(() => {
          send({ id: message.id, result: {} });
          pump();
        });
      } else {
        send({ id: message.id, result: {} });
      }
    } else if (message.method === undefined && message.id !== undefined) {
      answers.set(message.id, message);
    }
  };
  const waiters = new Set();
  const pump = () => {
    if (closed) return;
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) if (line) handle(JSON.parse(line));
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      answerFetch(JSON.parse(taken.request.toString("utf8")));
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const waitUntil = (predicate, label) => new Promise((resolveWait, rejectWait) => {
    if (predicate()) return resolveWait();
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (!predicate()) return;
      settle();
      resolveWait();
    };
    const expire = () => {
      settle();
      rejectWait(new Error(`timed out waiting for ${label}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    pump();
  });
  const request = async (method, params) => {
    const id = nextId++;
    send({ id, method, params });
    pump();
    await waitUntil(() => answers.has(id), method);
    return answers.get(id);
  };
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const close = async () => {
    closed = true;
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return { core, send, request, result, waitUntil, journalEvents, pump, close };
}

async function startJournaled(fx, events) {
  await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await fx.result("libfx/new", { sessionId: SESSION_ID });
  const params = { sessionId: SESSION_ID };
  if (events) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(events)));
    params.journalAttachment = 1;
  }
  return fx.result("libfx/journal_open", params);
}

// Deterministic xorshift32 for reproducible race orderings.
let seed = 0x5eed1e47;
function nextBit() {
  seed ^= seed << 13;
  seed ^= seed >>> 17;
  seed ^= seed << 5;
  return (seed >>> 0) & 1;
}

const home = mkdtempSync(join(tmpdir(), "fx-cancel-left-turn-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-cancel-left-turn-ws-"));
try {
  // Capture a genuine open turn (`turn_progress`) before the model answers.
  let sawPost = false;
  const producer = openCore(home, workspace, {
    onPostFetch: () => { sawPost = true; },
  });
  await startJournaled(producer, null);
  producer.send({
    id: 9001,
    method: "session/prompt",
    params: { sessionId: SESSION_ID, prompt: [{ type: "text", text: "interrupted turn" }] },
  });
  await producer.waitUntil(() => sawPost && producer.journalEvents.some((e) => e.type === "turn_progress"), "open turn_progress");
  const openEvents = [...producer.journalEvents];
  await producer.close();

  const iterations = 24;
  for (let i = 0; i < iterations; i += 1) {
    const mode = i % 3; // 0: resume, 1: cancelled resume, 2: abandon with new prompt
    const deferFlush = nextBit() === 1;
    const fx = openCore(home, workspace, {
      deferFlush,
      onPostFetch: (req, answerModel) => {
        if (nextBit() === 1) answerModel(req, `reply-${i}`);
        else addon.failCoreFetch(fx.core, req.handle);
      },
    });
    const opened = await startJournaled(fx, openEvents);
    assert.equal(opened.resumable, true, `iteration ${i}: expected resumable journal`);

    const promptParams = mode === 0
      ? { sessionId: SESSION_ID, prompt: [], _meta: { fx: { continueRecovery: true } } }
      : mode === 1
        ? { sessionId: SESSION_ID, prompt: [], _meta: { fx: { continueRecovery: true, cancelled: true } } }
        : { sessionId: SESSION_ID, prompt: [{ type: "text", text: `new-${i}` }] };

    const promptPromise = fx.request("session/prompt", promptParams);
    const snapshotPromise = fx.request("libfx/snapshot", { sessionId: SESSION_ID });
    if (nextBit() === 1) {
      fx.send({ method: "session/cancel", params: { sessionId: SESSION_ID } });
    } else {
      await fx.result("session/cancel", { sessionId: SESSION_ID }).catch(() => {});
    }
    fx.send({ method: "session/cancel", params: { sessionId: SESSION_ID } });
    fx.pump();

    const [promptAnswer, snapshotAnswer] = await Promise.all([promptPromise, snapshotPromise]);
    assert.ok(promptAnswer, `iteration ${i}: missing prompt answer`);
    if (promptAnswer.result) {
      assert.ok(
        ["cancelled", "end_turn"].includes(promptAnswer.result.stopReason),
        `iteration ${i}: unexpected stopReason ${JSON.stringify(promptAnswer.result)}`,
      );
    }
    assert.ok(snapshotAnswer.result !== undefined || snapshotAnswer.error !== undefined, `iteration ${i}: invalid snapshot response`);

    const after = await fx.result("libfx/snapshot", { sessionId: SESSION_ID });
    assert.ok(Object.hasOwn(after, "snapshotAttachment"), `iteration ${i}: missing snapshotAttachment after settle`);
    await fx.close();
  }
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
console.log("native cancel/snapshot left-turn concurrency passed: 24 iterations settled cleanly");
