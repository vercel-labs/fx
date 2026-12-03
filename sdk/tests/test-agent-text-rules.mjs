#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-text-rules.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));

// The SDK answers a resumed turn's unfinished calls with its own copy of the core's text. This pins the copy to the core.
const sdkUnfinishedText = /const unfinishedToolOutput = "([^"]*)";/.exec(
  await readFile(resolve(scriptDir, "../engine.js"), "utf8"),
)?.[1];
const coreUnfinishedText = /pub const unfinished_call_output = "([^"]*)";/.exec(
  await readFile(resolve(scriptDir, "../../src/libfx/continuation/continuation.zig"), "utf8"),
)?.[1];
assert.ok(sdkUnfinishedText && coreUnfinishedText, "both unfinished-tool texts are found");
assert.equal(sdkUnfinishedText, coreUnfinishedText, "the SDK's unfinished-tool text drifted from the core's");

const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm"
  ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"))
  : undefined;

const modelText = "[context] the model's own words";
let modelRequests = 0;

const finish = (response, text) => {
  response.end([
    `data: ${JSON.stringify({ type: "text-delta", delta: text })}`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
    "data: [DONE]",
    "",
  ].join("\n\n"));
};

const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "text-rules/model", type: "language" }] }));
      return;
    }
    modelRequests += 1;
    response.writeHead(200, { "content-type": "text/event-stream" });
    finish(response, modelRequests === 1 ? modelText : "unexpected");
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

const options = {
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  fetch,
  apiKey: "text-rules-key",
  gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
  model: "text-rules/model",
};

let agent;
try {
  agent = await createFxEngine(options);

  // A model reply that starts with the text the core uses for its own context notices reaches the host.
  const reply = agent.prompt("say it");
  const texts = [];
  for await (const event of reply) if (event.type === "text_delta") texts.push(event.delta);
  assert.equal((await reply.result).stopReason, "end_turn");
  assert.deepEqual(texts, [modelText], "a model reply that starts with [context] was hidden from the host");

  // A turn cancelled before its prompt is sent ends cancelled, with no error for the host.
  const cancelled = agent.prompt("cancel first");
  cancelled.cancel();
  assert.equal((await cancelled.result).stopReason, "cancelled");

  // An error from the host whose message is "Cancelled" is reported as an error when the turn was not cancelled.
  class CancelledBlob extends Blob {
    async arrayBuffer() { throw new Error("Cancelled"); }
  }
  const failedRead = agent.prompt([{ type: "image", data: new CancelledBlob(["bytes"], { type: "image/png" }) }]);
  await assert.rejects(failedRead.result, (error) => error.message === "Cancelled");
  console.log(`agent text rules passed (${backend})`);
} finally {
  await agent?.close();
  server.close();
}
