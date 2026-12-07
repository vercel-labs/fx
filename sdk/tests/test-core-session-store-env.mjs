#!/usr/bin/env node
// fx-core.wasm keeps a session's own choices in the host's session store,
// never an environment value: FX_FAST, FX_EFFORT and FX_ULTRAFAST apply to
// every run of the process, and no write of a session holds them, a
// compaction's write neither (`session_codec.RunChoices`). A value the client
// chose with `session/set_config_option` is kept, and a reloaded session runs
// with the environment's values again.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { instantiate } from "../wasm-runtime.js";
import { supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasmPath = resolve(scriptDir, "../../zig-out/bin/fx-core.wasm");
if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

// One model with every lane the environment asks for, and a small context
// window, so a few long replies fill it and the session compacts.
const model = "openai/store-env-model";
const encoder = new TextEncoder();
let replies = 0;
const fetch = async (_url, init) => {
  if (init.method === "GET") {
    return Response.json({ object: "list", data: [{
      id: model,
      type: "language",
      owned_by: "openai",
      tags: ["reasoning"],
      reasoning_options: [{ type: "effort", values: ["low", "high"] }],
      context_window: 20_000,
      max_tokens: 2048,
      pricing: { service_tiers: { ultrafast: { input: 0.00006, output: 0.0003 }, priority: { input: 0.00003, output: 0.0002 } } },
    }] });
  }
  const body = new TextDecoder().decode(init.body);
  replies += 1;
  const reply = `reply ${replies}\n${"alpha beta gamma delta sample line\n".repeat(120)}`;
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", delta: reply })}\n\n`));
      const usage = { inputTokens: { total: Math.ceil(body.length / 4) }, outputTokens: { total: Math.ceil(reply.length / 4) } };
      controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage })}\n\n`));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
};

// A store that keeps each session's bytes under a revision it counts.
const writes = [];
const stored = new Map();
let revisions = 0;
const decode = (bytes) => JSON.parse(new TextDecoder().decode(bytes));
const sessionStore = {
  async load(id) {
    const record = stored.get(id);
    return record ? { bytes: record.bytes, revision: record.revision } : null;
  },
  async commit(id, bytes, expectedRevision) {
    if ((expectedRevision ?? null) !== (stored.get(id)?.revision ?? null)) {
      throw Object.assign(new Error("revision conflict"), { code: "FX_SESSION_REVISION_CONFLICT" });
    }
    revisions += 1;
    const revision = `r${revisions}`;
    stored.set(id, { bytes: bytes.slice(), revision });
    writes.push({ id, state: decode(bytes) });
    return { revision };
  },
  async list() {
    return [...stored.entries()].map(([id, record]) => ({ id, updatedAtMs: decode(record.bytes).updated_at_ms ?? 0, revision: record.revision }));
  },
  async remove(id) {
    stored.delete(id);
  },
};

const runtime = await instantiate({
  wasm: await readFile(wasmPath),
  fetch,
  args: ["acp"],
  env: { AI_GATEWAY_API_KEY: "store-env-key", FX_MODEL: model, FX_FAST: "true", FX_EFFORT: "high", FX_ULTRAFAST: "true" },
  sessionStore,
});
const pending = new Map();
let nextId = 1;
runtime.setLineHandler((message) => {
  if (message.id !== undefined && pending.has(message.id)) {
    const done = pending.get(message.id);
    pending.delete(message.id);
    done(message);
  }
});
const request = async (method, params) => {
  const message = await new Promise((done) => {
    const id = nextId++;
    pending.set(id, done);
    runtime.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
  });
  assert.equal(message.error, undefined, `${method}: ${message.error?.message}`);
  return message.result;
};
const live = (result) => Object.fromEntries((result.configOptions ?? []).map((option) => [option.id, option.currentValue]));
const preferences = (write) => ({
  effort: write.state.preferences.effort,
  fast: write.state.preferences.fast_mode === true,
  ultrafast: write.state.preferences.ultrafast_mode === true,
});
const compacted = (write) => write.state.history.some((entry) => entry.kind === "compacted_summary");

await request("initialize", { protocolVersion: 1, clientCapabilities: {} });
const created = await request("session/new", { cwd: "/workspace", mcpServers: [] });
const sessionId = created.sessionId;
// The environment's values apply to the session's runs.
assert.equal(String(live(created).effort), "high", "the run takes FX_EFFORT");
assert.equal(String(live(created).ultrafast), "true", "the run takes FX_ULTRAFAST");

for (let turn = 1; turn <= 30 && !writes.some(compacted); turn += 1) {
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: `long turn ${turn}` }] });
}
assert.ok(writes.some(compacted), "the session compacted");
await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the compaction" }] });
assert.ok(writes.length > 2);
for (const [index, write] of writes.entries()) {
  assert.deepEqual(preferences(write), { effort: "auto", fast: false, ultrafast: false }, `write ${index + 1}${compacted(write) ? " (compacted)" : ""} keeps no environment value`);
}

// The client's own choice is kept, and the environment's still are not.
const chosen = writes.length;
await request("session/set_config_option", { sessionId, configId: "effort", value: "low" });
await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the choice" }] });
assert.ok(writes.length > chosen);
for (const write of writes.slice(chosen)) {
  assert.deepEqual(preferences(write), { effort: "low", fast: false, ultrafast: false }, "the chosen effort is kept");
}

// Reloaded, the session runs with the environment's values again, and keeps
// its own choice.
await request("session/new", { cwd: "/workspace", mcpServers: [] });
const loaded = await request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
assert.equal(String(live(loaded).effort), "high", "a reloaded session runs with FX_EFFORT");
assert.equal(String(live(loaded).ultrafast), "true", "a reloaded session runs with FX_ULTRAFAST");
const reloaded = writes.length;
await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the reload" }] });
assert.ok(writes.length > reloaded);
for (const write of writes.slice(reloaded)) {
  assert.equal(write.id, sessionId);
  assert.deepEqual(preferences(write), { effort: "low", fast: false, ultrafast: false }, "a reloaded session keeps its own choice");
}
console.log(`core session store keeps no environment value: ${writes.length} writes`);
process.exit(0);
