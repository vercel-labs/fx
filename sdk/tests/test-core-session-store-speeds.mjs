#!/usr/bin/env node
// fx-core.wasm saves a speed change as one fact: the session's own saved
// pair, made exclusive as a load runs it (a pair with Fast and Ultrafast both
// on runs as Ultrafast), then the change. So the store never keeps a pair
// that runs differently from what the client saw, and never keeps the effect
// of FX_ULTRAFAST (`session_codec.DurableSessionPreferences.withSpeedChoice`).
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
const decoder = new TextDecoder();
const speedModel = "openai/speed-model";
const fastOnlyModel = "openai/fast-only-model";
const entry = (id, tiers) => ({
  id,
  type: "language",
  owned_by: "openai",
  tags: ["tool-use"],
  reasoning_options: [{ type: "effort", values: ["low", "high"] }],
  fast_options: [{ type: "toggle" }],
  context_window: 128_000,
  max_tokens: 4096,
  pricing: { service_tiers: tiers },
});
const catalog = [
  entry(speedModel, { ultrafast: { input: "0.00006", output: "0.0003" }, priority: { input: "0.00003", output: "0.0002" } }),
  entry(fastOnlyModel, { priority: { input: "0.00003", output: "0.0002" } }),
];

/** A session store that outlives each fx-core.wasm instance, as a host's does. */
function sharedStore() {
  const stored = new Map();
  let revisions = 0;
  return {
    store: {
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
        return { revision };
      },
      async list() {
        return [...stored.entries()].map(([id, record]) => ({ id, updatedAtMs: 0, revision: record.revision }));
      },
      async remove(id) {
        stored.delete(id);
      },
    },
    /** The speeds the store keeps for `id`. */
    speeds(id) {
      const preferences = JSON.parse(decoder.decode(stored.get(id).bytes)).preferences;
      return { fast: preferences.fast_mode === true, ultrafast: preferences.ultrafast_mode === true };
    },
    /** Saves `speeds` as the session's pair, as an older fx could. */
    setSpeeds(id, speeds) {
      const record = stored.get(id);
      const state = JSON.parse(decoder.decode(record.bytes));
      state.preferences.fast_mode = speeds.fast;
      state.preferences.ultrafast_mode = speeds.ultrafast;
      stored.set(id, { bytes: encoder.encode(JSON.stringify(state)), revision: record.revision });
    },
  };
}

