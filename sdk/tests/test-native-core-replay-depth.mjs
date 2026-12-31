#!/usr/bin/env node
// Restoring a checkpoint whose provider replay nests past the JSON depth limit
// must fail the next prompt with an error rather than aborting the host process.
// Brackets inside JSON strings and valid replays within the limit still work.
//
//   node sdk/tests/test-native-core-replay-depth.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const pins = readFileSync(resolve(scriptDir, "../../src/core/gateway/provider_versions.zig"), "utf8");
const codexClientVersion = pins.match(/pub const codex_client_version = "(\d+\.\d+\.\d+)";/)[1];

const HEADER_BYTES = 4 + 2 + 2 + 4 + 32;
const MAX_DEPTH = 64;
const GATEWAY_MAX_REPLAY_DEPTH = MAX_DEPTH + 1;

function makeJwt() {
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return `${part({ alg: "none" })}.${part({
    exp: Math.floor(Date.now() / 1000) + 86400,
    "https://api.openai.com/auth": { chatgpt_account_id: "acct-fixture", chatgpt_plan_type: "business" },
  })}.signature`;
}

function rewriteCheckpointReplay(checkpoint, partsJson) {
  const bytes = Buffer.from(checkpoint);
  assert.ok(bytes.length >= HEADER_BYTES, "checkpoint shorter than header");
  assert.equal(bytes.subarray(0, 4).toString("ascii"), "FXCP", "unexpected checkpoint magic");
  const version = bytes.readUInt16LE(4);
  assert.ok(version >= 2, `unexpected checkpoint version ${version}`);
  const payload = bytes.subarray(HEADER_BYTES);
  const jsonLen = payload.readUInt32LE(0);
  const doc = JSON.parse(payload.subarray(4, 4 + jsonLen).toString("utf8"));
  const rest = payload.subarray(4 + jsonLen);
  const replay = doc.history?.[0]?.provider_replay;
  assert.ok(replay && typeof replay.parts_json === "string", "checkpoint missing provider_replay.parts_json");
  replay.parts_json = partsJson;

  const newJson = Buffer.from(JSON.stringify(doc), "utf8");
  const newPayload = Buffer.allocUnsafe(4 + newJson.length + rest.length);
  newPayload.writeUInt32LE(newJson.length, 0);
  newJson.copy(newPayload, 4);
  rest.copy(newPayload, 4 + newJson.length);

  const out = Buffer.allocUnsafe(HEADER_BYTES + newPayload.length);
  bytes.copy(out, 0, 0, 8);
  out.writeUInt32LE(newPayload.length, 8);
  createHash("sha256").update(newPayload).digest().copy(out, 12);
  newPayload.copy(out, HEADER_BYTES);
  return new Uint8Array(out);
}

function nestedArrays(depth) {
  return "[".repeat(depth) + "]".repeat(depth);
}

