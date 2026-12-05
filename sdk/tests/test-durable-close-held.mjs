#!/usr/bin/env node
// A durable agent's close() ends while a turn it runs is held. The close waits
// for the turns up to the hand-off budget (defaultHandOffMs), then cuts them
// off as handOff() does, and a later open resumes a cut turn. A turn that ends
// within the budget, or a hand-off within it, closes without a cut.
//
//   node --experimental-wasm-jspi sdk/tests/test-durable-close-held.mjs [native|wasm] [memory|local]
import { strict as assert } from "node:assert";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, memory, supportsJspi } from "../node.js";
import { defaultHandOffMs } from "../durable.js";

const backend = process.argv[2] || "native";
const durabilityKind = process.argv[3] || "memory";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-durable-close-held.mjs [native|wasm] [memory|local]");
if (!new Set(["memory", "local"]).has(durabilityKind)) throw new Error("usage: test-durable-close-held.mjs [native|wasm] [memory|local]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm" ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) : undefined;
const { local } = durabilityKind === "local" ? await import("../durable/local.mjs") : {};
const dir = durabilityKind === "local" ? await mkdtemp(join(tmpdir(), "close-held-")) : null;
// A close that outlives this limit has hung.
const closeLimitMs = 10_000;

// The fake model. While `modelGate` is set, each request waits until the gate
// opens; without a gate, a request is answered at once.
let modelGate = null;
let requests = 0;
const newGate = () => {
  const gate = {};
  gate.promise = new Promise((open) => { gate.open = open; });
  return gate;
};
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", async () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "close/model", type: "language" }] }));
      return;
    }
    requests += 1;
    if (modelGate) await modelGate.promise;
    const finish = { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } };
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end([
      `data: ${JSON.stringify({ type: "text-delta", id: "answer", delta: "answer" })}`,
      `data: ${JSON.stringify(finish)}`,
      "data: [DONE]",
      "",
    ].join("\n\n"));
  });
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const gatewayChatUrl = `http://127.0.0.1:${server.address().port}/chat`;

// One durability per case, shared by the agents that case opens, so a second
// agent reads the first one's log.
const durabilityFor = (name) => (durabilityKind === "local" ? local({ dir: join(dir, name) }) : memory());
const agentOptions = (durability) => ({
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  fetch: globalThis.fetch,
  apiKey: "close-key",
  gatewayChatUrl,
  model: "close/model",
  durability,
});

// Resolves once the model has received a request after `before`.
async function untilRequest(before) {
  for (let attempt = 0; attempt < 500 && requests === before; attempt++) {
    await new Promise((done) => setTimeout(done, 10));
  }
  assert.ok(requests > before, "the model received the request");
}

// Closes the agent, and fails if the close does not return in time. Returns how long it took.
async function closeWithin(agent, label) {
  const started = Date.now();
  let timer;
  const outcome = await Promise.race([
    agent.close().then(() => "closed"),
    new Promise((done) => { timer = setTimeout(() => done("hung"), closeLimitMs); }),
  ]);
  clearTimeout(timer);
  assert.equal(outcome, "closed", `${label}: close() did not return within ${closeLimitMs} ms`);
  return Date.now() - started;
}

// The turn's own end, or a timeout that says it never ended.
async function settled(turn) {
  let timer;
  const outcome = await Promise.race([
    turn.result.then((result) => result, (error) => ({ error })),
    new Promise((done) => { timer = setTimeout(() => done("pending"), closeLimitMs); }),
  ]);
  clearTimeout(timer);
  assert.notEqual(outcome, "pending", "the turn ended");
  return outcome;
}

// A held prompt: its model request waits on the gate the caller opens.
async function holdPrompt(agent, session, text = "hold") {
  modelGate = newGate();
  const before = requests;
  const turn = session.prompt(text);
  const { sessionId } = await turn.accepted;
  await untilRequest(before);
  return { turn, sessionId };
}