/** Starts fx-core.wasm on `shared`'s store with `env`, and records each prompt's speed on the wire. */
async function startCore(shared, env = {}) {
  const sent = [];
  const models = [];
  const fetch = async (url, init = {}) => {
    if (String(init.method ?? "GET").toUpperCase() === "GET") {
      // The model list; no team here has Token Pass.
      return String(url).includes("/models") ? Response.json({ object: "list", data: catalog }) : new Response("not found", { status: 404 });
    }
    const options = JSON.parse(decoder.decode(init.body)).providerOptions;
    models.push(new Headers(init.headers).get("ai-language-model-id"));
    sent.push(options?.openai?.serviceTier ?? options?.gateway?.speed ?? "standard");
    return new Response(new ReadableStream({
      start(controller) {
        controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", delta: "ok" })}\n\n`));
        controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 1 }, outputTokens: { total: 1 } } })}\n\n`));
        controller.enqueue(encoder.encode("data: [DONE]\n\n"));
        controller.close();
      },
    }), { status: 200, headers: { "content-type": "text/event-stream" } });
  };
  // FX_EFFORT makes `initialize` read the model list, which the speed checks
  // need, against FX_MODEL. A session never saves an environment value, and
  // neither changes a speed. A name set to undefined is left out.
  const merged = { AI_GATEWAY_API_KEY: "speed-store-key", FX_MODEL: speedModel, FX_EFFORT: "low", ...env };
  const processEnv = Object.fromEntries(Object.entries(merged).filter(([, value]) => value !== undefined));
  const runtime = await instantiate({ wasm, fetch, args: ["acp"], env: processEnv, sessionStore: shared.store });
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
  return { request, sent, models };
}

const options = (result) => {
  const values = Object.fromEntries((result.configOptions ?? []).map((option) => [option.id, String(option.currentValue)]));
  return { fast: values.fast ?? "absent", ultrafast: values.ultrafast ?? "absent" };
};

/** A session on `speedModel`, saved with `speeds`. */
async function savedSession(shared, speeds) {
  const core = await startCore(shared);
  const created = await core.request("session/new", { cwd: "/workspace", mcpServers: [] });
  await core.request("session/set_config_option", { sessionId: created.sessionId, configId: "model", value: speedModel });
  await core.request("session/prompt", { sessionId: created.sessionId, prompt: [{ type: "text", text: "make" }] });
  shared.setSpeeds(created.sessionId, speeds);
  return created.sessionId;
}

const results = {};
const expected = {};

// A pair saved with both on runs as Ultrafast. Turning Ultrafast off, or a
// model without it, saves both off, so a reload runs standard speed, not Fast.
// The model switch reloads with no FX_MODEL, so the reload runs the saved model.
// FX_EFFORT needs a listed model at `initialize`, so that reload has none
// either; it then never reads the model list and shows no speed option, and
// the wire shows what it runs: the saved model, at the saved speed.
const noModelEnv = { FX_MODEL: undefined, FX_EFFORT: undefined };
for (const [name, change, after, reloadEnv, reloadedOptions, reloadedModel] of [
  ["both on, ultrafast off", { configId: "ultrafast", value: "false" }, { fast: false, ultrafast: false }, {}, { fast: "false", ultrafast: "false" }, speedModel],
  ["both on, a model without Ultrafast", { configId: "model", value: fastOnlyModel }, { fast: false, ultrafast: false }, noModelEnv, { fast: "absent", ultrafast: "absent" }, fastOnlyModel],
  ["both on, fast on", { configId: "fast", value: "true" }, { fast: true, ultrafast: false }, {}, { fast: "true", ultrafast: "false" }, speedModel],
]) {
  const shared = sharedStore();
  const sessionId = await savedSession(shared, { fast: true, ultrafast: true });
  const first = await startCore(shared);
  const loaded = await first.request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
  // A prompt first, so the model list has loaded when the client changes a speed.
  await first.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the load" }] });
  await first.request("session/set_config_option", { sessionId, ...change });
  const saved = shared.speeds(sessionId);
  const second = await startCore(shared, reloadEnv);
  const reloaded = await second.request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
  await second.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the reload" }] });
  results[name] = { loaded: options(loaded), saved, reloaded: options(reloaded), sent: second.sent, models: second.models };
  expected[name] = { loaded: { fast: "false", ultrafast: "true" }, saved: after, reloaded: reloadedOptions, sent: [after.fast ? "fast" : "standard"], models: [reloadedModel] };
}

// FX_ULTRAFAST's effect is never saved: a session saved with Fast, loaded
// under FX_ULTRAFAST, keeps its Fast when Ultrafast is turned off, and a
// reload with no FX_ULTRAFAST runs Fast.
{
  const name = "saved fast, FX_ULTRAFAST, ultrafast off";
  const shared = sharedStore();
  const sessionId = await savedSession(shared, { fast: true, ultrafast: false });
  const first = await startCore(shared, { FX_ULTRAFAST: "true" });
  const loaded = await first.request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
  await first.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the load" }] });
  await first.request("session/set_config_option", { sessionId, configId: "ultrafast", value: "false" });
  const saved = shared.speeds(sessionId);
  const second = await startCore(shared);
  const reloaded = await second.request("session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
  await second.request("session/prompt", { sessionId, prompt: [{ type: "text", text: "after the reload" }] });
  results[name] = { loaded: options(loaded), saved, reloaded: options(reloaded), sent: second.sent };
  expected[name] = { loaded: { fast: "false", ultrafast: "true" }, saved: { fast: true, ultrafast: false }, reloaded: { fast: "true", ultrafast: "false" }, sent: ["fast"] };
}

assert.deepEqual(results, expected);
console.log(`core session store speeds passed: ${Object.keys(results).length} cases save the pair the session runs`);
process.exit(0);
