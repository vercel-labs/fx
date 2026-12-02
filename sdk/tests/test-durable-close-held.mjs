#!/usr/bin/env node
// A durable agent must close while a turn it runs is held: an app that is done
// with an agent calls `await agent.close()`, and that call must return. Each
// case holds a model request, then closes within a time limit.
//
//   node --experimental-wasm-jspi sdk/tests/test-durable-close-held.mjs [native|wasm]
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, memory, supportsJspi } from "../node.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-durable-close-held.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const wasm = backend === "wasm" ? await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) : undefined;
const closeLimitMs = 10_000;

// A model that holds every request it gets: the turn never ends on its own.
let holding = 0;
const server = createServer((request, response) => {
  let body = "";
  request.setEncoding("utf8");
  request.on("data", (chunk) => { body += chunk; });
  request.on("end", () => {
    if (request.method === "GET") {
      response.writeHead(200, { "content-type": "application/json" });
      response.end(JSON.stringify({ object: "list", data: [{ id: "close/model", type: "language" }] }));
      return;
    }
    holding += 1;
  });
});
await new Promise((ready) => server.listen(0, "127.0.0.1", ready));
const gatewayChatUrl = `http://127.0.0.1:${server.address().port}/chat`;

const agentOptions = () => ({
  backend,
  nativeAddon: addon,
  ...(wasm ? { wasm } : {}),
  fetch: globalThis.fetch,
  apiKey: "close-key",
  gatewayChatUrl,
  model: "close/model",
  durability: memory(),
});

// Resolves once the model has received a request after `before`, so the turn is held.
async function untilHolding(before) {
  for (let attempt = 0; attempt < 500 && holding === before; attempt++) {
    await new Promise((done) => setTimeout(done, 10));
  }
  assert.ok(holding > before, "the model received the held request");
}

const cases = [
  {
    name: "a held turn",
    async run(agent) {
      const before = holding;
      const session = agent.session();
      const turn = session.prompt("hold");
      void turn.result.catch(() => {});
      await turn.accepted;
      await untilHolding(before);
    },
  },
  {
    name: "a held turn with a steer waiting",
    async run(agent) {
      const before = holding;
      const session = agent.session();
      const turn = session.prompt("hold");
      void turn.result.catch(() => {});
      await turn.accepted;
      await untilHolding(before);
      void session.steer("more context").catch(() => {});
    },
  },
  {
    name: "a held turn handed off within 500 ms",
    async run(agent) {
      const before = holding;
      const session = agent.session();
      const turn = session.prompt("hold");
      void turn.result.catch(() => {});
      await turn.accepted;
      await untilHolding(before);
      await agent.handOff({ within: 500 });
    },
  },
];

const results = [];
for (const item of cases) {
  const agent = createFxAgent(agentOptions());
  await item.run(agent);
  let timer;
  const outcome = await Promise.race([
    agent.close().then(() => "closed"),
    new Promise((done) => { timer = setTimeout(() => done("hung"), closeLimitMs); }),
  ]);
  clearTimeout(timer);
  results.push({ backend, name: item.name, outcome });
  console.log(JSON.stringify({ backend, name: item.name, outcome }));
}

server.closeAllConnections?.();
server.close();
const hung = results.filter((result) => result.outcome !== "closed");
if (hung.length > 0) {
  console.error(`close() did not return within ${closeLimitMs} ms for: ${hung.map((result) => result.name).join(", ")}`);
  process.exit(1);
}
console.log(`durable close with a held turn passed (${backend}, ${results.length} cases)`);
process.exit(0);
