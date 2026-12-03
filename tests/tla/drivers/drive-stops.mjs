#!/usr/bin/env node
// Drives sdk/durable.js's stop limits along DurableStops.tla: a real open turn
// on a memory() World, with the `stopped` entries the driver writes itself,
// checks `halted` and `stuck` from foldSessionLog at each count against the
// model's values.
//
//   node tests/tla/drivers/drive-stops.mjs [native]
import { strict as assert } from "node:assert";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, memory } from "../../../sdk/node.js";
import { foldSessionLog } from "../../../sdk/durable.js";

const backend = process.argv[2] || "native";
if (backend !== "native") throw new Error("usage: drive-stops.mjs [native]");
const here = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(here, "../../../zig-out/lib/libfx.node");
const durableInternals = Symbol.for("libfx.durableInternals");

// The limits DurableStops.tla is checked with (CONSTANTS in DurableStops.cfg).
const HarnessStops = 3;
const CancelStops = 2;
const HaltLimit = HarnessStops + CancelStops;
const MaxStops = 6;
// The model's answer for an open turn with `stops` stops.
const modelHalted = (open, stops) => open && stops >= HaltLimit;
const modelStuck = (open, stops) => open && stops >= HarnessStops && stops < HaltLimit;

// A model turn that is held until the driver releases its gate, so the driver
// chooses when the turn ends. A prompt with `hold:<name>` waits on gate <name>.
const gates = new Map();
function gateFor(name) {
  if (!gates.has(name)) {
    const gate = {};
    gate.opened = new Promise((resolveOpen) => { gate.release = resolveOpen; });
    gates.set(name, gate);
  }
  return gates.get(name);
}

const finish = (reason) => ({ type: "finish", finishReason: { unified: reason, raw: reason }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } });
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", async () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "stops/model", type: "language" }] }));
      return;
    }
    const prompt = JSON.parse(body).prompt;
    const users = prompt.filter((message) => message.role === "user");
    const last = users.length ? (typeof users.at(-1).content === "string" ? users.at(-1).content : users.at(-1).content.filter((part) => part.type === "text").map((part) => part.text).join("")) : "";
    const hold = /hold:(\S+)/.exec(last);
    if (hold) await gateFor(hold[1]).opened;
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

const agent = createFxAgent({
  backend,
  nativeAddon: addon,
  fetch: globalThis.fetch,
  apiKey: "stops-key",
  gatewayChatUrl,
  model: "stops/model",
  durability: memory(),
});

const logOf = (sessionId) => agent[durableInternals].openLog(sessionId).then((log) => log.read().then((entries) => ({ log, entries })));

// Polls the raw log until the fold's open turn is `messageId`, or until it is closed.
async function untilFold(sessionId, check) {
  for (let attempt = 0; attempt < 500; attempt++) {
    const { entries } = await logOf(sessionId);
    const fold = foldSessionLog(entries);
    if (check(fold)) return fold;
    await new Promise((done) => setTimeout(done, 20));
  }
  throw new Error("the log never reached the state this step waits for");
}

const states = [];
const session = agent.session();
const first = session.prompt("hold:one", { messageId: "stops-1" });
const { sessionId } = await first.accepted;
first.result.catch((error) => console.error(`turn: ${error?.message ?? error}`));
await untilFold(sessionId, (fold) => fold.openTurn?.id === "stops-1");

// The engine stops under the open turn one stop at a time, as the log records each.
for (let stops = 0; stops <= MaxStops; stops++) {
  if (stops > 0) {
    const { log } = await logOf(sessionId);
    await log.append({ k: "stopped", messageId: "stops-1" });
  }
  const { entries } = await logOf(sessionId);
  const fold = foldSessionLog(entries);
  assert.equal(fold.openTurn?.id, "stops-1", `stops ${stops}: the turn is open`);
  assert.equal(fold.stops.get("stops-1") ?? 0, stops, `stops ${stops}: the log holds that many stops`);
  assert.equal(fold.halted, modelHalted(true, stops), `stops ${stops}: halted`);
  assert.equal(fold.stuck, modelStuck(true, stops), `stops ${stops}: stuck`);
  states.push({ turn: "stops-1", stops, halted: fold.halted, stuck: fold.stuck });
}

// The turn ends. A new turn starts at zero stops, so the old turn's count does not carry.
gateFor("one").release();
await first.result;
await untilFold(sessionId, (fold) => fold.openTurn === null && fold.lastTurnId === "stops-1");
const second = session.prompt("hold:two", { messageId: "stops-2" });
await second.accepted;
const fresh = await untilFold(sessionId, (fold) => fold.openTurn?.id === "stops-2");
assert.equal(fresh.stops.get("stops-2") ?? 0, 0, "the new turn has no stops");
assert.equal(fresh.halted, modelHalted(true, 0), "the new turn is not halted");
assert.equal(fresh.stuck, modelStuck(true, 0), "the new turn is not stuck");
states.push({ turn: "stops-2", stops: 0, halted: fresh.halted, stuck: fresh.stuck });
gateFor("two").release();
await second.result;

for (const state of states) console.log(JSON.stringify(state));
console.log(`stop limits driver passed (${states.length} states)`);
await agent.close();
server.close();
process.exit(0);
