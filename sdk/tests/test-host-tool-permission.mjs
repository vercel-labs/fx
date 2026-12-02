#!/usr/bin/env node
// A host tool is a tool libfx runs, so libfx asks the host before each call.
// With no onPermission the SDK answers allow once and the tool runs. An
// onPermission that refuses, throws, or is cancelled keeps the tool from running.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const backend = process.argv[2] || "native";
if (backend !== "native" && backend !== "wasm") {
  throw new Error("usage: test-host-tool-permission.mjs [native|wasm]");
}
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasmPath = resolve(scriptDir, "../../zig-out/bin/fx-core.wasm");

const catalog = { object: "list", data: [{ id: "sdk/tool-model", type: "language", tags: ["tool-use"] }] };
const sse = (...events) => new Response(
  [...events.map((event) => `data: ${JSON.stringify(event)}\n\n`), "data: [DONE]\n\n"].join(""),
  { headers: { "content-type": "text/event-stream" } },
);

// The model calls the lookup tool once, then answers. Each request is counted.
function scriptedModel() {
  const model = { requests: 0 };
  model.fetch = async (url, init = {}) => {
    if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(catalog);
    model.requests += 1;
    if (model.requests === 1) {
      return sse(
        { type: "tool-call", toolCallId: "call_p1", toolName: "lookup", input: { key: "alpha" } },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      );
    }
    return sse(
      { type: "text-delta", delta: "done" },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
    );
  };
  return model;
}

// Each test step gets a timeout, so a hang fails the test instead of stalling it.
async function withTimeout(promise, label) {
  let timer;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`${label} timed out`)), 5000);
      }),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

async function createAgent({ model, onPermission, onEvent, lookedUp }) {
  return createFxEngine({
    backend,
    nativeAddon: addon,
    ...(backend === "wasm" ? { wasm: await readFile(wasmPath) } : {}),
    apiKey: "permission-test-key",
    model: "sdk/tool-model",
    fetch: model.fetch,
    onEvent,
    tools: [{
      name: "lookup",
      description: "Look up a value by key.",
      inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
      async execute(input) {
        lookedUp.count += 1;
        return `value:${input.key}`;
      },
    }],
    ...(onPermission === undefined ? {} : { onPermission }),
  });
}

function permissionRecorder(permission) {
  return (event) => {
    if (event.type === "permission.request" || event.type === "permission.resolve") permission.push(event);
  };
}

// One turn to the end: what the host saw of the tool and of the permission questions.
async function runTurn(onPermission) {
  const model = scriptedModel();
  const permission = [];
  const ends = [];
  const lookedUp = { count: 0 };
  const agent = await createAgent({ model, onPermission, lookedUp, onEvent: permissionRecorder(permission) });
  try {
    const turn = agent.prompt("use lookup");
    for await (const event of turn) if (event.type === "tool_end") ends.push(event);
    assert.equal((await turn.result).stopReason, "end_turn");
    return { toolCalls: lookedUp.count, permission, ends, modelRequests: model.requests };
  } finally {
    await agent.close();
  }
}

// The app's onPermission waits until the turn is cancelled, and then answers
// with `lateAnswer`. A missing `lateAnswer` means the app never answers.
async function runCancelledTurn(lateAnswer) {
  const model = scriptedModel();
  const permission = [];
  const lookedUp = { count: 0 };
  const controller = new AbortController();
  let questionAsked;
  const asked = new Promise((resolveAsked) => { questionAsked = resolveAsked; });
  let releaseAnswer;
  const released = new Promise((resolveAnswer) => { releaseAnswer = resolveAnswer; });
  const agent = await createAgent({
    model,
    lookedUp,
    onPermission() {
      questionAsked();
      return released;
    },
    onEvent: permissionRecorder(permission),
  });
  try {
    const turn = agent.prompt("use lookup", { signal: controller.signal });
    const drain = (async () => { for await (const event of turn) void event; })();
    await withTimeout(asked, "permission question");
    controller.abort();
    if (lateAnswer !== undefined) releaseAnswer(lateAnswer);
    const [result] = await withTimeout(Promise.all([turn.result, drain]), "cancelled turn");
    assert.equal(result.stopReason, "cancelled");
    return { toolCalls: lookedUp.count, permission };
  } finally {
    await withTimeout(agent.close(), "close after a cancelled question");
  }
}

// No onPermission: the host is asked, the SDK allows once, and the tool runs.
const allowed = await runTurn(undefined);
assert.equal(allowed.toolCalls, 1, "the host tool ran after the SDK allowed it");
assert.deepEqual(allowed.permission.map((event) => event.type), ["permission.request", "permission.resolve"]);
assert.equal(allowed.permission[0].request.toolCall.toolCallId, "call_p1");
assert.equal(allowed.permission[1].optionId, "allow_once", "with no onPermission the SDK answers allow once");
assert.equal(allowed.ends.length, 1);
assert.equal(allowed.ends[0].isError, false, "the tool's result is not an error");

// An app's onPermission that refuses: the host is asked, refuses, and the tool does not run.
const refused = await runTurn(() => "reject_once");
assert.equal(refused.toolCalls, 0, "a refused host tool does not run");
assert.deepEqual(refused.permission.map((event) => event.type), ["permission.request", "permission.resolve"]);
assert.equal(refused.permission[1].optionId, "reject_once");

// An answer the question does not offer refuses the call. The turn still ends, and the tool does not run.
const unoffered = await runTurn(() => "allow-once");
assert.equal(unoffered.toolCalls, 0, "an answer the question does not offer does not run the tool");
assert.equal(unoffered.permission[1].optionId, null, "the SDK sends no option the question does not offer");

// An onPermission that throws refuses the call: the SDK answers no option, and the tool does not run.
const thrown = await runTurn(() => {
  throw new Error("the app refuses by throwing");
});
assert.equal(thrown.toolCalls, 0, "an onPermission that throws does not run the tool");
assert.equal(thrown.permission[1].optionId, null, "a thrown onPermission sends no option");
assert.equal(thrown.modelRequests, 2, "the turn went on to the model after the refusal");

// The app cancels the turn while the question is pending, and answers allow only after the cancel.
// The late answer must not run the tool, and the turn ends cancelled.
const lateAllowed = await runCancelledTurn("allow_once");
assert.equal(lateAllowed.toolCalls, 0, "a late allow after the cancel does not run the tool");
assert.deepEqual(lateAllowed.permission.map((event) => event.type), ["permission.request"]);

// The app never answers. Cancel still ends the turn, and close does not wait for the answer.
const neverAnswered = await runCancelledTurn(undefined);
assert.equal(neverAnswered.toolCalls, 0, "a cancelled question that never gets an answer does not run the tool");
assert.deepEqual(neverAnswered.permission.map((event) => event.type), ["permission.request"]);

console.log(`${backend} host tool permission passed`);
