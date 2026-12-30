#!/usr/bin/env node
// Resuming a journaled session reruns only eligible, unanswered local host
// tool calls with valid JSON-object arguments:
// - malformed or non-object `arguments_json` (including `{bad` and `[1]`) is
//   never sent to the host tool when requested for rerun;
// - calls carrying `provider_result`, `provenance: "provider_executed"`, or
//   omitted provenance are never rerun locally;
// - calls that already have a recorded `tool_result` (even when its failure
//   text matches the unfinished-call message) are not rerun when named in
//   `rerun`;
// - a rejected call in a batch `[lookup("{bad"), hold({})]` records its
//   `tool_result` before `hold` runs, so reopening after a stop during `hold`
//   leaves `lookup` out of `runningCalls` and does not rerun it;
// - a valid ambiguous `idempotent: true` host call with `{"q":"hi"}` still
//   reruns with `{ q: "hi" }`;
// - fixed-seed random malformed and non-object `arguments_json` strings are
//   all skipped while a valid sibling still reruns.
//
//   node sdk/tests/test-native-core-resume-rerun-guards.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { mkdtempSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import { createFxEngine, createMemoryPersistence } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const addon = createRequire(import.meta.url)(addonPath);
const MODEL = "native/test-model";
const SESSION_ID = "resume-rerun-guards";
const STEP_MS = 10_000;
const UNFINISHED_TEXT =
  "fx stopped while this tool was running, so it may have partly run. Check its effects before running it again.";

const TOOLS = [
  {
    name: "lookup",
    description: "Look up a value",
    idempotent: true,
    inputSchema: { type: "object", properties: { q: { type: "string" } } },
  },
  {
    name: "hold",
    description: "Wait for a reply",
    inputSchema: { type: "object", properties: {} },
  },
];

function sseText(text) {
  return (
    `data: ${JSON.stringify({ type: "text-delta", id: "t1", delta: text })}\n\n` +
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n'
  );
}

function sseFrames(frames) {
  return frames.map((frame) => `data: ${JSON.stringify(frame)}\n\n`).join("") + "data: [DONE]\n\n";
}

function openCore(home, workspace, { replies = [], onToolCall } = {}) {
  const core = addon.createCore({
    apiKey: "resume-rerun-guards-key",
    model: MODEL,
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: "http://127.0.0.1:9/chat",
  });
  let nextId = 1;
  let buffered = "";
  let closed = false;
  const answers = new Map();
  const journalEvents = [];
  const toolCalls = [];
  const chatBodies = [];
  const waiters = new Set();

  const send = (message) => {
    if (closed) return;
    addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  };

  const notify = () => {
    for (const waiter of waiters) waiter();
  };

  const answerFetch = (taken) => {
    const request = JSON.parse(taken.request.toString("utf8"));
    let body;
    if (request.method === "GET") {
      body = JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] });
    } else {
      chatBodies.push(taken.body ? taken.body.toString("utf8") : "");
      body = replies.length > 0 ? replies.shift() : sseText("done");
    }
    addon.startCoreFetchResponse(core, request.handle, 200);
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
      if (onToolCall) {
        const reply = onToolCall(message);
        if (reply !== undefined) send({ id: message.id, result: reply });
      } else {
        send({
          id: message.id,
          result: { content: `ok:${JSON.stringify(message.params.input)}`, isError: false },
        });
      }
    } else if (message.method === undefined && message.id !== undefined) {
      answers.set(message.id, message);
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
      handle(JSON.parse(line));
    }
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      answerFetch(taken);
    }
    notify();
  };

  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });

  const waitFor = (label, predicate) =>
    new Promise((resolveWait, rejectWait) => {
      if (predicate()) {
        resolveWait();
        return;
      }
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

  const startRequest = (method, params) => {
    const id = nextId++;
    send({ id, method, params });
    pump();
    return id;
  };

  const request = async (method, params) => {
    const id = startRequest(method, params);
    await waitFor(method, () => answers.has(id));
    return answers.get(id);
  };

  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };

  const close = async () => {
    if (closed) return;
    closed = true;
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };

  return { core, startRequest, request, result, waitFor, journalEvents, toolCalls, chatBodies, close };
}

