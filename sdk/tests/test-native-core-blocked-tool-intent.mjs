#!/usr/bin/env node
// A journaled `tool_intent` records only local tool calls that are ready to
// run. A call blocked for malformed arguments in a concurrent batch
// `[lookup("{bad"), hold({})]` (both `idempotent: true` and `writes: false`)
// must not appear in `tool_intent` while `hold` is running, nor in
// `runningCalls` or rerun with `{}` after a reopen mid-`hold`. A
// provider-executed call in the same batch must also stay out of `tool_intent`.
//
//   node sdk/tests/test-native-core-blocked-tool-intent.mjs [libfx.node]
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
const STEP_MS = 10_000;

const TOOLS = [
  {
    name: "lookup",
    description: "Look up a key",
    inputSchema: { type: "object", properties: { key: { type: "string" }, q: { type: "string" } } },
    writes: false,
    idempotent: true,
  },
  {
    name: "hold",
    description: "Hold until released",
    inputSchema: { type: "object", properties: {} },
    writes: false,
    idempotent: true,
  },
  {
    name: "hold_seq",
    description: "Sequential writer that holds until released",
    inputSchema: { type: "object", properties: {} },
    writes: true,
    idempotent: true,
  },
];

function sse(events) {
  return `${events.map((event) => `data: ${JSON.stringify(event)}`).join("\n\n")}\n\ndata: [DONE]\n\n`;
}

