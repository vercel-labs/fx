#!/usr/bin/env node
// Verifies native journaled steering behavior across resume and abandonment:
// 1. Resuming an open turn (in the same core after a yield, or in a new core
//    after `libfx/journal_open`) keeps the open turn's already-accepted input
//    ids (placed, withdrawn, or pending) so a repeated id is rejected with
//    "Invalid or repeated input id" instead of appending a second
//    `input_accepted`, while a fresh id succeeds and the next turn may reuse
//    the old id.
// 2. A rejected non-resume prompt while an open turn remains keeps those input
//    ids intact for a later resume.
// 3. Starting a new prompt that abandons an open turn never accepts
//    `libfx/steer` before the abandoned turn's `turn_committed` is appended, so
//    the resulting journal always reopens cleanly, and a cancel during that
//    window keeps steering closed once the abandoned turn commits.
//
//   node sdk/tests/test-native-core-steer-resume-ids.mjs [libfx.node] [mode]
import { strict as assert } from "node:assert";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const mode = process.argv[3] || "all";
const addon = createRequire(import.meta.url)(addonPath);
const MODEL = "native/test-model";
const SESSION_ID = "steer-resume-ids";
const STEP_MS = 10_000;

function openCore(home, workspace, { autoReply = false } = {}) {
  const core = addon.createCore({
    apiKey: "steer-resume-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  let replyCount = 0;
  const answers = new Map();
  const journalEvents = [];
  const pendingFetches = [];
  const sendRaw = (line) => addon.writeCore(core, Buffer.from(line));
  const send = (message) => sendRaw(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
  const finishFetch = (fetch, text) => {
    try {
      addon.startCoreFetchResponse(core, fetch.handle, 200);
      const body = `data: ${JSON.stringify({ type: "text-delta", delta: text })}\n\n`
        + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
      addon.pushCoreFetchResponse(core, fetch.handle, Buffer.from(body));
      addon.finishCoreFetch(core, fetch.handle);
    } catch {
      // The core may have already closed the fetch on cancel.
    }
  };
  const handle = (message) => {
    if (message.method === "libfx/journal_append") journalEvents.push(...message.params.events);
    else if (message.method === "libfx/journal_flush") send({ id: message.id, result: {} });
    else if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
  };
  const waiters = new Set();
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) if (line) handle(JSON.parse(line));
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      const request = JSON.parse(taken.request.toString("utf8"));
      if (request.method === "GET") {
        addon.startCoreFetchResponse(core, request.handle, 200);
        addon.pushCoreFetchResponse(
          core,
          request.handle,
          Buffer.from(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })),
        );
        addon.finishCoreFetch(core, request.handle);
      } else if (autoReply) {
        finishFetch(request, `reply-${++replyCount}`);
      } else {
        pendingFetches.push(request);
      }
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });

  const waitFor = (ready, label) => new Promise((resolveValue, rejectValue) => {
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      const value = ready();
      if (!value) return;
      settle();
      resolveValue(value);
    };
    const expire = () => {
      settle();
      rejectValue(new Error(`timed out waiting for ${label}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    pump();
  });

  const makeRequest = (method, params) => {
    const id = nextId++;
    const line = `${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`;
    const promise = waitFor(() => answers.get(id), method);
    return { id, line, promise };
  };
  const request = (method, params) => {
    const req = makeRequest(method, params);
    sendRaw(req.line);
    pump();
    return req.promise;
  };
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const nextFetch = () => waitFor(() => pendingFetches.shift(), "model fetch");
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return {
    core,
    sendRaw,
    makeRequest,
    request,
    result,
    waitFor,
    nextFetch,
    finishFetch,
    journalEvents,
    pump,
    close,
  };
}

async function openJournal(fx, events) {
  await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await fx.result("libfx/new", { sessionId: SESSION_ID });
  const params = { sessionId: SESSION_ID };
  if (events) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(events)));
    params.journalAttachment = 1;
  }
  return fx.request("libfx/journal_open", params);
}

async function assertJournalReopens(home, workspace, events, label) {
  const check = openCore(home, workspace);
  try {
    const answer = await openJournal(check, events);
    assert.equal(answer.error, undefined, `${label}: reopen failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  } finally {
    await check.close();
  }
}

async function runYieldedTurn(home, workspace) {
  const fx = openCore(home, workspace);
  const opened = await openJournal(fx, null);
  assert.equal(opened.error, undefined);
  const turn1 = fx.request("session/prompt", {
    sessionId: SESSION_ID,
    prompt: [{ type: "text", text: "turn one" }],
    _meta: { fx: { yieldAt: 1 } },
  });
  const fetch1 = await fx.nextFetch();
  // Accept and withdraw s_w, then accept s_placed while fetch1 waits before any text delta.
  await fx.result("libfx/steer", { sessionId: SESSION_ID, text: "drop me", id: "s_w" });
  assert.equal((await fx.result("libfx/withdraw", { sessionId: SESSION_ID, id: "s_w" })).result, "withdrawn");
  await fx.result("libfx/steer", { sessionId: SESSION_ID, text: "be brief", id: "s_placed" });
  const acceptedIdx = await fx.waitFor(
    () => fx.journalEvents.findIndex((e) => e.type === "input_accepted" && e.data?.id === "s_placed") + 1,
    "input_accepted for s_placed",
  );
  const crashedPending = structuredClone(fx.journalEvents.slice(0, acceptedIdx));
  fx.finishFetch(fetch1, "first reply");
  const yielded = await turn1;
  assert.equal(yielded.error, undefined, `turn1 failed: ${JSON.stringify(yielded.error)}`);
  assert.equal(yielded.result.stopReason, "yielded");
  const yieldedEvents = structuredClone(fx.journalEvents);
  return { fx, yieldedEvents, crashedPending };
}

async function testSameProcessResume(home, workspace) {
  const { fx, yieldedEvents, crashedPending } = await runYieldedTurn(home, workspace);
  try {
    // An invalid empty non-resume prompt leaves the open turn and its used input ids intact.
    const emptyPrompt = await fx.request("session/prompt", { sessionId: SESSION_ID, prompt: [] });
    assert.ok(emptyPrompt.error, "empty prompt must be rejected");

    const resumed = fx.request("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [],
      _meta: { fx: { continueRecovery: true } },
    });
    const fetch2 = await fx.nextFetch();
    const dupPlaced = await fx.request("libfx/steer", { sessionId: SESSION_ID, text: "again", id: "s_placed" });
    const dupWithdrawn = await fx.request("libfx/steer", { sessionId: SESSION_ID, text: "again", id: "s_w" });
    const fresh = await fx.request("libfx/steer", { sessionId: SESSION_ID, text: "fresh", id: "s_fresh" });
    assert.equal(fresh.error, undefined, `fresh steer failed: ${JSON.stringify(fresh.error)}`);
    fx.finishFetch(fetch2, "second reply");
    const fetch3 = await fx.nextFetch();
    fx.finishFetch(fetch3, "final reply");
    assert.equal((await resumed).result.stopReason, "end_turn");
    await assertJournalReopens(home, workspace, fx.journalEvents, "same-process resume");
    assert.ok(dupPlaced.error, "same-process resume must reject repeated placed id");
    assert.match(dupPlaced.error.message, /Invalid or repeated input id/);
    assert.ok(dupWithdrawn.error, "same-process resume must reject repeated withdrawn id");
    assert.match(dupWithdrawn.error.message, /Invalid or repeated input id/);

    // Next turn may reuse s_placed and s_w.
    const turn2 = fx.request("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [{ type: "text", text: "turn two" }],
    });
    const fetch4 = await fx.nextFetch();
    await fx.result("libfx/steer", { sessionId: SESSION_ID, text: "reused placed", id: "s_placed" });
    await fx.result("libfx/steer", { sessionId: SESSION_ID, text: "reused withdrawn", id: "s_w" });
    fx.finishFetch(fetch4, "turn two a");
    const fetch5 = await fx.nextFetch();
    fx.finishFetch(fetch5, "turn two b");
    assert.equal((await turn2).result.stopReason, "end_turn");
    await assertJournalReopens(home, workspace, fx.journalEvents, "after next turn reuse");
    return { yieldedEvents, crashedPending };
  } finally {
    await fx.close();
  }
}

async function testCrossProcessResume(home, workspace, events, blockedIds, label) {
  const fx = openCore(home, workspace);
  try {
    const opened = await openJournal(fx, events);
    assert.equal(opened.error, undefined, `${label}: open failed: ${JSON.stringify(opened.error)}`);
    assert.equal(opened.result.resumable, true, `${label}: expected resumable`);
    const resumed = fx.request("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [],
      _meta: { fx: { continueRecovery: true } },
    });
    const fetch1 = await fx.nextFetch();
    const dupAnswers = [];
    for (const id of blockedIds) {
      dupAnswers.push([id, await fx.request("libfx/steer", { sessionId: SESSION_ID, text: "dup", id })]);
    }
    await fx.result("libfx/steer", { sessionId: SESSION_ID, text: "fresh", id: "s_new" });
    fx.finishFetch(fetch1, "resumed a");
    const fetch2 = await fx.nextFetch();
    fx.finishFetch(fetch2, "resumed b");
    assert.equal((await resumed).result.stopReason, "end_turn");
    const combined = [...structuredClone(events), ...fx.journalEvents];
    await assertJournalReopens(home, workspace, combined, label);
    for (const [id, dup] of dupAnswers) {
      assert.ok(dup.error, `${label}: must reject repeated id ${id}`);
      assert.match(dup.error.message, /Invalid or repeated input id/);
    }
  } finally {
    await fx.close();
  }
}

