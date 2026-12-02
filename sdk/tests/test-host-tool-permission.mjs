#!/usr/bin/env node
// A host tool is a tool libfx runs, so libfx asks the host before each call.
// With no onPermission the SDK answers allow once and the tool runs. An
// onPermission that refuses keeps the tool from running.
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

// One turn: the model calls the host tool once, then answers. Returns what
// the host saw: how often the tool ran, the permission events in order, and
// the tool's end events.
async function runTurn(onPermission) {
  let modelRequests = 0;
  let toolCalls = 0;
  const permission = [];
  const ends = [];
  const fetch = async (url, init = {}) => {
    if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(catalog);
    modelRequests += 1;
    if (modelRequests === 1) {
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
  const agent = await createFxEngine({
    backend,
    nativeAddon: addon,
    ...(backend === "wasm" ? { wasm: await readFile(wasmPath) } : {}),
    apiKey: "permission-test-key",
    model: "sdk/tool-model",
    fetch,
    onEvent(event) {
      if (event.type === "permission.request" || event.type === "permission.resolve") permission.push(event);
    },
    tools: [{
      name: "lookup",
      description: "Look up a value by key.",
      inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
      async execute(input) {
        toolCalls += 1;
        return `value:${input.key}`;
      },
    }],
    ...(onPermission === undefined ? {} : { onPermission }),
  });
  try {
    const turn = agent.prompt("use lookup");
    for await (const event of turn) if (event.type === "tool_end") ends.push(event);
    assert.equal((await turn.result).stopReason, "end_turn");
    return { toolCalls, permission, ends, modelRequests };
  } finally {
    await agent.close();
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

console.log(`${backend} host tool permission passed`);
