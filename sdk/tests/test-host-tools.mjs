#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const backend = process.argv[2] || "native";
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasmPath = resolve(scriptDir, "../../zig-out/bin/fx-core.wasm");
const encoded = new TextEncoder();
let modelRequests = 0;
let toolCalls = 0;
let countInput = null;
const sdkEvents = [];

const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "host/tool-model", type: "language", tags: ["tool-use"] }] }));
      return;
    }
    modelRequests += 1;
    const payload = JSON.parse(body);
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (modelRequests === 1) {
      const lookup = payload.tools?.find((tool) => tool.name === "lookup");
      assert.ok(lookup, `host tool was not advertised to the model: ${JSON.stringify(payload.tools)}`);
      assert.equal(lookup.inputSchema.properties.key.type, "string");
      // The model writes count's typed fields as JSON text.
      const countCall = {
        type: "tool-call",
        toolCallId: "call_2",
        toolName: "count",
        input: { limit: "40", exact: "true", tags: "[\"a\",\"b\"]", label: "40" },
      };
      response.end([
        'data: {"type":"tool-call","toolCallId":"call_1","toolName":"lookup","input":{"key":"alpha"}}',
        `data: ${JSON.stringify(countCall)}`,
        'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
        "data: [DONE]",
        "",
      ].join("\n\n"));
      return;
    }
    assert.equal(modelRequests, 2);
    assert.ok(body.includes("value:alpha"), `host tool result did not reach the next model step: ${body}`);
    assert.ok(body.includes("counted"), `second host tool result did not reach the next model step: ${body}`);
    response.end([
      'data: {"type":"text-delta","delta":"done"}',
      'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":2},"outputTokens":{"total":1}}}',
      "data: [DONE]",
      "",
    ].join("\n\n"));
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

let agent;
try {
  agent = await createFxEngine({
    backend,
    nativeAddon: addon,
    ...(backend === "wasm" ? { wasm: await readFile(wasmPath) } : {}),
    fetch,
    onEvent(event) { sdkEvents.push(event); },
    apiKey: "host-tool-key",
    gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
    model: "host/tool-model",
    tools: [{
      name: "lookup",
      description: "Look up a value by key.",
      inputSchema: {
        type: "object",
        properties: { key: { type: "string" } },
        required: ["key"],
        additionalProperties: false,
      },
      async execute(input, { signal }) {
        assert.equal(signal.aborted, false);
        toolCalls += 1;
        return `value:${input.key}`;
      },
    }, {
      name: "count",
      description: "Count tagged values.",
      inputSchema: {
        type: "object",
        properties: {
          limit: { type: "integer" },
          exact: { type: "boolean" },
          tags: { type: "array", items: { type: "string" } },
          label: { type: "string" },
        },
      },
      async execute(input) {
        toolCalls += 1;
        countInput = input;
        return "counted";
      },
    }],
  });
  const initialize = sdkEvents.find((event) => event.type === "acp.send" && event.message?.method === "initialize");
  assert.equal(initialize?.message.params.clientCapabilities._meta["sh.fx/hostTools"].tools[0].name, "lookup");
  const turn = agent.prompt("use lookup");
  let text = "";
  for await (const update of turn) {
    if (update.type === "text_delta") text += update.delta;
  }
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.equal(text.trim(), "done");
  assert.equal(toolCalls, 2);
  assert.equal(modelRequests, 2);
  // Values the model wrote as JSON text arrive as the types inputSchema
  // names; a string field keeps its text.
  assert.deepEqual(countInput, { limit: 40, exact: true, tags: ["a", "b"], label: "40" });
  assert.equal(await agent.close(), undefined);
  agent = null;
  console.log(`${backend} host tool integration passed`);
} finally {
  await agent?.close().catch(() => {});
  server.closeAllConnections();
  await new Promise((resolveClose) => server.close(resolveClose));
}

