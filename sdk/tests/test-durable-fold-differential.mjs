#!/usr/bin/env node
// Differential check: sdk/durable.js foldSessionLog against the core's own
// resume answer (`_sh.fx/journal/open`), on durable logs that real agents
// wrote on memory(). For each log, the fields both sides read must agree:
// resumable, openTurnId, lastTurnId, and turns (the core counts the turn
// ends the log holds).
//
//   node sdk/tests/test-durable-fold-differential.mjs [native]
import { strict as assert } from "node:assert";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, createFxEngine, memory } from "../node.js";
import { foldSessionLog } from "../durable.js";

const backend = process.argv[2] || "native";
if (backend !== "native") throw new Error("usage: test-durable-fold-differential.mjs [native]");
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const durableInternals = Symbol.for("libfx.durableInternals");

const finish = (reason) => ({ type: "finish", finishReason: { unified: reason, raw: reason }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } });
const sse = (response, items) => {
  response.writeHead(200, { "content-type": "text/event-stream" });
  response.end([...items.map((item) => `data: ${JSON.stringify(item)}`), "data: [DONE]", ""].join("\n\n"));
};
const textOf = (message) => typeof message.content === "string"
  ? message.content
  : message.content.filter((part) => part.type === "text").map((part) => part.text).join("");

// The fake model. "hold" never answers; "fail" is a server error; "use X"
// calls the tool X once, then answers the tool's result with text.
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "fold/model", type: "language" }] }));
      return;
    }
    const prompt = JSON.parse(body).prompt;
    const users = prompt.filter((message) => message.role === "user");
    const last = users.length ? textOf(users.at(-1)) : "";
    const answered = prompt.some((message) => Array.isArray(message.content) && message.content.some((part) => part.type === "tool-result"));
    if (last.includes("hold")) return;
    if (last.includes("fail")) {
      response.writeHead(500, { "content-type": "text/plain" });
      response.end("model unavailable");
      return;
    }
    const call = /use (\w+)/.exec(last);
    if (call && !answered) {
      sse(response, [{ type: "tool-call", toolCallId: `call-${call[1]}`, toolName: call[1], input: { key: "k" } }, finish("tool-calls")]);
      return;
    }
    sse(response, [{ type: "text-delta", id: "answer", delta: `reply to ${last}` }, finish("stop")]);
  });
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const gatewayChatUrl = `http://127.0.0.1:${server.address().port}/chat`;

let hung = false;
const tools = [
  { name: "lookup", description: "Looks up a key", idempotent: true, inputSchema: { type: "object", properties: { key: { type: "string" } } }, execute: async ({ key }) => ({ key }) },
  // A call that never finishes, so the turn stays open with a running call.
  { name: "hang", description: "Never returns", idempotent: false, inputSchema: { type: "object", properties: { key: { type: "string" } } }, execute: () => { hung = true; return new Promise(() => {}); } },
];
const agentOptions = () => ({
  backend,
  nativeAddon: addon,
  fetch: globalThis.fetch,
  apiKey: "fold-key",
  gatewayChatUrl,
  model: "fold/model",
  tools,
  durability: memory(),
});

// The raw log as the durable layer holds it: `{ cursor, entry }` in order.
const logOf = (agent, sessionId) => agent[durableInternals].openLog(sessionId).then((log) => log.read());

// Opens the core on one log's journal records, as a worker does on resume,
// and returns the answer to `_sh.fx/journal/open`.
async function coreOpenAnswer(sessionId, entries) {
  const records = entries
    .filter(({ entry }) => entry.k === "record")
    .map(({ cursor, entry }) => ({ cursor, data: Buffer.from(entry.data, "base64") }));
  const store = {
    async load() { return { journal: records }; },
    async append() { throw new Error("the differential only opens a log"); },
  };
  const sent = new Set();
  let answer;
  const engine = await createFxEngine({
    backend,
    nativeAddon: addon,
    fetch: globalThis.fetch,
    apiKey: "fold-key",
    gatewayChatUrl,
    model: "fold/model",
    tools,
    persistence: store,
    sessionId,
    onEvent(event) {
      if (event.type === "acp.send" && event.message?.method === "_sh.fx/journal/open") sent.add(event.message.id);
      if (event.type === "acp.receive" && sent.has(event.message?.id) && event.message.result !== undefined) answer = event.message.result;
    },
  });
  await engine.close();
  assert.ok(answer, "the core answered _sh.fx/journal/open");
  return answer;
}