async function testAbandonRace(home, workspace, yieldedEvents) {
  for (let trial = 0; trial < 20; trial += 1) {
    const fx = openCore(home, workspace, { autoReply: true });
    try {
      const opened = await openJournal(fx, yieldedEvents);
      assert.equal(opened.error, undefined);
      assert.equal(opened.result.resumable, true);
      const steerId = `s_abandon_${trial}`;
      const promptReq = fx.makeRequest("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [{ type: "text", text: `abandon ${trial}` }],
      });
      const steerReq = fx.makeRequest("libfx/steer", {
        sessionId: SESSION_ID,
        text: "concurrent steer",
        id: steerId,
      });
      // Write both frames together so the reader processes libfx/steer immediately.
      fx.sendRaw(promptReq.line + steerReq.line);
      fx.pump();
      const [promptAns, steerAns] = await Promise.all([promptReq.promise, steerReq.promise]);
      assert.equal(promptAns.error, undefined, `abandon trial ${trial} prompt failed: ${JSON.stringify(promptAns.error)}`);
      const added = fx.journalEvents;
      const committedIdx = added.findIndex((e) => e.type === "turn_committed");
      const acceptedIdx = added.findIndex((e) => e.type === "input_accepted" && e.data?.id === steerId);
      assert.ok(committedIdx >= 0, `abandon trial ${trial}: expected abandoned turn_committed`);
      assert.ok(
        acceptedIdx < 0 || acceptedIdx > committedIdx,
        `abandon trial ${trial}: input_accepted (${acceptedIdx}) preceded turn_committed (${committedIdx})`,
      );
      if (steerAns.error) {
        assert.match(steerAns.error.message, /No prompt is running/);
      }
      const combined = [...structuredClone(yieldedEvents), ...added];
      await assertJournalReopens(home, workspace, combined, `abandon trial ${trial}`);
    } finally {
      await fx.close();
    }
  }
  // After the abandoned turn commits, a fresh prompt may also reuse old steer ids.
  const fx = openCore(home, workspace);
  try {
    await openJournal(fx, yieldedEvents);
    const turn2 = fx.request("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [{ type: "text", text: "after abandon" }],
    });
    const f1 = await fx.nextFetch();
    await fx.result("libfx/steer", { sessionId: SESSION_ID, text: "reused after abandon", id: "s_placed" });
    fx.finishFetch(f1, "a");
    const f2 = await fx.nextFetch();
    fx.finishFetch(f2, "b");
    assert.equal((await turn2).result.stopReason, "end_turn");
    await assertJournalReopens(home, workspace, [...structuredClone(yieldedEvents), ...fx.journalEvents], "reuse after abandon");
  } finally {
    await fx.close();
  }
}

