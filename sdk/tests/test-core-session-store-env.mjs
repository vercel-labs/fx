#!/usr/bin/env node
// fx-core.wasm keeps a session's own choices in the host's session store,
// never an environment value: FX_MODEL, FX_PROVIDER, FX_FAST, FX_EFFORT and
// FX_ULTRAFAST apply to every run of the process, and no write of a session
// holds them, a compaction's write neither (`session_codec.RunChoices`). A
// value the client chose with `session/set_config_option` is kept, a model
// only with a provider that outlives the run, and a reloaded session runs
// with the environment's values again (`session_codec.resumedRunPair`).
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { customProviderDefinition } from "../custom-provider.js";
import { instantiate } from "../wasm-runtime.js";
import { supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasm = await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm"));
if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const encoder = new TextEncoder();
const longReply = (index) => `reply ${index}\n${"alpha beta gamma delta sample line\n".repeat(120)}`;

/** Starts fx-core.wasm with `env`, `fetch`, and a store that records every write. */
async function startCore(env, fetch) {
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
  const runtime = await instantiate({ wasm, fetch, args: ["acp"], env, sessionStore });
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
  await request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  return { request, writes };
}

const live = (result) => Object.fromEntries((result.configOptions ?? []).map((option) => [option.id, String(option.currentValue)]));
const kept = (write) => ({
  provider: JSON.stringify(write.state.preferences.provider ?? "gateway"),
  model: write.state.preferences.model,
  effort: write.state.preferences.effort,
  fast: write.state.preferences.fast_mode === true,
  ultrafast: write.state.preferences.ultrafast_mode === true,
});
const compacted = (write) => write.state.history.some((entry) => entry.kind === "compacted_summary");

// Gateway, with FX_MODEL and every speed from the environment. One model
// with every lane and a small context window, so a few long replies fill it
// and the session compacts, and another the client picks.
{
  const model = "openai/store-env-model";
  const other = "openai/store-env-other";
  const entry = (id) => ({
    id,
    type: "language",
    owned_by: "openai",
    tags: ["reasoning"],
    reasoning_options: [{ type: "effort", values: ["low", "high"] }],
    context_window: 20_000,
    max_tokens: 2048,
    pricing: { service_tiers: { ultrafast: { input: 0.00006, output: 0.0003 }, priority: { input: 0.00003, output: 0.0002 } } },
  });
  let replies = 0;
  const fetch = async (_url, init) => {
    if (init.method === "GET") return Response.json({ object: "list", data: [entry(model), entry(other)] });
    const body = new TextDecoder().decode(init.body);
    replies += 1;
    const reply = longReply(replies);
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
  const { request, writes } = await startCore(
    { AI_GATEWAY_API_KEY: "store-env-key", FX_MODEL: model, FX_FAST: "true", FX_EFFORT: "high", FX_ULTRAFAST: "true" },
    fetch,
  );
  const created = await request("session/new", { cwd: "/workspace", mcpServers: [] });
  const sessionId = created.sessionId;
  // The environment's values apply to the session's runs.
  assert.equal(live(created).model, model, "the run takes FX_MODEL");
  assert.equal(live(created).effort, "high", "the run takes FX_EFFORT");
  assert.equal(live(created).ultrafast, "true", "the run takes FX_ULTRAFAST");

  for (let turn = 1; turn <= 30 && !writes.some(compacted); turn += 1) {
    await request("session/prompt", { sessionId, prompt: [{ type: "text", text: `long turn ${turn}` }] });
  }
  assert.ok(writes.some(compacted), "the session compacted");
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the compaction" }] });
  assert.ok(writes.length > 2);
  // The settings' model, fx's default here: never FX_MODEL.
  const seed = kept(writes[0]).model;
  assert.notEqual(seed, model, "the first write keeps no FX_MODEL");
  for (const [index, write] of writes.entries()) {
    assert.deepEqual(kept(write), { provider: "\"gateway\"", model: seed, effort: "auto", fast: false, ultrafast: false }, `write ${index + 1}${compacted(write) ? " (compacted)" : ""} keeps no environment value`);
  }

  // The client's own choices are kept, and the environment's still are not.
  const chosen = writes.length;
  await request("session/set_config_option", { sessionId, configId: "effort", value: "low" });
  await request("session/set_config_option", { sessionId, configId: "model", value: other });
  // Fast turns Ultrafast off, and both are the client's choices.
  await request("session/set_config_option", { sessionId, configId: "fast", value: "true" });
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the choice" }] });
  assert.ok(writes.length > chosen);
  assert.deepEqual(kept(writes.at(-1)), { provider: "\"gateway\"", model: other, effort: "low", fast: true, ultrafast: false }, "the chosen model, effort, and Fast are kept");

  // Reloaded, the session runs with the environment's values again, and keeps
  // its own choices.
  await request("session/new", { cwd: "/workspace", mcpServers: [] });
  const loaded = await request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
  assert.equal(live(loaded).model, model, "a reloaded session runs with FX_MODEL");
  assert.equal(live(loaded).effort, "high", "a reloaded session runs with FX_EFFORT");
  assert.equal(live(loaded).ultrafast, "true", "a reloaded session runs with FX_ULTRAFAST");
  const reloaded = writes.length;
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the reload" }] });
  assert.ok(writes.length > reloaded);
  for (const write of writes.slice(reloaded)) {
    assert.equal(write.id, sessionId);
    assert.deepEqual(kept(write), { provider: "\"gateway\"", model: other, effort: "low", fast: true, ultrafast: false }, "a reloaded session keeps its own choices");
  }
  console.log(`gateway: ${writes.length} writes keep no environment value`);
}

// A custom provider from FX_PROVIDER, with FX_MODEL: the session runs on it,
// and keeps the settings' pair; a model the client picks there is not kept,
// since the provider it ran on came from the environment.
{
  const provider = customProviderDefinition({
    name: "local",
    baseUrl: "https://models.example/v1/",
    models: {
      "local-model": { contextWindow: 32768, maxOutputTokens: 4096, supportsToolUse: true },
      "local-other": { contextWindow: 32768, maxOutputTokens: 4096, supportsToolUse: true },
    },
  });
  const chats = [];
  const sse = (text) => [
    { id: "chat-1", model: "local-model", choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
  ].map((chunk) => `data: ${JSON.stringify(chunk)}\n\n`).join("") + "data: [DONE]\n\n";
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    if (url === provider.chatUrl && (init.method ?? "GET").toUpperCase() === "POST") {
      chats.push(JSON.parse(typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body)));
      return new Response(sse("on the custom provider"), { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${init.method ?? "GET"} ${url}`, { status: 599 });
  };
  const { request, writes } = await startCore(
    { FX_PROVIDER: provider.name, FX_CONFIGURED_PROVIDERS: provider.json, FX_MODEL: "local-model" },
    fetch,
  );
  const created = await request("session/new", { cwd: "/workspace", mcpServers: [] });
  const sessionId = created.sessionId;
  assert.equal(live(created).model, "local-model", "the run takes FX_MODEL");
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "first prompt" }] });
  assert.equal(chats.length, 1, "the run takes FX_PROVIDER");
  assert.equal(chats[0].model, "local-model");
  const seed = kept(writes[0]);
  assert.equal(seed.provider, "\"gateway\"", "the first write keeps no FX_PROVIDER");
  assert.notEqual(seed.model, "local-model", "the first write keeps no FX_MODEL");
  await request("session/set_config_option", { sessionId, configId: "model", value: "local-other" });
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the choice" }] });
  assert.equal(chats.at(-1).model, "local-other", "the run takes the chosen model");
  for (const [index, write] of writes.entries()) {
    assert.deepEqual({ provider: kept(write).provider, model: kept(write).model }, { provider: seed.provider, model: seed.model }, `write ${index + 1} keeps the settings' pair`);
  }

  // Reloaded, the session runs on FX_PROVIDER with FX_MODEL again.
  await request("session/new", { cwd: "/workspace", mcpServers: [] });
  const loaded = await request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
  assert.equal(live(loaded).model, "local-model", "a reloaded session runs with FX_MODEL");
  const before = chats.length;
  await request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the reload" }] });
  assert.equal(chats.length, before + 1, "a reloaded session runs on FX_PROVIDER");
  assert.equal(chats.at(-1).model, "local-model");
  console.log(`custom provider: ${writes.length} writes keep no environment value`);
}
process.exit(0);
