#!/usr/bin/env node
// fx-core.wasm's own `session/*` keeps each session whole in the host's
// session store, as opaque bytes with a revision (`sessionStore`), and every
// write must stay readable by the stores apps already hold (D63). This drives
// raw ACP on the core with a store that records every call, and checks each
// write's bytes, with only the values that change between runs replaced,
// against `fixtures/core-session-store.json`. Run with `--update` to write it.
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import { readFile, writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { instantiate } from "../wasm-runtime.js";
import { supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const wasmPath = resolve(scriptDir, "../../zig-out/bin/fx-core.wasm");
const goldenPath = resolve(scriptDir, "fixtures/core-session-store.json");
const update = process.argv.includes("--update");
if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const model = "sdk/store-model";
const otherModel = "sdk/other-model";
const ultrafastModel = "openai/store-ultrafast";
// A model with a small context window, so a few long replies fill it and the
// session compacts.
const compactModel = "sdk/compact-model";
const compactWindow = 20_000;
const encoder = new TextEncoder();
let modelReplies = 0;
const fetch = async (_url, init) => {
  if (init.method === "GET") {
    return Response.json({ object: "list", data: [
      { id: model, type: "language" },
      { id: otherModel, type: "language" },
      { id: ultrafastModel, type: "language", owned_by: "openai", pricing: { service_tiers: { ultrafast: { input: 0.00006, output: 0.0003 } } } },
      { id: compactModel, type: "language", context_window: compactWindow, max_tokens: 2048 },
    ] });
  }
  const body = new TextDecoder().decode(init.body);
  modelReplies += 1;
  // The compact model's replies are long, its summary too.
  const long = new Headers(init.headers).get("ai-language-model-id") === compactModel;
  const reply = long ? `reply ${modelReplies}\n${"alpha beta gamma delta sample line\n".repeat(120)}` : `reply ${modelReplies}`;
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

// A store that keeps each session's bytes under a revision it counts, refuses
// a write whose expected revision is not the stored one, and records every
// call. `refuseNext` makes the next write fail as a conflict.
const calls = [];
const stored = new Map();
let revisions = 0;
let refuseNext = false;
const decode = (bytes) => JSON.parse(new TextDecoder().decode(bytes));
const sessionStore = {
  async load(id) {
    calls.push({ op: "load", id });
    const record = stored.get(id);
    return record ? { bytes: record.bytes, revision: record.revision } : null;
  },
  async commit(id, bytes, expectedRevision) {
    const current = stored.get(id)?.revision;
    const conflict = refuseNext || (expectedRevision ?? null) !== (current ?? null);
    refuseNext = false;
    calls.push({ op: "commit", id, expected: expectedRevision ?? null, state: decode(bytes), refused: conflict });
    if (conflict) throw Object.assign(new Error("revision conflict"), { code: "FX_SESSION_REVISION_CONFLICT" });
    revisions += 1;
    const revision = `r${revisions}`;
    stored.set(id, { bytes: bytes.slice(), revision });
    return { revision };
  },
  async list() {
    calls.push({ op: "list" });
    return [...stored.entries()].map(([id, record]) => {
      const state = decode(record.bytes);
      return { id, title: state.title ?? null, updatedAtMs: state.updated_at_ms ?? 0, revision: record.revision };
    });
  },
  async remove(id) {
    calls.push({ op: "remove", id });
    stored.delete(id);
  },
};

const runtime = await instantiate({
  wasm: await readFile(wasmPath),
  fetch,
  args: ["acp"],
  env: { AI_GATEWAY_API_KEY: "store-test-key", FX_MODEL: model },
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
const request = (method, params) => new Promise((done) => {
  const id = nextId++;
  pending.set(id, done);
  runtime.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
});

const steps = [];
const step = async (name, method, params) => {
  const message = await request(method, params);
  const reply = { ok: message.error === undefined, error: message.error?.message ?? null, result: message.result };
  steps.push({ step: name, ok: reply.ok, error: reply.error });
  return reply;
};

await step("initialize", "initialize", { protocolVersion: 1, clientCapabilities: {} });
const created = await step("new", "session/new", { cwd: "/workspace", mcpServers: [] });
assert.ok(created.ok, created.error);
const sessionId = created.result.sessionId;
await step("prompt 1", "session/prompt", { sessionId, prompt: [{ type: "text", text: "first prompt" }] });
await step("model", "session/set_config_option", { sessionId, configId: "model", value: otherModel });
await step("prompt 2", "session/prompt", { sessionId, prompt: [{ type: "text", text: "second prompt" }] });
await step("ultrafast model", "session/set_config_option", { sessionId, configId: "model", value: ultrafastModel });
await step("ultrafast on", "session/set_config_option", { sessionId, configId: "ultrafast", value: "true" });
refuseNext = true;
await step("ultrafast off refused", "session/set_config_option", { sessionId, configId: "ultrafast", value: "false" });
await step("prompt 3", "session/prompt", { sessionId, prompt: [{ type: "text", text: "third prompt" }] });
const other = await step("new other", "session/new", { cwd: "/workspace", mcpServers: [] });
assert.ok(other.ok, other.error);
const otherId = other.result.sessionId;
await step("list", "session/list", {});
await step("load", "session/load", { sessionId, cwd: "/workspace", mcpServers: [] });
await step("prompt 4", "session/prompt", { sessionId, prompt: [{ type: "text", text: "fourth prompt" }] });
await step("remove", "session/remove", { sessionId: otherId });
await step("list after remove", "session/list", {});
// A session that compacts: its writes after the compaction hold the summary
// and the turns after it.
await step("compact model", "session/set_config_option", { sessionId, configId: "model", value: compactModel });
let compacted = false;
for (let turn = 1; turn <= 24 && !compacted; turn += 1) {
  await step(`long prompt ${turn}`, "session/prompt", { sessionId, prompt: [{ type: "text", text: `long turn ${turn}` }] });
  compacted = calls.some((call) => call.op === "commit" && call.state.history.some((entry) => entry.kind === "compacted_summary"));
}
assert.ok(compacted, "the session compacted");
await step("after compaction", "session/prompt", { sessionId, prompt: [{ type: "text", text: "after compaction" }] });

// What changes between runs: the session's id and the clock.
const steady = (value) => {
  if (typeof value === "string") return value.split(sessionId).join("<session>").split(otherId).join("<other session>");
  if (Array.isArray(value)) return value.map(steady);
  if (value && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, inner]) => [key, /(_ms|At|_at)$/.test(key) && typeof inner === "number" ? 0 : steady(inner)]));
  }
  return value;
};
// Each write as the hash of its steady bytes, with an outline to read.
const outline = (call) => {
  if (call.op !== "commit") return call;
  const state = steady(call.state);
  return {
    op: call.op,
    expected: call.expected,
    refused: call.refused,
    sha256: createHash("sha256").update(JSON.stringify(state)).digest("hex"),
    preferences: state.preferences,
    history: state.history.map((entry) => entry.kind),
  };
};
const text = `${JSON.stringify({ steps: steady(steps), calls: steady(calls.map(outline)) }, null, 2)}\n`;
if (process.env.CORE_SESSION_STORE_DUMP) await writeFile(process.env.CORE_SESSION_STORE_DUMP, text);
if (update) {
  await writeFile(goldenPath, text);
  console.log(`wrote ${goldenPath}`);
} else {
  const golden = await readFile(goldenPath, "utf8");
  assert.equal(text, golden, "the session store's writes changed; if that is intended, run with --update and say why in the change");
}
assert.ok(calls.some((call) => call.op === "commit" && call.refused), "a refused write was tried");
console.log(`core session store passed: ${calls.filter((call) => call.op === "commit").length} writes, ${steps.length} steps`);
process.exit(0);