function codexOptions(home, workspace, onPost, checkpoint) {
  const token = makeJwt();
  const reply =
    'data: {"type":"response.output_item.done","output_index":0,"item":{"type":"reasoning","id":"rs_1","encrypted_content":"enc","summary":[]}}\n\n' +
    'data: {"type":"response.output_item.added","output_index":1,"item":{"type":"message"}}\n\n' +
    'data: {"type":"response.output_text.delta","output_index":1,"delta":"ok"}\n\n' +
    'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n';
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const method = (init.method ?? "GET").toUpperCase();
    if (url === `https://chatgpt.com/backend-api/codex/models?client_version=${codexClientVersion}`) {
      return Response.json({
        models: [{ slug: "gpt-6.1-sol", visibility: "list", supported_in_api: true, priority: 1, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 }],
      });
    }
    if (url === "https://chatgpt.com/backend-api/codex/responses" && method === "POST") {
      onPost();
      return new Response(reply, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${method} ${url}`, { status: 599 });
  };
  return {
    backend: "native",
    nativeAddon: addonPath,
    provider: "codex",
    model: "gpt-6.1-sol",
    home,
    workspaceRoot: workspace,
    fetch,
    credentials: () => ({ accessToken: token, refreshToken: "rt-1" }),
    ...(checkpoint ? { checkpoint } : {}),
  };
}

function gatewayOptions(home, workspace, onPost, checkpoint, reasoningEndMetaJson = '{"openai":{"encryptedContent":"enc"}}') {
  const model = "native/replay-depth-model";
  const reply = [
    JSON.stringify({ type: "reasoning-start", id: "r1" }),
    JSON.stringify({ type: "reasoning-delta", id: "r1", delta: "plan" }),
    `{"type":"reasoning-end","id":"r1","providerMetadata":${reasoningEndMetaJson}}`,
    JSON.stringify({ type: "text-delta", id: "t1", delta: "ok" }),
    JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 2 } } }),
  ].map((frame) => `data: ${frame}\n\n`).join("") + "data: [DONE]\n\n";
  const fetch = async (_input, init = {}) => {
    const method = (init.method ?? "GET").toUpperCase();
    if (method === "GET") return Response.json({ object: "list", data: [{ id: model, type: "language", tags: ["reasoning"] }] });
    onPost(init.body);
    return new Response(reply, { status: 200, headers: { "content-type": "text/event-stream" } });
  };
  return {
    backend: "native",
    nativeAddon: addonPath,
    apiKey: "replay-depth-key",
    model,
    home,
    workspaceRoot: workspace,
    fetch,
    ...(checkpoint ? { checkpoint } : {}),
  };
}

async function runTurn(options, text) {
  const engine = await createFxEngine(options);
  try {
    const turn = engine.prompt(text);
    for await (const _event of turn) {}
    return { result: await turn.result, checkpoint: await engine.checkpoint() };
  } finally {
    await engine.close();
  }
}

async function expectPromptRejected(options, label) {
  const engine = await createFxEngine(options);
  try {
    await assert.rejects(async () => {
      const turn = engine.prompt("follow up");
      for await (const _event of turn) {}
      await turn.result;
    }, (error) => {
      assert.ok(error instanceof Error && error.message.length > 0, `${label}: expected error message`);
      return true;
    }, `${label}: expected prompt to fail cleanly`);
  } finally {
    await engine.close();
  }
}

const home = mkdtempSync(join(tmpdir(), "fx-replay-depth-home-"));
const workspace = mkdtempSync(join(tmpdir(), "fx-replay-depth-workspace-"));
try {
  // 1. Codex (Responses protocol): 300-deep and one-past-limit reject cleanly; limit and quoted brackets pass.
  let codexSeedPosts = 0;
  const { checkpoint: codexBase } = await runTurn(codexOptions(home, workspace, () => { codexSeedPosts += 1; }), "hello");
  assert.equal(codexSeedPosts, 1);

  for (const depth of [300, MAX_DEPTH + 1]) {
    let posts = 0;
    const parts = `[{"type":"reasoning","id":"rs_1","encrypted_content":"enc","extra":${nestedArrays(depth - 2)}}]`;
    const mutated = rewriteCheckpointReplay(codexBase, parts);
    await expectPromptRejected(codexOptions(home, workspace, () => { posts += 1; }, mutated), `codex depth ${depth}`);
    assert.equal(posts, 0, `codex depth ${depth} must not send a request`);
  }

  for (const [label, parts] of [
    ["codex at limit", `[{"type":"reasoning","id":"rs_1","encrypted_content":"enc","extra":${nestedArrays(MAX_DEPTH - 2)}}]`],
    ["codex quoted brackets", JSON.stringify([{ type: "reasoning", id: "rs_1", encrypted_content: "enc", summary: [{ type: "summary_text", text: "[".repeat(300) + "]".repeat(300) }] }])],
  ]) {
    let posts = 0;
    const mutated = rewriteCheckpointReplay(codexBase, parts);
    const { result } = await runTurn(codexOptions(home, workspace, () => { posts += 1; }, mutated), "follow up");
    assert.equal(result.stopReason, "end_turn", `${label}: expected end_turn`);
    assert.equal(posts, 1, `${label}: expected one request`);
  }

  // 2. Gateway (Vercel protocol): 300-deep and one-past-limit reject cleanly; limit and quoted brackets pass.
  let gwSeedPosts = 0;
  const { checkpoint: gwBase } = await runTurn(gatewayOptions(home, workspace, () => { gwSeedPosts += 1; }), "hello");
  assert.equal(gwSeedPosts, 1);

  for (const depth of [300, GATEWAY_MAX_REPLAY_DEPTH + 1]) {
    let posts = 0;
    const parts = `[{"type":"reasoning","text":"plan","providerOptions":{"openai":{"nested":${nestedArrays(depth - 4)}}}}]`;
    const mutated = rewriteCheckpointReplay(gwBase, parts);
    await expectPromptRejected(gatewayOptions(home, workspace, () => { posts += 1; }, mutated), `gateway depth ${depth}`);
    assert.equal(posts, 0, `gateway depth ${depth} must not send a request`);
  }

  for (const [label, parts] of [
    ["gateway at limit", `[{"type":"reasoning","text":"plan","providerOptions":{"openai":{"nested":${nestedArrays(GATEWAY_MAX_REPLAY_DEPTH - 4)}}}}]`],
    ["gateway quoted brackets", JSON.stringify([{ type: "reasoning", text: "plan", providerOptions: { openai: { encryptedContent: "[".repeat(300) + "]".repeat(300) } } }])],
  ]) {
    let posts = 0;
    const mutated = rewriteCheckpointReplay(gwBase, parts);
    const { result } = await runTurn(gatewayOptions(home, workspace, () => { posts += 1; }, mutated), "follow up");
    assert.equal(result.stopReason, "end_turn", `${label}: expected end_turn`);
    assert.equal(posts, 1, `${label}: expected one request`);
  }

  // 3. Gateway 2-turn round-trip: a depth-64 SSE reasoning-end event wraps to depth-65 replay and still replays.
  let posts = 0;
  let replayedDeepValue = false;
  const deepValue = nestedArrays(MAX_DEPTH - 3);
  const deepMeta = `{"openai":{"v":${deepValue}}}`;
  const onRoundTripPost = (body) => {
    posts += 1;
    if (posts === 2 && body != null) {
      const text = typeof body === "string" ? body : Buffer.from(body).toString("utf8");
      replayedDeepValue = text.includes(deepValue);
    }
  };
  const turn1 = await runTurn(gatewayOptions(home, workspace, onRoundTripPost, undefined, deepMeta), "hello");
  assert.equal(turn1.result.stopReason, "end_turn", "gateway sse depth-64 turn 1: expected end_turn");
  const turn2 = await runTurn(gatewayOptions(home, workspace, onRoundTripPost, turn1.checkpoint, deepMeta), "follow up");
  assert.equal(turn2.result.stopReason, "end_turn", "gateway sse depth-64 turn 2: expected end_turn");
  assert.equal(posts, 2, "gateway sse depth-64 round-trip: expected two requests");
  assert.equal(replayedDeepValue, true, "gateway sse depth-64 round-trip: turn 2 must replay saved metadata");
} finally {
  rmSync(home, { recursive: true, force: true });
  rmSync(workspace, { recursive: true, force: true });
}
console.log("native core replay depth test passed");