// The turn ends the log holds, which the core counts as its history.
const turnEnds = (entries) => entries
  .filter(({ entry }) => entry.k === "record")
  .flatMap(({ entry }) => entry.marks ?? [])
  .filter((mark) => mark.end === true).length;

// Polls the log until a scenario's state shows, and until the log stops moving.
async function settledLog(agent, sessionId, ready) {
  let last = "";
  for (let attempt = 0; attempt < 400; attempt++) {
    const entries = await logOf(agent, sessionId);
    const fold = foldSessionLog(entries);
    if (ready(entries, fold)) {
      const key = JSON.stringify(entries.map((item) => item.cursor));
      if (key === last) return entries;
      last = key;
    }
    await new Promise((done) => setTimeout(done, 25));
  }
  const entries = await logOf(agent, sessionId);
  const fold = foldSessionLog(entries);
  throw new Error(`the log never reached the state this scenario waits for: kinds=${JSON.stringify(entries.map(({ entry }) => entry.k))} openTurn=${JSON.stringify(fold.openTurn)} lastTurnId=${fold.lastTurnId} failed=${JSON.stringify([...fold.failed.values()])}`);
}

const logged = (turn) => { turn.result.catch((error) => console.error(`turn: ${error?.message ?? error}`)); return turn; };

// Waits until the log folds into an open turn, and returns that fold.
async function awaitOpen(agent, sessionId) {
  for (let attempt = 0; attempt < 400; attempt++) {
    const fold = foldSessionLog(await logOf(agent, sessionId));
    if (fold.openTurn !== null) return fold;
    await new Promise((done) => setTimeout(done, 25));
  }
  throw new Error("the turn never opened");
}

// A deadline cutting off the open turn's step writes a release that names the
// turn. Each release continues the chain at the log's head, as a worker's own
// writes do.
async function cutOff(agent, sessionId, times) {
  const log = await agent[durableInternals].openLog(sessionId);
  for (let index = 0; index < times; index++) {
    const fold = foldSessionLog(await log.read());
    await log.append({ k: "release", holder: "deadline", cutoff: fold.openTurn.id, a: fold.head });
  }
}

// What a scenario's prepare step means the fold must say: the cut-offs its
// releases name, and the steers sent into the open turn, in order. A steer is
// held once the turn took it, or waiting in `steers` until then.
const noExpectations = { cuts: 0, steers: [] };