function openCore(home, workspace, { replies, onToolCall }) {
  const core = addon.createCore({
    apiKey: "blocked-tool-intent-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const journalEvents = [];
  const toolCalls = [];
  const waiters = new Set();
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const notify = () => {
    for (const waiter of waiters) waiter();
  };
  const answerFetch = (request, rawBody) => {
    addon.startCoreFetchResponse(core, request.handle, 200);
    const next = request.method === "GET"
      ? JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] })
      : replies.shift();
    assert.notEqual(next, undefined, `unexpected extra ${request.method} request`);
    const body = typeof next === "function" ? next(JSON.parse((rawBody ?? Buffer.from("{}")).toString("utf8"))) : next;
    addon.pushCoreFetchResponse(core, request.handle, Buffer.from(body));
    addon.finishCoreFetch(core, request.handle);
  };
  const handle = (message) => {
    if (message.method === "libfx/journal_append") {
      journalEvents.push(...message.params.events);
    } else if (message.method === "libfx/journal_flush") {
      send({ id: message.id, result: {} });
    } else if (message.method === "libfx/tool_call") {
      toolCalls.push(message.params);
      onToolCall?.(message, send);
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
      answerFetch(JSON.parse(taken.request.toString("utf8")), taken.body);
    }
    notify();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const waitFor = (ready, label) => new Promise((resolveWait, rejectWait) => {
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      const value = ready();
      if (!value) return;
      settle();
      resolveWait(value);
    };
    const expire = () => {
      settle();
      rejectWait(new Error(`timed out waiting for ${label}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    pump();
  });
  const request = (method, params) => {
    const id = nextId++;
    send({ id, method, params });
    return waitFor(() => answers.get(id), method);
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
  return { core, send, request, result, waitFor, journalEvents, toolCalls, close };
}

async function startSession(fx, sessionId, journalEvents, tools = TOOLS) {
  await fx.result("initialize", {
    protocolVersion: 1,
    clientCapabilities: { libfx: { tools } },
  });
  await fx.result("libfx/new", { sessionId });
  const params = { sessionId };
  if (journalEvents) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(journalEvents)));
    params.journalAttachment = 1;
  }
  return fx.result("libfx/journal_open", params);
}

function intentIdsOf(events) {
  return events.filter((event) => event.type === "tool_intent").flatMap((event) => event.data.map((call) => call.id));
}

async function checkMidHoldIntent(home, workspace, { sessionId, tools, firstReply, heldId = "hold_1", rerunIds, skippedId }) {
  let holdArrived;
  const holdStarted = new Promise((resolveHold) => { holdArrived = resolveHold; });
  let stored;
  const first = openCore(home, workspace, {
    replies: [firstReply],
    onToolCall(message) {
      if (message.params.toolCallId === heldId) holdArrived();
    },
  });
  try {
    await startSession(first, sessionId, null, tools);
    first.send({
      id: 99,
      method: "session/prompt",
      params: { sessionId, prompt: [{ type: "text", text: "run both" }] },
    });
    await holdStarted;
    await first.waitFor(() => first.journalEvents.some((event) => event.type === "tool_intent"), "tool_intent");

    assert.deepEqual(first.toolCalls.map((call) => call.toolCallId), [heldId]);
    assert.deepEqual(
      intentIdsOf(first.journalEvents),
      [heldId],
      `expected only ${heldId} in tool_intent for ${sessionId}, got ${JSON.stringify(intentIdsOf(first.journalEvents))}`,
    );
    stored = [...first.journalEvents];
  } finally {
    await first.close();
  }

  const second = openCore(home, workspace, {
    replies: [
      sse([
        { type: "text-delta", delta: "done" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]),
    ],
    onToolCall(message, send) {
      send({ id: message.id, result: { content: "held", isError: false } });
    },
  });
  try {
    const opened = await startSession(second, sessionId, stored, tools);
    assert.equal(opened.resumable, true);
    assert.deepEqual(
      (opened.runningCalls ?? []).map((call) => call.id),
      [heldId],
      `expected only ${heldId} in runningCalls for ${sessionId}, got ${JSON.stringify(opened.runningCalls)}`,
    );
    const resumed = await second.result("session/prompt", {
      sessionId,
      prompt: [],
      _meta: { fx: { continueRecovery: true, rerun: rerunIds } },
    });
    assert.equal(resumed.stopReason, "end_turn");
    assert.deepEqual(second.toolCalls.map((call) => call.toolCallId), [heldId]);
    assert.ok(!second.toolCalls.some((call) => call.toolCallId === skippedId));
  } finally {
    await second.close();
  }
}

async function checkAllBlockedEmitsNoIntent(home, workspace) {
  const sessionId = "all-blocked-intent";
  const fx = openCore(home, workspace, {
    replies: [
      sse([
        { type: "tool-call", toolCallId: "lookup_only", toolName: "lookup", input: "{bad" },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      sse([
        { type: "text-delta", delta: "recovered" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]),
    ],
  });
  try {
    await startSession(fx, sessionId, null);
    const done = await fx.result("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "bad call" }],
    });
    assert.equal(done.stopReason, "end_turn");
    assert.deepEqual(fx.toolCalls, []);
    assert.deepEqual(intentIdsOf(fx.journalEvents), []);
  } finally {
    await fx.close();
  }
}

const home = mkdtempSync(join(tmpdir(), "fx-blocked-intent-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-blocked-intent-workspace-"));
try {
  await checkMidHoldIntent(home, workspace, {
    sessionId: "sequential-malformed",
    tools: TOOLS,
    firstReply: sse([
      { type: "tool-call", toolCallId: "hold_1", toolName: "hold_seq", input: {} },
      { type: "tool-call", toolCallId: "lookup_1", toolName: "lookup", input: "{bad" },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    rerunIds: ["lookup_1", "hold_1"],
    skippedId: "lookup_1",
  });
  await checkMidHoldIntent(home, workspace, {
    sessionId: "sequential-non-object",
    tools: TOOLS,
    firstReply: sse([
      { type: "tool-call", toolCallId: "hold_1", toolName: "hold_seq", input: {} },
      { type: "tool-call", toolCallId: "lookup_1", toolName: "lookup", input: [1] },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    rerunIds: ["lookup_1", "hold_1"],
    skippedId: "lookup_1",
  });
  await checkMidHoldIntent(home, workspace, {
    sessionId: "parallel-same-tool-malformed",
    tools: TOOLS,
    heldId: "lookup_ok",
    firstReply: sse([
      { type: "tool-call", toolCallId: "lookup_bad", toolName: "lookup", input: "{bad" },
      { type: "tool-call", toolCallId: "lookup_ok", toolName: "lookup", input: { q: "ok" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    rerunIds: ["lookup_bad", "lookup_ok"],
    skippedId: "lookup_bad",
  });
  await checkMidHoldIntent(home, workspace, {
    sessionId: "blocked-malformed",
    tools: TOOLS,
    firstReply: sse([
      { type: "tool-call", toolCallId: "lookup_1", toolName: "lookup", input: "{bad" },
      { type: "tool-call", toolCallId: "hold_1", toolName: "hold", input: {} },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    rerunIds: ["lookup_1", "hold_1"],
    skippedId: "lookup_1",
  });
  await checkMidHoldIntent(home, workspace, {
    sessionId: "blocked-non-object",
    tools: TOOLS,
    firstReply: sse([
      { type: "tool-call", toolCallId: "lookup_1", toolName: "lookup", input: [1, 2] },
      { type: "tool-call", toolCallId: "hold_1", toolName: "hold", input: {} },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]),
    rerunIds: ["lookup_1", "hold_1"],
    skippedId: "lookup_1",
  });
  await checkMidHoldIntent(home, workspace, {
    sessionId: "provider-executed-sibling",
    tools: [...TOOLS, { name: "web_search", providerExecuted: true }],
    firstReply: (payload) => {
      const providerTool = payload.tools?.find((tool) => tool.type === "provider");
      assert.ok(providerTool, `provider tool not advertised: ${JSON.stringify(payload.tools)}`);
      return sse([
        { type: "tool-input-start", id: "search_1", toolName: providerTool.name },
        { type: "tool-call", toolCallId: "search_1", toolName: providerTool.name, input: { query: "q" }, providerExecuted: true },
        { type: "tool-result", toolCallId: "search_1", result: { results: [] } },
        { type: "tool-call", toolCallId: "hold_1", toolName: "hold", input: {} },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]);
    },
    rerunIds: ["search_1", "hold_1"],
    skippedId: "search_1",
  });
  await checkAllBlockedEmitsNoIntent(home, workspace);
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
console.log("native blocked tool intent passed");
