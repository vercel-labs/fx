#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasmPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const encoded = new TextEncoder();
let fetchCalls = 0;
let requestedSessionId;
let requestedAuthorization;
let requestedModel;
const mockFetch = async (url, init) => {
  if (init.method === "GET") {
    return Response.json({ object: "list", data: [{ id: "sdk/core-model", type: "language" }] });
  }
  fetchCalls += 1;
  const headers = new Headers(init.headers);
  requestedSessionId = headers.get("x-session-id");
  requestedAuthorization = headers.get("authorization");
  requestedModel = headers.get("ai-language-model-id");
  const payload = JSON.parse(new TextDecoder().decode(init.body));
  assert.ok(Array.isArray(payload.prompt) || Array.isArray(payload.messages));
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoded.encode('data: {"type":"text-delta","delta":"hello"}\n\n'));
      controller.enqueue(encoded.encode('data: {"type":"text-delta","delta":" world"}\n\n'));
      controller.enqueue(encoded.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":3},"outputTokens":{"total":2}}}\n\n'));
      controller.enqueue(encoded.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

const wasmBytes = await readFile(wasmPath);
const agent = await createFxEngine({
  backend: "wasm",
  wasm: wasmBytes,
  fetch: mockFetch,
  apiKey: "sdk-test-key",
  model: "sdk/core-model",
});
assert.deepEqual(Object.keys(agent).sort(), ["checkpoint", "close", "followUp", "prompt", "resume", "sessionId"]);

const turn = agent.prompt([
  { type: "text", text: "say hello" },
  { type: "resource", resource: { uri: "memory://context", text: "embedded context" } },
]);
const chunks = [];
for await (const event of turn) {
  if (event.type === "text_delta") chunks.push(event.delta);
}
assert.equal(chunks.join(""), "hello world");
assert.deepEqual(await turn.result, {
  stopReason: "end_turn",
  usage: { inputTokens: 3, outputTokens: 2 },
});
assert.equal(fetchCalls, 1);
assert.ok(requestedSessionId);
assert.equal(requestedAuthorization, "Bearer sdk-test-key");
assert.equal(requestedModel, "sdk/core-model");
assert.ok((await agent.checkpoint()).length > 48);
assert.equal(await agent.close(), undefined);

const savedGlobalFetch = globalThis.fetch;
globalThis.fetch = async (input) => {
  throw new Error(`unexpected global fetch: ${String(input)}`);
};
try {
  const coreCatalog = {
    object: "list",
    data: [{ id: "sdk/core-model", type: "language", owned_by: "sdk" }],
  };
  const okSse = encoded.encode(
    'data: {"type":"text-delta","delta":"ok"}\n\n' +
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n' +
    "data: [DONE]\n\n",
  );
  for (const gatewayChatUrl of [
    "http://127.0.0.1:9999/chat#",
    "http://127.0.0.1:9999/chat?#",
    "https://ai-gateway.vercel.sh/v3/ai/language-model",
  ]) {
    await assert.rejects(
      createFxEngine({ backend: "wasm", wasm: wasmBytes, apiKey: "sdk-test-key", gatewayChatUrl }),
      TypeError,
    );
  }
  for (const [options, field] of [
    [{ apiKey: "sdk\0key" }, "apiKey"],
    [{ apiKey: "sdk-test-key", model: "sdk/\0model" }, "model"],
    [{ apiKey: "sdk-test-key", model: { id: "sdk/\0model" } }, "model.id"],
    [{ apiKey: "sdk-test-key", gatewayChatUrl: "http://127.0.0.1:9999/chat\0x" }, "gatewayChatUrl"],
  ]) {
    await assert.rejects(
      createFxEngine({ backend: "wasm", wasm: wasmBytes, ...options }),
      (error) => error instanceof TypeError && error.message.includes(field) && error.message.includes("NUL"),
      `expected NUL rejection for ${field} on wasm`,
    );
  }
  await assert.rejects(
    createFxEngine({
      backend: "wasm",
      wasm: wasmBytes,
      apiKey: "sdk-test-key",
      gatewayChatUrl: `http://127.0.0.1:9999/${" ".repeat(6000)}x`,
    }),
    RangeError,
  );
  for (const [inputUrl, expectedUrl] of [
    ["http://127.1:9999/chat", "http://127.0.0.1:9999/chat"],
    [" http://127.0.0.1:9999/chat ", "http://127.0.0.1:9999/chat"],
    ["http://[0:0:0:0:0:0:0:1]:9999/chat", "http://[::1]:9999/chat"],
    ["http://LOCALHOST:9999/chat", "http://localhost:9999/chat"],
    ["http://127.0.0.1:09999/chat", "http://127.0.0.1:9999/chat"],
  ]) {
    const seenUrls = [];
    const loopbackAgent = await createFxEngine({
      backend: "wasm",
      wasm: wasmBytes,
      apiKey: "sdk-test-key",
      model: "sdk/core-model",
      modelCatalog: coreCatalog,
      gatewayChatUrl: inputUrl,
      fetch: async (input, init = {}) => {
        const url = String(input);
        seenUrls.push(url);
        assert.ok(!url.startsWith("https://ai-gateway.vercel.sh"), `loopback URL ${JSON.stringify(inputUrl)} routed to ${url}`);
        if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(coreCatalog);
        return new Response(okSse.slice(), { status: 200, headers: { "content-type": "text/event-stream" } });
      },
    });
    try {
      for await (const _event of loopbackAgent.prompt("hi")) {}
    } finally {
      await loopbackAgent.close();
    }
    assert.ok(seenUrls.includes(expectedUrl), `wasm expected ${expectedUrl}, got ${JSON.stringify(seenUrls)}`);
  }
} finally {
  globalThis.fetch = savedGlobalFetch;
}
console.log("core SDK passed: minimal prompt, stream, usage, checkpoint, and close");
