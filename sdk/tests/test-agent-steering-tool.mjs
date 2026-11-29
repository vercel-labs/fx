#!/usr/bin/env node
// A steer sent while a tool runs joins that turn on local() durability, as on
// memory(), even when the tool returns right after steer() resolves.
//
//   node --experimental-wasm-jspi sdk/tests/test-agent-steering-tool.mjs [native|wasm]
import { strict as assert } from "node:assert";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, supportsJspi } from "../node.js";
import { local } from "../durable/local.mjs";
import { testHooks } from "./hooks-fixture.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-steering-tool.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm" ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) : undefined;
const steerText = "Keep it short.";
const usage = { inputTokens: { total: 1, noCache: 1, cacheRead: 0, cacheWrite: 0 }, outputTokens: { total: 1, text: 1, reasoning: 0 } };

const sse = (parts) => new Response(new ReadableStream({
  start(controller) {
    for (const part of parts) controller.enqueue(new TextEncoder().encode(`data: ${JSON.stringify(part)}\n\n`));
    controller.close();
  },
}), { headers: { "content-type": "text/event-stream" } });
const toolCall = sse([
  { type: "stream-start", warnings: [] },
  { type: "tool-call", toolCallId: "call_wait", toolName: "wait", input: "{}" },
  { type: "finish", finishReason: { unified: "tool-calls", raw: "tool_use" }, usage },
]);
const replyWith = (text) => sse([
  { type: "stream-start", warnings: [] },
  { type: "text-start", id: "t" },
  { type: "text-delta", id: "t", delta: text },
  { type: "text-end", id: "t" },
  { type: "finish", finishReason: { unified: "stop", raw: "end_turn" }, usage },
]);

// Fake gateway: the first model request calls the tool; the next one answers,
// and says whether the steer was in its request.
const requests = [];
const fetchModel = async (input, init) => {
  // The WebAssembly host passes a Request, the native one a URL and init.
  const request = input instanceof Request ? input : new Request(input, init);
  if (!request.url.endsWith("/ai/language-model")) return new Response(JSON.stringify({ data: [] }));
  const body = JSON.parse(await request.text());
  const steered = JSON.stringify(body).includes(steerText);
  requests.push(steered ? "steered" : "plain");
  if (requests.length === 1) return toolCall;
  return replyWith(steered ? "saw the steer" : "no steer");
};

// The tool returns the moment the test releases it, which the test does right
// after steer() resolves.
let toolStarted;
const started = new Promise((resolveStarted) => { toolStarted = resolveStarted; });
let releaseTool;
const released = new Promise((resolveReleased) => { releaseTool = resolveReleased; });

const dir = await mkdtemp(join(tmpdir(), "libfx-steer-tool-"));
let agent;
try {
  agent = createFxAgent({
    ...(testHooks ? { hooks: testHooks } : {}),
    backend,
    nativeAddon: addon,
    ...(wasm ? { wasm } : {}),
    apiKey: "steering-key",
    model: "steering/model",
    fetch: fetchModel,
    durability: local({ dir }),
    tools: [{
      name: "wait",
      description: "Waits until the test releases it.",
      idempotent: true,
      inputSchema: { type: "object", properties: {} },
      execute: async () => {
        toolStarted();
        await released;
        return "waited";
      },
    }],
  });
  const session = agent.session();
  const turn = session.prompt("work");
  const events = [];
  let answer = "";
  const reading = (async () => {
    for await (const event of turn) {
      events.push(event);
      if (event.type === "text_delta") answer += event.delta;
    }
  })();
  await started;
  await session.steer(steerText);
  releaseTool();
  await reading;
  assert.equal((await turn.result).stopReason, "end_turn");
  assert.deepEqual(requests, ["plain", "steered"], "the steer missed the request after the tool");
  assert.equal(answer, "saw the steer");
  assert.ok(events.some((event) => event.type === "user_message" && event.text === steerText), "the turn did not show the steer");
  console.log(`${backend} steer during a tool joins the turn on local()`);
} finally {
  await agent?.close().catch(() => {});
  await rm(dir, { recursive: true, force: true });
}