// Unregistered built-in file mutation names fail as tool errors and keep the engine alive.
let unregisteredRequests = 0;
const unregisteredServer = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "host/tool-model", type: "language", tags: ["tool-use"] }] }));
      return;
    }
    unregisteredRequests += 1;
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (unregisteredRequests === 1) {
      response.end([
        'data: {"type":"tool-call","toolCallId":"u_1","toolName":"write_file","input":{"path":"/tmp/unregistered.txt","content":"hi"}}',
        'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
        "data: [DONE]",
        "",
      ].join("\n\n"));
      return;
    }
    if (unregisteredRequests === 2) {
      assert.ok(body.includes("file mutation tool is not registered"), `write_file tool error did not reach the next model step: ${body}`);
      response.end([
        'data: {"type":"tool-call","toolCallId":"u_2","toolName":"edit_file","input":{"path":"/tmp/unregistered.txt"}}',
        'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":2},"outputTokens":{"total":1}}}',
        "data: [DONE]",
        "",
      ].join("\n\n"));
      return;
    }
    if (unregisteredRequests === 3) {
      assert.ok(body.includes("file mutation tool is not registered"), `edit_file tool error did not reach the next model step: ${body}`);
      response.end([
        'data: {"type":"text-delta","delta":"done"}',
        'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":3},"outputTokens":{"total":1}}}',
        "data: [DONE]",
        "",
      ].join("\n\n"));
      return;
    }
    assert.equal(unregisteredRequests, 4);
    response.end([
      'data: {"type":"text-delta","delta":"still up"}',
      'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":4},"outputTokens":{"total":1}}}',
      "data: [DONE]",
      "",
    ].join("\n\n"));
  });
});
await new Promise((resolveListen) => unregisteredServer.listen(0, "127.0.0.1", resolveListen));
const { port: unregisteredPort } = unregisteredServer.address();

let unregisteredAgent;
try {
  unregisteredAgent = await createFxEngine({
    backend,
    nativeAddon: addon,
    ...(backend === "wasm" ? { wasm: await readFile(wasmPath) } : {}),
    fetch,
    apiKey: "host-tool-key",
    gatewayChatUrl: `http://127.0.0.1:${unregisteredPort}/chat`,
    model: "host/tool-model",
    tools: [{
      name: "lookup",
      description: "Look up a value by key.",
      inputSchema: {
        type: "object",
        properties: { key: { type: "string" } },
        required: ["key"],
        additionalProperties: false,
      },
      async execute(input) {
        return `value:${input.key}`;
      },
    }],
  });
  const firstTurn = unregisteredAgent.prompt("call unregistered file tools");
  const firstUpdates = [];
  let firstText = "";
  for await (const update of firstTurn) {
    firstUpdates.push(update);
    if (update.type === "text_delta") firstText += update.delta;
  }
  assert.equal((await firstTurn.result).stopReason, "end_turn");
  assert.equal(firstText.trim(), "done");
  const writeEnd = firstUpdates.find((event) => event.type === "tool_end" && event.name === "write_file");
  const editEnd = firstUpdates.find((event) => event.type === "tool_end" && event.name === "edit_file");
  assert.equal(writeEnd?.isError, true);
  assert.equal(writeEnd?.content, "file mutation tool is not registered");
  assert.equal(editEnd?.isError, true);
  assert.equal(editEnd?.content, "file mutation tool is not registered");
  assert.equal(unregisteredRequests, 3);

  const secondTurn = unregisteredAgent.prompt("follow up");
  let secondText = "";
  for await (const update of secondTurn) {
    if (update.type === "text_delta") secondText += update.delta;
  }
  assert.equal((await secondTurn.result).stopReason, "end_turn");
  assert.equal(secondText.trim(), "still up");
  assert.equal(unregisteredRequests, 4);
  assert.equal(await unregisteredAgent.close(), undefined);
  unregisteredAgent = null;
  console.log(`${backend} unregistered file mutation error test passed`);
} finally {
  await unregisteredAgent?.close().catch(() => {});
  unregisteredServer.closeAllConnections();
  await new Promise((resolveClose) => unregisteredServer.close(resolveClose));
}