const cases = [
  {
    name: "a held turn is cut off by close after the budget",
    async run(durability) {
      const agent = createFxAgent(agentOptions(durability));
      const session = agent.session();
      const { turn } = await holdPrompt(agent, session);
      const elapsed = await closeWithin(agent, "a held turn");
      assert.ok(elapsed >= defaultHandOffMs - 50, `close waited the budget (${elapsed} ms)`);
      assert.equal((await settled(turn)).stopReason, "cancelled", "close cancelled the turn");
      modelGate = null;
    },
  },
  {
    name: "a held turn with a steer waiting is cut off by close",
    async run(durability) {
      const agent = createFxAgent(agentOptions(durability));
      const session = agent.session();
      const { turn } = await holdPrompt(agent, session);
      void session.steer("more context").catch(() => {});
      await closeWithin(agent, "a held turn with a steer");
      assert.equal((await settled(turn)).stopReason, "cancelled", "close cancelled the turn");
      modelGate = null;
    },
  },
  {
    name: "a turn that ends within the budget closes without a cut",
    async run(durability) {
      const agent = createFxAgent(agentOptions(durability));
      const session = agent.session();
      const { turn } = await holdPrompt(agent, session);
      const gate = modelGate;
      // The model answers once close has started, so the turn ends inside the budget.
      const closing = closeWithin(agent, "a turn that ends");
      gate.open();
      await closing;
      const result = await settled(turn);
      assert.equal(result.stopReason, "end_turn", "the turn ended by itself, not cut off");
      modelGate = null;
    },
  },
  {
    name: "a hand-off within the budget closes without a cut",
    async run(durability) {
      const agent = createFxAgent(agentOptions(durability));
      const session = agent.session();
      const { turn } = await holdPrompt(agent, session);
      await agent.handOff({ within: defaultHandOffMs / 2 });
      await closeWithin(agent, "a hand-off");
      await settled(turn);
      modelGate = null;
    },
  },
  {
    name: "a turn cut off by close resumes on a later open",
    async run(durability) {
      const first = createFxAgent(agentOptions(durability));
      const session = first.session();
      const { turn, sessionId } = await holdPrompt(first, session, "hold resume");
      await closeWithin(first, "the first agent");
      await settled(turn);
      // The model answers from now on, so the later open's resume completes.
      modelGate = null;
      const before = requests;
      const second = createFxAgent(agentOptions(durability));
      const resumed = second.session(sessionId).resume();
      assert.ok(resumed, "the cut turn is in the log and resumes");
      const result = await settled(resumed);
      assert.equal(result.stopReason, "end_turn", "the resumed turn ends");
      assert.ok(requests > before, "the resumed turn asked the model");
      await closeWithin(second, "the second agent");
    },
  },
  {
    name: "a turn another process takes and ends within the budget keeps that outcome after close",
    async run(durability) {
      const first = createFxAgent(agentOptions(durability));
      const session = first.session();
      const { turn, sessionId } = await holdPrompt(first, session, "hand off to another process");
      await first.handOff({ within: 0 });
      const second = createFxAgent(agentOptions(durability));
      const secondGate = newGate();
      modelGate = secondGate;
      const before = requests;
      const resumed = second.session(sessionId).resume();
      assert.ok(resumed, "the handed-off turn is in the log and resumes");
      // The second process has taken the turn once its model request arrives. Close starts
      // only then, so the budget covers the rest of that turn and not how fast the
      // second process starts.
      await untilRequest(before);
      const closing = closeWithin(first, "the first agent");
      modelGate = null;
      secondGate.open();
      assert.equal((await settled(resumed)).stopReason, "end_turn", "the other process ended the turn");
      await closing;
      assert.equal((await settled(turn)).stopReason, "end_turn", "the first view shows the other process's outcome");
      await closeWithin(second, "the second agent");
    },
  },
  {
    // close() in sdk/durable.js: "The turns this process has open get `defaultHandOffMs` to
    // end, here or in another process; then the ones still pending are cut off as handOff()
    // cuts them". DurableClose.tla CutAtBudget is that step.
    name: "a turn another process still runs when close's budget passes is cut off in the closing process",
    async run(durability) {
      const first = createFxAgent(agentOptions(durability));
      const session = first.session();
      const { turn, sessionId } = await holdPrompt(first, session, "hand off to a slow process");
      await first.handOff({ within: 0 });
      const secondGate = newGate();
      modelGate = secondGate;
      const closing = closeWithin(first, "the first agent");
      const second = createFxAgent(agentOptions(durability));
      const before = requests;
      const resumed = second.session(sessionId).resume();
      assert.ok(resumed, "the handed-off turn is in the log and resumes");
      await untilRequest(before);
      // The second process holds the turn past the budget: its model answers only after close returns.
      const elapsed = await closing;
      assert.ok(elapsed >= defaultHandOffMs - 50, `close waited the budget (${elapsed} ms)`);
      modelGate = null;
      secondGate.open();
      assert.equal((await settled(resumed)).stopReason, "end_turn", "the other process ended the turn");
      assert.equal((await settled(turn)).stopReason, "cancelled", "close cut off the first view of a turn still pending at the budget");
      await closeWithin(second, "the second agent");
    },
  },
];

const results = [];
for (const item of cases) {
  const durability = durabilityFor(item.name.replace(/\W+/g, "-"));
  await item.run(durability);
  results.push(item.name);
  console.log(JSON.stringify({ backend, durability: durabilityKind, name: item.name, outcome: "passed" }));
}

server.closeAllConnections?.();
server.close();
if (dir) await rm(dir, { recursive: true, force: true });
console.log(`durable close with a held turn passed (${backend}, ${durabilityKind}, ${results.length} cases)`);
process.exit(0);
