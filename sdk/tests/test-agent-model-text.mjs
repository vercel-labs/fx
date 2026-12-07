#!/usr/bin/env node
// The `model` option reads as fx reads FX_MODEL on every host: trimmed, and
// a blank one is no model at all, so the agent uses the default.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, supportsJspi } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-model-text.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) throw new Error("WebAssembly backend requires JSPI");
const runtime = backend === "native"
  ? { nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node") }
  : { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) };

const catalog = { object: "list", data: [{ id: "sdk/plain-model", type: "language" }] };

function engine(options, models = []) {
  return createFxEngine({
    backend,
    apiKey: "model-text-test-key",
    ...runtime,
    ...options,
    fetch(_url, init = {}) {
      if (String(init.method ?? "GET").toUpperCase() === "GET") return Response.json(catalog);
      // Headers drops the spaces around a value, so this sees only which model.
      models.push(new Headers(init.headers).get("ai-language-model-id"));
      const events = [
        { type: "text-delta", delta: "done" },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ];
      return new Response(events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("") + "data: [DONE]\n\n", {
        headers: { "content-type": "text/event-stream" },
      });
    },
  });
}

// The model each chat request of one turn names.
async function requestedModels(options) {
  const models = [];
  const agent = await engine(options, models);
  try {
    const turn = agent.prompt("Say done.");
    for await (const _event of turn);
    assert.equal((await turn.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
  assert.ok(models.length > 0, "the agent sent a chat request");
  return new Set(models);
}

// A padded model is the model with the spaces cut: the core finds it in the
// catalog and names it, unpadded, when it refuses an effort it lacks.
await assert.rejects(engine({ model: "  sdk/plain-model\t", effort: "high" }), (error) => {
  assert.equal(error.code, "LIBFX_MODEL_UNSUPPORTED_EFFORT");
  assert.equal(error.model, "sdk/plain-model");
  return true;
});
assert.deepEqual(await requestedModels({ model: " sdk/plain-model " }), new Set(["sdk/plain-model"]));

// A blank model is no model: the agent uses the one it uses with none.
const fallback = await requestedModels({});
assert.equal(fallback.size, 1);
assert.notEqual([...fallback][0], "");
assert.deepEqual(await requestedModels({ model: " \t " }), fallback);
console.log(`${backend} reads a padded model trimmed and a blank one as the default`);