const scenarios = [
  {
    name: "one completed turn",
    start: (session) => logged(session.prompt("hello")),
    ready: (_entries, fold) => fold.openTurn === null && fold.lastTurnId !== null,
  },
  {
    name: "two completed turns",
    start: (session) => { const first = logged(session.prompt("first")); void first.result.then(() => logged(session.prompt("second"))); return first; },
    ready: (_entries, fold) => fold.openTurn === null && fold.lastTurnId !== null && fold.consumed.size >= 2,
  },
  {
    name: "a completed turn with a tool call",
    start: (session) => logged(session.prompt("use lookup")),
    ready: (_entries, fold) => fold.openTurn === null && fold.lastTurnId !== null,
  },
  {
    // The engine keeps retrying a failing model request, so the turn stays open.
    name: "an open turn whose model request keeps failing",
    start: (session) => logged(session.prompt("fail")),
    ready: (_entries, fold) => fold.openTurn !== null,
  },
  {
    name: "an open turn",
    start: (session) => logged(session.prompt("hold")),
    ready: (_entries, fold) => fold.openTurn !== null,
  },
  {
    name: "an open turn with a queued prompt",
    start: (session) => { const open = logged(session.prompt("hold")); logged(session.prompt("after")); return open; },
    ready: (_entries, fold) => fold.openTurn !== null && fold.pending.length > 0,
  },
  {
    name: "an open turn with a running call",
    start: (session) => logged(session.prompt("use hang")),
    ready: (_entries, fold) => hung && fold.openTurn !== null,
  },
  {
    name: "an open turn cut off once",
    start: (session) => logged(session.prompt("hold")),
    prepare: async (agent, _session, sessionId) => {
      await awaitOpen(agent, sessionId);
      await cutOff(agent, sessionId, 1);
      return { cuts: 1, steers: [] };
    },
    ready: (_entries, fold) => fold.openTurn !== null,
  },
  {
    name: "an open turn cut off twice",
    start: (session) => logged(session.prompt("hold")),
    prepare: async (agent, _session, sessionId) => {
      await awaitOpen(agent, sessionId);
      await cutOff(agent, sessionId, 2);
      return { cuts: 2, steers: [] };
    },
    ready: (_entries, fold) => fold.openTurn !== null,
  },
  {
    name: "an open turn with two steers stored",
    start: (session) => logged(session.prompt("hold")),
    prepare: async (agent, session, sessionId) => {
      await awaitOpen(agent, sessionId);
      await session.steer("first steer", { messageId: "steer-1" });
      await session.steer("second steer", { messageId: "steer-2" });
      return { cuts: 0, steers: ["steer-1", "steer-2"] };
    },
    ready: (_entries, fold) => fold.openTurn !== null && fold.held.length + fold.steers.length === 2,
  },
  {
    name: "an open turn with a steer, then cut off once",
    start: (session) => logged(session.prompt("hold")),
    prepare: async (agent, session, sessionId) => {
      await awaitOpen(agent, sessionId);
      await session.steer("a steer before the cut", { messageId: "steer-3" });
      await cutOff(agent, sessionId, 1);
      return { cuts: 1, steers: ["steer-3"] };
    },
    ready: (_entries, fold) => fold.openTurn !== null && fold.held.length + fold.steers.length === 1,
  },
];

const results = [];
for (const scenario of scenarios) {
  hung = false;
  const agent = createFxAgent(agentOptions());
  const session = agent.session();
  const first = scenario.start(session);
  const { sessionId } = await first.accepted;
  const expect = scenario.prepare ? await scenario.prepare(agent, session, sessionId) : noExpectations;
  const entries = await settledLog(agent, sessionId, scenario.ready).catch((error) => { throw new Error(`${scenario.name}: ${error.message}`); });
  const fold = foldSessionLog(entries);
  const core = await coreOpenAnswer(sessionId, entries);
  const seen = {
    resumable: { core: core.resumable === true, fold: fold.openTurn !== null },
    openTurnId: { core: core.openTurnId ?? null, fold: fold.openTurn?.id ?? null },
    lastTurnId: { core: core.lastTurnId ?? null, fold: fold.lastTurnId ?? null },
    turns: { core: core.turns, log: turnEnds(entries) },
    runningCalls: { core: core.runningCalls?.length ?? 0 },
    cutoffs: { fold: fold.cutoffs, expected: expect.cuts },
    steers: { fold: [...fold.held, ...fold.steers].sort((a, b) => a.cursor - b.cursor).map((input) => input.messageId), expected: expect.steers },
  };
  results.push({ name: scenario.name, seen });
  assert.equal(seen.resumable.core, seen.resumable.fold, `${scenario.name}: resumable`);
  assert.equal(seen.openTurnId.core, seen.openTurnId.fold, `${scenario.name}: openTurnId`);
  assert.equal(seen.lastTurnId.core, seen.lastTurnId.fold, `${scenario.name}: lastTurnId`);
  assert.equal(seen.turns.core, seen.turns.log, `${scenario.name}: turns`);
  assert.equal(seen.cutoffs.fold, seen.cutoffs.expected, `${scenario.name}: cutoffs`);
  // DurableSteer.tla: AtMostOnce and NothingLost. Each steer is taken (held) or waiting, once; the order is the log's.
  assert.deepEqual(seen.steers.fold, seen.steers.expected, `${scenario.name}: steers`);
}

for (const result of results) console.log(JSON.stringify(result));
console.log(`durable fold differential passed (${results.length} logs)`);
process.exit(0);
