#!/usr/bin/env node
// A `session/load` of the active journaled libfx session replays the history
// its journal holds: the turns `libfx/journal_open` folded in from the host's
// stored events and the turn run since. A journal keeps no history a read
// visits, so the replay comes from memory (`sendActiveHistoryUpdates` in
// `src/acp/sessions.zig`, `Fact.saved_history` in
// `src/core/session/session_sink.zig`).
//
// The first core runs one turn on a new journal and keeps the events it
// appends, as a host stores them. The second core opens the same session
// from those events, runs a second turn, and loads the session.
//
//   node sdk/tests/test-native-core-journal-reload.mjs [libfx.node]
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
const SESSION_ID = "journal-reload";
const STEP_MS = 10_000;

function openCore(home, workspace, replies) {
  const core = addon.createCore({ apiKey: "journal-reload-key", model: MODEL, home, workspaceRoot: workspace, gatewayChatUrl: "http://127.0.0.1:9/chat" });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const updates = [];
  const journalEvents = [];
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const answerFetch = (request) => {
    addon.startCoreFetchResponse(core, request.handle, 200);
    const body = request.method === "GET"
      ? JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })
      : `data: ${JSON.stringify({ type: "text-delta", delta: replies.shift() })}\n\n`
        + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
    addon.pushCoreFetchResponse(core, request.handle, Buffer.from(body));
    addon.finishCoreFetch(core, request.handle);
  };
  const handle = (message) => {
    if (message.method === "session/update") updates.push(message.params.update);
    else if (message.method === "libfx/journal_append") journalEvents.push(...message.params.events);
    else if (message.method === "libfx/journal_flush") send({ id: message.id, result: {} });
    else if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
  };
  const waiters = new Set();
  // A wake byte comes only when the output queue stops being empty, so each
  // pump drains it until it is empty again.
  const pump = () => {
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
  // The core writes a byte here when it has output or a fetch for the host.
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  // Some runtimes adopt the descriptor only on connect(), as `sdk/node.js` notes.
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const request = (method, params) => new Promise((resolveAnswer, rejectAnswer) => {
    const id = nextId++;
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (!answers.has(id)) return;
      settle();
      resolveAnswer(answers.get(id));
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
  return { core, request, result, updates, journalEvents, close };
}

async function startJournaledSession(fx, journalEvents) {
  await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await fx.result("libfx/new", { sessionId: SESSION_ID });
  const params = { sessionId: SESSION_ID };
  if (journalEvents) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(journalEvents)));
    params.journalAttachment = 1;
  }
  return fx.result("libfx/journal_open", params);
}

function chunkTexts(updates, kind) {
  return updates.filter((update) => update.sessionUpdate === kind).map((update) => update.content.text);
}

const home = mkdtempSync(join(tmpdir(), "fx-journal-reload-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-journal-reload-workspace-"));
try {
  const first = openCore(home, workspace, ["first answer"]);
  await startJournaledSession(first, null);
  assert.equal((await first.result("session/prompt", { sessionId: SESSION_ID, prompt: [{ type: "text", text: "first question" }] })).stopReason, "end_turn");
  const stored = [...first.journalEvents];
  await first.close();
  assert.ok(stored.length > 0, "the first turn appended no journal events");

  const second = openCore(home, workspace, ["second answer"]);
  const opened = await startJournaledSession(second, stored);
  assert.equal(opened.turns, 1);
  assert.equal((await second.result("session/prompt", { sessionId: SESSION_ID, prompt: [{ type: "text", text: "second question" }] })).stopReason, "end_turn");

  second.updates.length = 0;
  const load = await second.request("session/load", { sessionId: SESSION_ID, mcpServers: [] });
  assert.equal(load.error, undefined, `session/load failed: ${JSON.stringify(load.error)}`);
  assert.ok(load.result);
  assert.deepEqual(chunkTexts(second.updates, "user_message_chunk"), ["first question", "second question"]);
  assert.deepEqual(chunkTexts(second.updates, "agent_message_chunk"), ["first answer", "second answer"]);
  await second.close();
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
console.log("native journaled session/load passed: the folded turn and the new turn replayed");