async function openJournal(fx, events) {
  await fx.result("initialize", {
    protocolVersion: 1,
    clientCapabilities: { libfx: { tools: TOOLS } },
  });
  await fx.result("libfx/new", { sessionId: SESSION_ID });
  const params = { sessionId: SESSION_ID };
  if (events) {
    addon.writeCoreAttachment(fx.core, 1, Buffer.from(JSON.stringify(events)));
    params.journalAttachment = 1;
  }
  return fx.result("libfx/journal_open", params);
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

function randomMalformedArgs(rand) {
  const atoms = ["{", "}", "[", "]", ":", ",", '"', "\\", "a", "1", "true", "null", " ", "\n"];
  const kind = Math.floor(rand() * 5);
  if (kind === 0) return `{"q":${atoms[Math.floor(rand() * atoms.length)]}`;
  if (kind === 1) return `{"a":1,"a":${Math.floor(rand() * 100)}}`;
  if (kind === 2) return `{"a":1}{"b":${Math.floor(rand() * 100)}}`;
  if (kind === 3) return `${"{".repeat(140)}${"}".repeat(140)}`;
  let out = "{";
  const len = 1 + Math.floor(rand() * 12);
  for (let i = 0; i < len; i++) out += atoms[Math.floor(rand() * atoms.length)];
  return out.endsWith("}") ? `${out},` : out;
}

function randomNonObjectArgs(rand) {
  const kind = Math.floor(rand() * 5);
  if (kind === 0) return JSON.stringify([Math.floor(rand() * 100), "x"]);
  if (kind === 1) return JSON.stringify(`str-${Math.floor(rand() * 1000)}`);
  if (kind === 2) return String(Math.floor(rand() * 10000) - 5000);
  if (kind === 3) return rand() < 0.5 ? "true" : "false";
  return "null";
}

function isMalformedOrNonObject(text) {
  if (text.length > 200) return true;
  try {
    const parsed = JSON.parse(text);
    return parsed === null || typeof parsed !== "object" || Array.isArray(parsed) || text.includes('"a":1,"a":');
  } catch {
    return true;
  }
}

const home = mkdtempSync(join(tmpdir(), "fx-resume-rerun-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-resume-rerun-ws-"));

const failures = [];
async function runCase(name, fn) {
  try {
    await fn();
  } catch (error) {
    failures.push({ name, error });
    console.error(`FAIL ${name}: ${error.message}`);
  }
}

try {
  // Capture a baseline open-turn `turn_progress` event generated by this core.
  let baseProgress;
  {
    const seed = openCore(home, workspace, {
      replies: [
        sseFrames([
          { type: "tool-call", toolCallId: "seed-1", toolName: "lookup", input: { q: "seed" } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        sseText("seed-done"),
      ],
    });
    await openJournal(seed, null);
    await seed.result("session/prompt", {
      sessionId: SESSION_ID,
      prompt: [{ type: "text", text: "seed" }],
    });
    baseProgress = seed.journalEvents.find((event) => event.type === "turn_progress");
    await seed.close();
  }
  assert.ok(baseProgress, "expected initial turn_progress event");

  const makeJournal = (extraEvents) => [
    baseProgress,
    ...extraEvents.map((event, index) => ({ seq: index + 2, turn: 1, ...event })),
  ];

  // 1. Malformed `arguments_json: "{bad"`, provider-executed provenance,
  //    `provider_result`, and omitted provenance must NOT execute, while a
  //    valid sibling `{"q":"hi"}` still reruns with `{ q: "hi" }`.
  await runCase("malformed and non-local calls skipped while valid sibling reruns", async () => {
    const events = makeJournal([
      {
        v: 8,
        type: "tool_intent",
        data: [
          { id: "c-bad", name: "lookup", arguments_json: "{bad", provider_result: null, provenance: "fx_local" },
          {
            id: "c-prov",
            name: "lookup",
            arguments_json: '{"q":"prov"}',
            provider_result: null,
            provenance: "provider_executed",
          },
          {
            id: "c-pres",
            name: "lookup",
            arguments_json: '{"q":"pres"}',
            provider_result: '{"ok":true}',
            provenance: "fx_local",
          },
          { id: "c-legacy", name: "lookup", arguments_json: '{"q":"old"}', provider_result: null },
          { id: "c-ok", name: "lookup", arguments_json: '{"q":"hi"}', provider_result: null, provenance: "fx_local" },
        ],
      },
    ]);
    const fx = openCore(home, workspace, { replies: [sseText("resumed")] });
    try {
      const opened = await openJournal(fx, events);
      assert.equal(opened.resumable, true);
      const rerunIds = (opened.runningCalls ?? []).map((call) => call.id);
      assert.ok(rerunIds.includes("c-bad") && rerunIds.includes("c-ok"), JSON.stringify(rerunIds));
      const resumed = await fx.result("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [],
        _meta: { fx: { continueRecovery: true, rerun: rerunIds } },
      });
      assert.equal(resumed.stopReason, "end_turn");
      assert.deepEqual(
        fx.toolCalls.map((call) => ({ id: call.toolCallId, name: call.name, input: call.input })),
        [{ id: "c-ok", name: "lookup", input: { q: "hi" } }],
        `only c-ok should rerun, got: ${JSON.stringify(fx.toolCalls)}`,
      );
    } finally {
      await fx.close();
    }
  });

  // 2. Non-object `arguments_json: "[1]"` must NOT execute the host tool.
  await runCase("non-object arguments_json skipped while valid sibling reruns", async () => {
    const events = makeJournal([
      {
        v: 8,
        type: "tool_intent",
        data: [
          { id: "c-arr", name: "lookup", arguments_json: "[1]", provider_result: null, provenance: "fx_local" },
          { id: "c-ok", name: "lookup", arguments_json: '{"q":"hi"}', provider_result: null, provenance: "fx_local" },
        ],
      },
    ]);
    const fx = openCore(home, workspace, { replies: [sseText("after-arr")] });
    try {
      const opened = await openJournal(fx, events);
      const rerunIds = (opened.runningCalls ?? []).map((call) => call.id);
      assert.ok(rerunIds.includes("c-arr"));
      // Request rerun for both; even if the downstream gateway rejects the
      // non-object history entry, `c-arr` must never be invoked on the host.
      await fx.request("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [],
        _meta: { fx: { continueRecovery: true, rerun: rerunIds } },
      });
      assert.deepEqual(
        fx.toolCalls.map((call) => ({ id: call.toolCallId, input: call.input })),
        [{ id: "c-ok", input: { q: "hi" } }],
        `non-object c-arr must not rerun, got: ${JSON.stringify(fx.toolCalls)}`,
      );
    } finally {
      await fx.close();
    }
  });

  // 3. `createFxEngine` `resume({ onAmbiguous: () => "rerun" })` with `{bad`
  //    and `[1]` does not execute the host tool.
  await runCase("engine onAmbiguous rerun skips malformed and non-object calls", async () => {
    for (const [id, rawArgs] of [
      ["eng-bad", "{bad"],
      ["eng-arr", "[1]"],
    ]) {
      const persistence = createMemoryPersistence();
      const events = makeJournal([
        {
          v: 8,
          type: "tool_intent",
          data: [{ id, name: "lookup", arguments_json: rawArgs, provider_result: null, provenance: "fx_local" }],
        },
      ]);
      await persistence.append({
        expected: null,
        idempotencyKey: `seed-${id}`,
        data: new TextEncoder().encode(JSON.stringify({ format: "libfx-journal-v1", events })),
      });
      const executed = [];
      const asked = [];
      const engine = await createFxEngine({
        backend: "native",
        nativeAddon: addonPath,
        apiKey: "resume-rerun-guards-key",
        model: MODEL,
        gatewayChatUrl: "http://127.0.0.1:9/chat",
        fetch: async (input, init) => {
          const method = String(init?.method ?? input?.method ?? "GET").toUpperCase();
          if (method === "GET") {
            return new Response(JSON.stringify({ object: "list", data: [{ id: MODEL, type: "language" }] }), {
              status: 200,
              headers: { "content-type": "application/json" },
            });
          }
          return new Response(sseText("engine-done"), {
            status: 200,
            headers: { "content-type": "text/event-stream" },
          });
        },
        tools: [
          {
            ...TOOLS[0],
            execute: async (input, ctx) => {
              executed.push({ id: ctx.executionId, input });
              return "should-not-run";
            },
          },
        ],
        persistence,
      });
      try {
        const turn = engine.resume({
          onAmbiguous: (call) => {
            asked.push(call.executionId);
            return "rerun";
          },
        });
        assert.ok(turn, `${id}: expected resumable turn`);
        try {
          for await (const _ of turn) {}
          await turn.result;
        } catch {
          // A non-object journal entry may be rejected when building the next request.
          if (rawArgs === "{bad") throw new Error(`${id}: expected malformed call resume to finish cleanly`);
        }
        assert.deepEqual(asked, [id]);
        assert.deepEqual(executed, [], `${id}: host tool must not run, got ${JSON.stringify(executed)}`);
      } finally {
        await engine.close();
      }
    }
  });

  // 4. `rerun` naming calls that already have a `tool_result` (success,
  //    failure, and failure matching UNFINISHED_TEXT) must NOT rerun them.
  await runCase("already-answered calls are not rerun", async () => {
    const events = makeJournal([
      {
        v: 8,
        type: "tool_intent",
        data: [
          { id: "c-done", name: "lookup", arguments_json: '{"q":"1"}', provider_result: null, provenance: "fx_local" },
          { id: "c-fail", name: "lookup", arguments_json: '{"q":"2"}', provider_result: null, provenance: "fx_local" },
          { id: "c-echo", name: "lookup", arguments_json: '{"q":"3"}', provider_result: null, provenance: "fx_local" },
          { id: "c-open", name: "lookup", arguments_json: '{"q":"4"}', provider_result: null, provenance: "fx_local" },
        ],
      },
      { v: 2, type: "tool_result", data: { id: "c-done", name: "lookup", status: "success", output: "cached-ok" } },
      { v: 2, type: "tool_result", data: { id: "c-fail", name: "lookup", status: "failure", output: "cached-err" } },
      { v: 2, type: "tool_result", data: { id: "c-echo", name: "lookup", status: "failure", output: UNFINISHED_TEXT } },
    ]);
    const fx = openCore(home, workspace, { replies: [sseText("kept")] });
    try {
      const opened = await openJournal(fx, events);
      assert.deepEqual(
        (opened.runningCalls ?? []).map((call) => call.id),
        ["c-open"],
      );
      const resumed = await fx.result("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [],
        _meta: { fx: { continueRecovery: true, rerun: ["c-done", "c-fail", "c-echo", "c-open"] } },
      });
      assert.equal(resumed.stopReason, "end_turn");
      assert.deepEqual(
        fx.toolCalls.map((call) => call.toolCallId),
        ["c-open"],
        `already-answered calls must not rerun, got: ${JSON.stringify(fx.toolCalls)}`,
      );
      const modelBody = fx.chatBodies.join("\n");
      assert.ok(modelBody.includes("cached-ok"), "recorded success result must survive");
      assert.ok(modelBody.includes("cached-err"), "recorded failure result must survive");
      assert.ok(modelBody.includes(UNFINISHED_TEXT), "recorded echoed failure result must survive");
    } finally {
      await fx.close();
    }
  });

  // 5. Live batch `[lookup("{bad"), hold({})]` stopped while `hold` is in
  //    flight: `lookup` records its rejection `tool_result` before `hold`
  //    starts, so reopening leaves `lookup` out of `runningCalls` and does not
  //    rerun it even if named explicitly.
  await runCase("live rejected call records tool_result before sibling runs", async () => {
    let capturedEvents;
    const first = openCore(home, workspace, {
      replies: [
        sseFrames([
          { type: "tool-call", toolCallId: "live-bad", toolName: "lookup", input: "{bad" },
          { type: "tool-call", toolCallId: "live-hold", toolName: "hold", input: {} },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
        sseText("never"),
      ],
      onToolCall(message) {
        if (message.params.name === "hold") return undefined; // keep in flight
        return { content: "unexpected", isError: false };
      },
    });
    try {
      await openJournal(first, null);
      first.startRequest("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [{ type: "text", text: "batch" }],
      });
      await first.waitFor("hold tool call", () => first.toolCalls.some((call) => call.toolCallId === "live-hold"));
      assert.deepEqual(
        first.toolCalls.map((call) => call.toolCallId),
        ["live-hold"],
        "malformed lookup must not execute live",
      );
      capturedEvents = [...first.journalEvents];
    } finally {
      await first.close();
    }

    const intentEvent = capturedEvents.find((event) => event.type === "tool_intent");
    assert.ok(intentEvent?.data?.some((call) => call.id === "live-bad"), "expected live-bad in tool_intent");
    assert.ok(intentEvent?.data?.some((call) => call.id === "live-hold"), "expected live-hold in tool_intent");
    const rejectedResult = capturedEvents.find(
      (event) => event.type === "tool_result" && event.data?.id === "live-bad",
    );
    assert.ok(
      rejectedResult,
      `expected tool_result for rejected live-bad in ${JSON.stringify(capturedEvents.map((e) => e.type))}`,
    );
    assert.equal(rejectedResult.data.status, "failure");

    const second = openCore(home, workspace, { replies: [sseText("recovered")] });
    try {
      const opened = await openJournal(second, capturedEvents);
      assert.deepEqual(
        (opened.runningCalls ?? []).map((call) => call.id),
        ["live-hold"],
        `live-bad must not remain in runningCalls: ${JSON.stringify(opened.runningCalls)}`,
      );
      const resumed = await second.result("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [],
        _meta: { fx: { continueRecovery: true, rerun: ["live-bad"] } },
      });
      assert.equal(resumed.stopReason, "end_turn");
      assert.deepEqual(second.toolCalls, [], "rejected live-bad must not rerun on resume");
    } finally {
      await second.close();
    }
  });

  // 6. Fixed-seed fuzz over malformed and non-object `arguments_json` strings.
  await runCase("fixed-seed fuzz over malformed and non-object arguments_json", async () => {
    const rand = makeRng(0x5eed1234);
    const malformedCalls = [];
    for (let i = 0; i < 40; i++) {
      let args = randomMalformedArgs(rand);
      while (!isMalformedOrNonObject(args)) args += ",";
      malformedCalls.push({
        id: `fuzz-m-${i}`,
        name: "lookup",
        arguments_json: args,
        provider_result: null,
        provenance: "fx_local",
      });
    }
    malformedCalls.push({
      id: "fuzz-m-ok",
      name: "lookup",
      arguments_json: '{"q":"ok"}',
      provider_result: null,
      provenance: "fx_local",
    });
    const fx = openCore(home, workspace, { replies: [sseText("fuzz-done")] });
    try {
      await openJournal(fx, makeJournal([{ v: 8, type: "tool_intent", data: malformedCalls }]));
      const resumed = await fx.result("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [],
        _meta: { fx: { continueRecovery: true, rerun: malformedCalls.map((call) => call.id) } },
      });
      assert.equal(resumed.stopReason, "end_turn");
      assert.deepEqual(
        fx.toolCalls.map((call) => ({ id: call.toolCallId, input: call.input })),
        [{ id: "fuzz-m-ok", input: { q: "ok" } }],
      );
    } finally {
      await fx.close();
    }

    const nonObjectCalls = [];
    for (let i = 0; i < 40; i++) {
      nonObjectCalls.push({
        id: `fuzz-n-${i}`,
        name: "lookup",
        arguments_json: randomNonObjectArgs(rand),
        provider_result: null,
        provenance: "fx_local",
      });
    }
    nonObjectCalls.push({
      id: "fuzz-n-ok",
      name: "lookup",
      arguments_json: '{"q":"ok2"}',
      provider_result: null,
      provenance: "fx_local",
    });
    const fx2 = openCore(home, workspace, { replies: [sseText("fuzz-done-2")] });
    try {
      await openJournal(fx2, makeJournal([{ v: 8, type: "tool_intent", data: nonObjectCalls }]));
      await fx2.request("session/prompt", {
        sessionId: SESSION_ID,
        prompt: [],
        _meta: { fx: { continueRecovery: true, rerun: nonObjectCalls.map((call) => call.id) } },
      });
      assert.deepEqual(
        fx2.toolCalls.map((call) => ({ id: call.toolCallId, input: call.input })),
        [{ id: "fuzz-n-ok", input: { q: "ok2" } }],
      );
    } finally {
      await fx2.close();
    }
  });
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}

if (failures.length > 0) {
  console.error(`${failures.length} case(s) failed`);
  process.exit(1);
}
console.log("native resume rerun guards passed (6 cases)");