async function testAbandonWithCancel(home, workspace, yieldedEvents) {
  for (let trial = 0; trial < 10; trial += 1) {
    const fx = openCore(home, workspace, { autoReply: true });
    try {
      const opened = await openJournal(fx, yieldedEvents);
      assert.equal(opened.error, undefined);
      const promptReq = fx.makeRequest("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [{ type: "text", text: `abandon cancel ${trial}` }],
      });
      const cancelLine = `${JSON.stringify({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId: SESSION_ID } })}\n`;
      const steerReq = fx.makeRequest("libfx/steer", {
        sessionId: SESSION_ID,
        text: "after cancel",
        id: `s_cancel_${trial}`,
      });
      fx.sendRaw(promptReq.line + cancelLine + steerReq.line);
      fx.pump();
      const [promptAns, steerAns] = await Promise.all([promptReq.promise, steerReq.promise]);
      assert.equal(promptAns.error, undefined, `cancel trial ${trial} prompt failed: ${JSON.stringify(promptAns.error)}`);
      assert.ok(steerAns.error, `cancel trial ${trial}: steer after cancel must be rejected`);
      assert.match(steerAns.error.message, /No prompt is running/);
      await assertJournalReopens(home, workspace, [...structuredClone(yieldedEvents), ...fx.journalEvents], `cancel trial ${trial}`);
    } finally {
      await fx.close();
    }
  }
}

const root = mkdtempSync(join(tmpdir(), "fx-steer-resume-"));
const home = join(root, "home");
const workspace = join(root, "workspace");
mkdirSync(home, { recursive: true });
mkdirSync(workspace, { recursive: true });
try {
  if (mode === "all" || mode === "2a") {
    const { yieldedEvents, crashedPending } = await testSameProcessResume(home, workspace);
    await testCrossProcessResume(home, workspace, yieldedEvents, ["s_placed", "s_w"], "cross-process yielded resume");
    await testCrossProcessResume(home, workspace, crashedPending, ["s_placed", "s_w"], "cross-process crashed resume");
    if (mode === "all") {
      await testAbandonRace(home, workspace, yieldedEvents);
      await testAbandonWithCancel(home, workspace, yieldedEvents);
    }
  } else if (mode === "2a-cross") {
    const { fx, yieldedEvents } = await runYieldedTurn(home, workspace);
    await fx.close();
    await testCrossProcessResume(home, workspace, yieldedEvents, ["s_placed", "s_w"], "cross-process yielded resume");
  } else if (mode === "2b") {
    const { fx, yieldedEvents } = await runYieldedTurn(home, workspace);
    await fx.close();
    await testAbandonRace(home, workspace, yieldedEvents);
  }
  console.log(`steer-resume-ids (${mode}) passed`);
} finally {
  rmSync(root, { recursive: true, force: true });
}
