#!/usr/bin/env node
// Drives sdk/durable.js's retry path along the five states of RetryOutcome.tla,
// through the public send on a memory() World, and checks each answer the code
// gives against the model's answer for that state.
//
//   node tests/tla/drivers/drive-retry.mjs [native]
//
// Each case builds one state of the model with real calls, except `unsure`,
// whose log the driver writes itself: an `ended` entry for the id with no turn
// end on the UI stream. A retried prompt answers `follow` (attach, no new model
// request), `settled` (the earlier end, at once, with no model request),
// `unsure` (no end within the wait, so the result is `unknown`, with no model
// request), or `fresh` (the turn runs once).
import { strict as assert } from "node:assert";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, memory } from "../../../sdk/node.js";
import { foldSessionLog } from "../../../sdk/durable.js";

const backend = process.argv[2] || "native";
if (backend !== "native") throw new Error("usage: drive-retry.mjs [native]");
const here = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(here, "../../../zig-out/lib/libfx.node");
const durableInternals = Symbol.for("libfx.durableInternals");

const finish = (reason) => ({ type: "finish", finishReason: { unified: reason, raw: reason }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } });
const textOf = (message) => typeof message.content === "string"
  ? message.content
  : message.content.filter((part) => part.type === "text").map((part) => part.text).join("");

// A local fake model. "hold" waits until `releaseHold()` is called.
let releaseHold = null;
const holding = new Promise((done) => { releaseHold = done; });
let modelRequests = 0;
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", async () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "retry/model", type: "language" }] }));
      return;
    }
    modelRequests += 1;
    const prompt = JSON.parse(body).prompt;
    const users = prompt.filter((message) => message.role === "user");
    const last = users.length ? textOf(users.at(-1)) : "";
    if (last.includes("hold")) await holding;
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end([
      `data: ${JSON.stringify({ type: "text-delta", id: "answer", delta: `reply to ${last}` })}`,
      `data: ${JSON.stringify(finish("stop"))}`,
      "data: [DONE]",
      "",
    ].join("\n\n"));
  });
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const gatewayChatUrl = `http://127.0.0.1:${server.address().port}/chat`;

const agentOptions = () => ({
  backend,
  nativeAddon: addon,
  fetch: globalThis.fetch,
  apiKey: "retry-key",
  gatewayChatUrl,
  model: "retry/model",
  durability: memory(),
});

// Polls the raw log until the id's turn is the open one, which the fold reads.
async function untilOpen(agent, sessionId, messageId) {
  for (let attempt = 0; attempt < 500; attempt++) {
    const entries = await agent[durableInternals].openLog(sessionId).then((log) => log.read());
    if (foldSessionLog(entries).openTurn?.id === messageId) return;
    await new Promise((done) => setTimeout(done, 20));
  }
  throw new Error(`the turn ${messageId} never opened`);
}

// The model's answer for each state: how RetryOutcome.tla's Answer reads it.
const cases = [
  {
    name: "fresh: the log never took the id",
    state: { status: "none", ended: false, failed: false },
    answer: "fresh",
    async run(agent, session) {
      const first = await session.prompt("hello", { messageId: "fresh-1" }).result;
      assert.equal(first.stopReason, "end_turn");
      return { requests: modelRequests };
    },
  },
  {
    name: "follow: the id's turn is running",
    state: { status: "open", ended: false, failed: false },
    answer: "follow",
    async run(agent, session) {
      const before = modelRequests;
      const running = session.prompt("hold", { messageId: "follow-1" });
      const { sessionId } = await running.accepted;
      await untilOpen(agent, sessionId, "follow-1");
      const retried = session.prompt("hold", { messageId: "follow-1" }).result;
      releaseHold?.();
      const [first, second] = await Promise.all([running.result, retried]);
      assert.equal(first.stopReason, "end_turn");
      assert.equal(second.stopReason, "end_turn");
      return { requests: modelRequests - before, expectRequests: 1 };
    },
  },
  {
    name: "settled: the id's turn ended",
    state: { status: "consumed", ended: true, failed: false },
    answer: "settled",
    async run(agent, session) {
      const first = await session.prompt("hello again", { messageId: "settled-1" }).result;
      assert.equal(first.stopReason, "end_turn");
      const before = modelRequests;
      const again = await session.prompt("hello again", { messageId: "settled-1" }).result;
      assert.equal(again.stopReason, "end_turn");
      return { requests: modelRequests - before, expectRequests: 0 };
    },
  },
  {
    name: "settled: the id's turn failed",
    state: { status: "consumed", ended: false, failed: true },
    answer: "settled",
    async run(agent, session) {
      // The engine keeps retrying a failing model request, so the driver writes
      // the failure the durable layer writes for a turn that could not run.
      const warm = session.prompt("warm", { messageId: "warm-2" });
      const { sessionId } = await warm.accepted;
      await warm.result;
      const log = await agent[durableInternals].openLog(sessionId);
      await log.append({ k: "failed", messageId: "failed-1", error: { name: "Error", message: "the turn failed" } });
      const before = modelRequests;
      const again = await session.prompt("fail", { messageId: "failed-1" }).result;
      assert.equal(again.stopReason, "error");
      return { requests: modelRequests - before, expectRequests: 0 };
    },
  },
  {
    name: "unsure: the log says the turn ran, and nothing shows how it ended",
    state: { status: "consumed", ended: false, failed: false },
    answer: "unsure",
    async run(agent, session) {
      const warm = session.prompt("warm", { messageId: "warm-1" });
      const { sessionId } = await warm.accepted;
      await warm.result;
      const log = await agent[durableInternals].openLog(sessionId);
      await log.append({ k: "ended", messageId: "unsure-1" });
      const before = modelRequests;
      const retried = await session.prompt("unsure", { messageId: "unsure-1" }).result;
      assert.equal(retried.stopReason, "unknown");
      return { requests: modelRequests - before, expectRequests: 0 };
    },
  },
];

const results = [];
for (const item of cases) {
  const agent = createFxAgent(agentOptions());
  const session = agent.session();
  const outcome = await item.run(agent, session);
  results.push({ name: item.name, answer: item.answer, state: item.state, requests: outcome.requests });
  if (outcome.expectRequests !== undefined) {
    assert.equal(outcome.requests, outcome.expectRequests, `${item.name}: model requests`);
  }
  await agent.close();
}

for (const result of results) console.log(JSON.stringify(result));
console.log(`retry outcome driver passed (${results.length} states)`);
server.close();
process.exit(0);
