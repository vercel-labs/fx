#!/usr/bin/env node
// fx-core.wasm checks a speed lane against the model catalog when the client
// sets it, as it checks FX_FAST, FX_EFFORT and FX_ULTRAFAST at `initialize`:
// a process with none of them set loads the catalog when it needs it. So Fast
// and Ultrafast work for a model whose catalog entry lists them, before and
// after a prompt and after a reload, and stay refused for a model whose entry
// lists neither.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { instantiate } from "../wasm-runtime.js";
import { supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const encoder = new TextEncoder();
const lanes = { service_tiers: { ultrafast: { input: 0.00006, output: 0.0003 }, priority: { input: 0.00003, output: 0.0002 } } };
const entry = (id, pricing) => ({
  id,
  type: "language",
  owned_by: "openai",
  tags: ["reasoning"],
  reasoning_options: [{ type: "effort", values: ["low", "high"] }],
  context_window: 200000,
  max_tokens: 2048,
  ...(pricing ? { pricing } : {}),
});
const catalog = [entry("openai/lanes-a", lanes), entry("openai/lanes-b", lanes), entry("openai/plain")];

// One store for every process, as a host keeps it.
const stored = new Map();
let revisions = 0;
const sessionStore = {
  async load(id) { return stored.get(id) ?? null; },
  async commit(id, bytes) { revisions += 1; stored.set(id, { bytes: bytes.slice(), revision: `r${revisions}` }); return { revision: `r${revisions}` }; },
  async list() { return []; },
  async remove(id) { stored.delete(id); },
};

let catalogLoads = 0;
const fetch = async (_url, init) => {
  if (init.method === "GET") {
    catalogLoads += 1;
    return Response.json({ object: "list", data: catalog });
  }
  const events = [
    { type: "text-delta", delta: "ok" },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } },
  ];
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoder.encode(`${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

/** Starts fx-core.wasm on `model` with no speed variable set, and initializes it. */
async function startCore(model) {
  const runtime = await instantiate({ wasm, fetch, args: ["acp"], env: { AI_GATEWAY_API_KEY: "test-key", FX_MODEL: model }, sessionStore });
  const pending = new Map();
  let nextId = 1;
  runtime.setLineHandler((message) => {
    if (!pending.has(message.id)) return;
    pending.get(message.id)(message);
    pending.delete(message.id);
  });
  const call = (method, params) => new Promise((done) => {
    const id = nextId++;
    pending.set(id, done);
    runtime.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
  });
  const initialized = await call("initialize", { protocolVersion: 1, clientCapabilities: {} });
  assert.equal(initialized.error, undefined, JSON.stringify(initialized.error));
  return {
    async newSession() {
      const created = await call("session/new", { cwd: "/workspace", mcpServers: [] });
      assert.equal(created.error, undefined, JSON.stringify(created.error));
      return created.result.sessionId;
    },
    prompt: (sessionId, text) => call("session/prompt", { sessionId, prompt: [{ type: "text", text }] }),
    set: (sessionId, configId, value) => call("session/set_config_option", { sessionId, configId, value }),
    load: (sessionId) => call("session/load", { sessionId, cwd: "/workspace", mcpServers: [] }),
  };
}

const ok = (label, message) => assert.equal(message.error, undefined, `${label}: ${message.error?.message}`);

// Fast before the first prompt, and after one.
{
  const core = await startCore("openai/lanes-a");
  const first = await core.newSession();
  ok("Fast before a prompt", await core.set(first, "fast", "true"));
  ok("a prompt on Fast", await core.prompt(first, "a"));
  const second = await core.newSession();
  ok("a prompt", await core.prompt(second, "b"));
  ok("Fast after a prompt", await core.set(second, "fast", "true"));
}

// Fast after a reload in the same process.
{
  const core = await startCore("openai/lanes-a");
  const first = await core.newSession();
  ok("a prompt", await core.prompt(first, "a"));
  const second = await core.newSession();
  ok("a prompt", await core.prompt(second, "b"));
  ok("a reload", await core.load(first));
  ok("Fast after a reload", await core.set(first, "fast", "true"));
}

// A session whose own choice is Ultrafast prompts again in a new process.
let ultrafastSession;
{
  const core = await startCore("openai/lanes-a");
  ultrafastSession = await core.newSession();
  ok("Ultrafast", await core.set(ultrafastSession, "ultrafast", "true"));
  ok("a prompt on Ultrafast", await core.prompt(ultrafastSession, "x"));
}
{
  const core = await startCore("openai/lanes-a");
  ok("the Ultrafast session's reload", await core.load(ultrafastSession));
  ok("the Ultrafast session's prompt after a reload", await core.prompt(ultrafastSession, "y"));
}

// A model whose catalog entry lists no Fast lane is still refused.
{
  const core = await startCore("openai/plain");
  const session = await core.newSession();
  const refused = await core.set(session, "fast", "true");
  assert.equal(refused.error?.message, 'Fast mode is not available for model "openai/plain"');
  assert.equal(refused.error?.data?.code, "LIBFX_MODEL_UNSUPPORTED_FAST");
}

assert.ok(catalogLoads > 0, "the catalog was never loaded");
console.log(`core speed catalog passed: ${catalogLoads} catalog loads`);
process.exit(0);
