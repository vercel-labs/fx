#!/usr/bin/env node
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-steer-limits.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm"
  ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"))
  : undefined;
const coreAnswered = Symbol.for("libfx.coreAnswered");

// The SDK keeps its own copy of the steer limits. This fails when the copy differs from the core's
// src/core/shared/steering_limits.zig, the one source both Zig queues take their limits from.
const steeringLimits = await readFile(resolve(scriptDir, "../../src/core/shared/steering_limits.zig"), "utf8");
const engineSource = await readFile(resolve(scriptDir, "../engine.js"), "utf8");
const zigLimit = (name) => {
  const match = new RegExp(`pub const ${name}: usize = (\\d+)(?: \\* (\\d+))?;`).exec(steeringLimits);
  assert.ok(match, `steering_limits.zig names ${name}`);
  return Number(match[1]) * (match[2] ? Number(match[2]) : 1);
};
const sdkLimit = (name) => {
  const match = new RegExp(`const ${name} = (\\d+)(?: \\* (\\d+))?;`).exec(engineSource);
  assert.ok(match, `engine.js names ${name}`);
  return Number(match[1]) * (match[2] ? Number(match[2]) : 1);
};
for (const [zigName, sdkName] of [
  ["max_message_bytes", "maxSteeringMessageBytes"],
  ["max_messages", "maxSteeringMessages"],
  ["max_queued_bytes", "maxSteeringQueueBytes"],
]) {
  assert.equal(sdkLimit(sdkName), zigLimit(zigName), `the SDK's ${sdkName} differs from steering_limits.zig ${zigName}`);
}

const deferred = () => {
  let resolve;
  const promise = new Promise((resolvePromise) => { resolve = resolvePromise; });
  return { promise, resolve };
};

const finish = (response) => {
  response.end([
    `data: ${JSON.stringify({ type: "text-delta", delta: "done" })}`,
    'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
    "data: [DONE]",
    "",
  ].join("\n\n"));
};

// The first model request waits until the test releases it, so every steer queues behind a running turn.
// The withdraw turn's first reply calls the host tool `hold`, which waits until the test releases it.
const firstReleased = deferred();
const holdStarted = deferred();
const holdReleased = deferred();
let holdCalled = false;
let modelRequests = 0;
const bodies = [];
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", async () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "steer-limits/model", type: "language" }] }));
      return;
    }
    modelRequests += 1;
    bodies.push(body);
    response.writeHead(200, { "content-type": "text/event-stream" });
    if (modelRequests === 1) await firstReleased.promise;
    if (body.includes("withdraw turn") && !holdCalled) {
      holdCalled = true;
      response.end([
        `data: ${JSON.stringify({ type: "tool-call", toolCallId: "hold-1", toolName: "hold", input: {} })}`,
        'data: {"type":"finish","finishReason":{"unified":"tool-calls","raw":"tool-calls"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}',
        "data: [DONE]",
        "",
      ].join("\n\n"));
      return;
    }
    finish(response);
  });
});
await new Promise((resolveListen) => server.listen(0, "127.0.0.1", resolveListen));
const { port } = server.address();

const agent = await createFxEngine({
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  fetch,
  apiKey: "steer-limits-key",
  gatewayChatUrl: `http://127.0.0.1:${port}/chat`,
  model: "steer-limits/model",
  tools: [{
    name: "hold",
    description: "Waits for the test",
    inputSchema: { type: "object", properties: {} },
    execute: async () => {
      holdStarted.resolve();
      await holdReleased.promise;
      return "held";
    },
  }],
});

try {
  // Sixty-five steers, all sent while the turn is starting. The core takes 64 and refuses the 65th.
  const turn = agent.prompt("hold the turn");
  const steers = [];
  for (let index = 0; index < 65; index++) {
    steers.push(turn.steer(`steer ${index}`).then(() => null, (error) => error));
  }
  const refused = await steers[64];
  assert.ok(refused instanceof Error, "the 65th steer was not refused");
  // On native the refusal is the core's own answer. On wasm the host's queue refuses it with the same
  // message, since the wasm core pulls steers from the host and cannot refuse them.
  assert.equal(refused.message, "Steering queue is full", `the 65th steer was refused with "${refused.message}"`);
  if (backend === "native") assert.equal(refused[coreAnswered], true, "the 65th steer was refused by the host, not the core");
  firstReleased.resolve();
  assert.equal((await turn.result).stopReason, "end_turn");
  await Promise.allSettled(steers);

  // A steer the host withdraws before the turn takes it is never shown to the model. A turn takes a
  // waiting steer into its next model request, so the steer and its withdraw go while the turn's host
  // tool runs, when a steer waits (src/protocol/spec/sh-fx.md "Steers"). The turn goes on only after
  // the withdraw is answered.
  const before = modelRequests;
  const withdrawn = agent.prompt("withdraw turn");
  await holdStarted.promise;
  const pending = withdrawn.steer("WITHDRAWN_STEER", "withdrawn-1").then(() => null, (error) => error);
  assert.equal(await withdrawn.withdraw("withdrawn-1"), "withdrawn");
  holdReleased.resolve();
  assert.equal((await withdrawn.result).stopReason, "end_turn");
  await pending;
  assert.ok(modelRequests > before, "the withdraw turn made no model request");
  for (const body of bodies.slice(before)) {
    assert.ok(!body.includes("WITHDRAWN_STEER"), "the model saw a steer the host withdrew");
  }
  console.log(`steer limits passed (${backend})`);
} finally {
  await agent.close();
  server.close();
}
