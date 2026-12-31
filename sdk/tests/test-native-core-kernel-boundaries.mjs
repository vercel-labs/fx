#!/usr/bin/env node
// Verifies native core boundaries for checkpoint/journal image snapshot paths
// and provider switches through `session/set_config_option`:
//   1. `libfx/restore` and `libfx/journal_open` reject non-null `snapshot_path`
//      values (including matching-hash, wrong-hash, missing, and fuzzed inputs)
//      and never load the referenced local file.
//   2. Normal checkpoints and journals with `snapshot_path: null` (including
//      inline images) still restore and prompt cleanly.
//   3. Switching `provider` to `gateway` without `apiKey` fails without
//      reading ambient `VERCEL_OIDC_TOKEN` or `AI_GATEWAY_API_KEY`.
//   4. Switching `provider` skips `models.*` entries (and invalid JSON) in
//      `<home>/.fx/settings.json` and `<workspace>/.fx.json`.
//
//   node sdk/tests/test-native-core-kernel-boundaries.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const addonPath = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const STEP_MS = 10_000;
const PNG_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
const PNG_BYTES = Buffer.from(PNG_BASE64, "base64");
const PNG_SHA256 = createHash("sha256").update(PNG_BYTES).digest("hex");
const WRONG_SHA256 = "0".repeat(64);
const HEADER_BYTES = 4 + 2 + 2 + 4 + 32;
const ENV_MODE = process.argv[3];

function openCore(addon, options, onFetch) {
  const core = addon.createCore({ gatewayChatUrl: "http://127.0.0.1:9/chat", ...options });
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const journalEvents = [];
  const fetches = [];
  const waiters = new Set();
  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const handle = (message) => {
    if (message.method === "libfx/journal_append") journalEvents.push(...message.params.events);
    else if (message.method === "libfx/journal_flush") send({ id: message.id, result: {} });
    else if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
  };
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) if (line) handle(JSON.parse(line));
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      const request = JSON.parse(taken.request.toString("utf8"));
      const headers = JSON.parse(request.headers ?? "[]");
      const body = taken.body ? Buffer.from(taken.body).toString("utf8") : "";
      fetches.push({ method: request.method, url: request.url, headers, body });
      const reply = onFetch
        ? onFetch({ request, headers, body })
        : { status: 500, body: "unexpected fetch" };
      addon.startCoreFetchResponse(core, request.handle, reply.status ?? 200);
      if (reply.body) addon.pushCoreFetchResponse(core, request.handle, Buffer.from(reply.body));
      addon.finishCoreFetch(core, request.handle);
    }
    for (const waiter of waiters) waiter();
  };
  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = new Promise((resolveClosed) => readySocket.once("close", resolveClosed));
  readySocket.on("data", pump);
  if (readySocket.pending) readySocket.connect({ fd: readyFd });
  const request = (method, params) => new Promise((resolveAnswer, rejectAnswer) => {
    const id = nextId++;
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (!answers.has(id)) return;
      settle();
      resolveAnswer(answers.get(id));
    };
    const expire = () => {
      settle();
      rejectAnswer(new Error(`timed out waiting for ${method}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    send({ id, method, params });
    pump();
  });
  const result = async (method, params) => {
    const answer = await request(method, params);
    assert.equal(answer.error, undefined, `${method} failed: ${JSON.stringify(answer.error)}`);
    return answer.result;
  };
  const close = async () => {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  };
  return { core, request, result, journalEvents, fetches, close };
}

function sseText(text) {
  return `data: ${JSON.stringify({ type: "text-delta", delta: text })}\n\n`
    + 'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\ndata: [DONE]\n\n';
}

function sealCheckpoint(version, payload) {
  const header = Buffer.alloc(HEADER_BYTES);
  header.write("FXCP", 0, "ascii");
  header.writeUInt16LE(version, 4);
  header.writeUInt16LE(0, 6);
  header.writeUInt32LE(payload.length, 8);
  createHash("sha256").update(payload).digest().copy(header, 12);
  return Buffer.concat([header, payload]);
}

function packCheckpointV1(jsonObj) {
  return sealCheckpoint(1, Buffer.from(JSON.stringify(jsonObj), "utf8"));
}

function packCheckpointV2(jsonObj, blobs = [], version = 2) {
  const jsonBytes = Buffer.from(JSON.stringify(jsonObj), "utf8");
  const jsonLen = Buffer.alloc(4);
  jsonLen.writeUInt32LE(jsonBytes.length, 0);
  const count = Buffer.alloc(4);
  count.writeUInt32LE(blobs.length, 0);
  const parts = [jsonLen, jsonBytes, count];
  for (const blob of blobs) {
    const len = Buffer.alloc(4);
    len.writeUInt32LE(blob.length, 0);
    parts.push(len, blob);
  }
  return sealCheckpoint(version, Buffer.concat(parts));
}

function unpackCheckpoint(bytes) {
  assert.equal(bytes.subarray(0, 4).toString("ascii"), "FXCP");
  const version = bytes.readUInt16LE(4);
  const payload = bytes.subarray(HEADER_BYTES);
  if (version === 1) return { version, json: JSON.parse(payload.toString("utf8")) };
  const jsonLen = payload.readUInt32LE(0);
  const json = JSON.parse(payload.subarray(4, 4 + jsonLen).toString("utf8"));
  return { version, json };
}

function clone(value) {
  return JSON.parse(JSON.stringify(value));
}

function mulberry32(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randomString(next, alphabet, minLen, maxLen) {
  const len = minLen + Math.floor(next() * (maxLen - minLen + 1));
  let out = "";
  for (let i = 0; i < len; i += 1) {
    out += alphabet[Math.floor(next() * alphabet.length)];
  }
  return out;
}

async function runProviderSwitchEnvChild() {
  const addon = createRequire(import.meta.url)(addonPath);
  const root = mkdtempSync(join(tmpdir(), "fx-kernel-env-switch-"));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  const oidc = process.env.VERCEL_OIDC_TOKEN ?? "";
  const gwKey = process.env.AI_GATEWAY_API_KEY ?? "";
  const fx = openCore(addon, { provider: "codex", home, workspaceRoot: workspace }, () => ({
    status: 200,
    body: JSON.stringify({ object: "list", data: [{ id: "native/test-model", type: "language" }] }),
  }));
  try {
    await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
    await fx.result("libfx/new", { sessionId: "env-switch" });
    const answer = await fx.request("session/set_config_option", {
      sessionId: "env-switch",
      configId: "provider",
      value: "gateway",
    });
    for (const call of fx.fetches) {
      const serialized = JSON.stringify(call);
      if (oidc) assert.ok(!serialized.includes(oidc), "provider switch sent VERCEL_OIDC_TOKEN");
      if (gwKey) assert.ok(!serialized.includes(gwKey), "provider switch sent AI_GATEWAY_API_KEY");
    }
    assert.equal(fx.fetches.length, 0, `expected zero fetches on missing gateway apiKey, got ${fx.fetches.length}`);
    assert.ok(answer.error, `expected provider switch to gateway without apiKey to fail, got ${JSON.stringify(answer.result)}`);
    assert.equal(answer.error.code, -32000, `expected authentication_required (-32000), got ${JSON.stringify(answer.error)}`);
  } finally {
    await fx.close();
    rmSync(root, { recursive: true, force: true });
  }
}

if (ENV_MODE === "--provider-switch-env") {
  await runProviderSwitchEnvChild();
  process.exit(0);
}

const addon = createRequire(import.meta.url)(addonPath);
const root = mkdtempSync(join(tmpdir(), "fx-kernel-boundaries-"));
const home = join(root, "home");
const workspace = join(root, "workspace");
const samplePng = join(root, "sample.png");
const missingPng = join(root, "missing.png");
mkdirSync(join(home, ".fx"), { recursive: true });
mkdirSync(workspace, { recursive: true });
writeFileSync(samplePng, PNG_BYTES);

function visionCatalogFetch(replyText) {
  return ({ request }) => {
    if (request.method === "GET") {
      return {
        status: 200,
        body: JSON.stringify({
          object: "list",
          data: [{ id: "native/vision-model", type: "language", tags: ["vision", "file-input"] }],
        }),
      };
    }
    return { status: 200, body: sseText(replyText) };
  };
}

try {
  // 1. Capture a real checkpoint with an inline PNG and a real journal with a turn.
  let savedCheckpoint;
  let savedCheckpointJson;
  let savedCheckpointVersion;
  {
    const fx = openCore(
      addon,
      { apiKey: "kernel-boundary-key", model: "native/vision-model", home, workspaceRoot: workspace },
      visionCatalogFetch("saw inline image"),
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      await fx.result("libfx/new", { sessionId: "capture-ckpt" });
      addon.writeCoreAttachment(fx.core, 1, PNG_BYTES);
      const prompted = await fx.result("session/prompt", {
        sessionId: "capture-ckpt",
        prompt: [
          { type: "text", text: "describe image" },
          { type: "image", mimeType: "image/png", _meta: { fx: { attachment: 1 } } },
        ],
      });
      assert.equal(prompted.stopReason, "end_turn");
      const ckpt = await fx.result("libfx/checkpoint", { sessionId: "capture-ckpt" });
      savedCheckpoint = Buffer.from(addon.takeCoreAttachment(fx.core, ckpt.checkpointAttachment));
      const unpacked = unpackCheckpoint(savedCheckpoint);
      savedCheckpointVersion = unpacked.version;
      savedCheckpointJson = unpacked.json;
      assert.equal(savedCheckpointJson.history[0].user.images.length, 1);
      assert.equal(savedCheckpointJson.history[0].user.images[0].snapshot_path, null);
    } finally {
      await fx.close();
    }
  }

  let savedJournal;
  {
    const fx = openCore(
      addon,
      { apiKey: "kernel-boundary-key", model: "native/vision-model", home, workspaceRoot: workspace },
      visionCatalogFetch("recorded journal"),
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      await fx.result("libfx/new", { sessionId: "capture-journal" });
      await fx.result("libfx/journal_open", { sessionId: "capture-journal" });
      const prompted = await fx.result("session/prompt", {
        sessionId: "capture-journal",
        prompt: [{ type: "text", text: "hello journal" }],
      });
      assert.equal(prompted.stopReason, "end_turn");
      savedJournal = clone(fx.journalEvents);
      assert.ok(savedJournal.some((event) => event.type === "turn_committed"));
    } finally {
      await fx.close();
    }
  }

  // 2. Normal saved inline checkpoint (v2+) and v1 JSON-only inline checkpoint restore and prompt cleanly.
  const v1InlineJson = clone(savedCheckpointJson);
  v1InlineJson.history[0].user.images = [{
    id: 1,
    path: "inline://image-1",
    media_type: "image/png",
    snapshot_path: null,
    snapshot_sha256: PNG_SHA256,
    inline_data: { encoding: "base64", data: PNG_BASE64 },
  }];
  for (const [label, bytes] of [
    ["saved-inline", savedCheckpoint],
    ["v1-inline", packCheckpointV1(v1InlineJson)],
  ]) {
    const fx = openCore(
      addon,
      { apiKey: "kernel-boundary-key", model: "native/vision-model", home, workspaceRoot: workspace },
      visionCatalogFetch("follow-up ok"),
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      await fx.result("libfx/new", { sessionId: `ok-${label}` });
      addon.writeCoreAttachment(fx.core, 1, bytes);
      const restored = await fx.request("libfx/restore", { sessionId: `ok-${label}`, checkpointAttachment: 1 });
      assert.equal(restored.error, undefined, `${label} failed to restore: ${JSON.stringify(restored.error)}`);
      const prompted = await fx.result("session/prompt", {
        sessionId: `ok-${label}`,
        prompt: [{ type: "text", text: "follow up" }],
      });
      assert.equal(prompted.stopReason, "end_turn");
      const chat = fx.fetches.find((call) => call.method === "POST");
      assert.ok(chat && chat.body.includes(PNG_BASE64), `${label} did not preserve inline PNG bytes`);
    } finally {
      await fx.close();
    }
  }

  // 3. `libfx/restore` rejects `snapshot_path` for matching hash, wrong hash, and missing path (v1 and v2+).
  const snapshotCases = [
    ["matching hash", samplePng, PNG_SHA256],
    ["wrong hash", samplePng, WRONG_SHA256],
    ["missing path", missingPng, PNG_SHA256],
  ];
  {
    const fx = openCore(
      addon,
      { apiKey: "kernel-boundary-key", model: "native/vision-model", home, workspaceRoot: workspace },
      visionCatalogFetch("no image"),
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      let seq = 1;
      for (const version of [1, savedCheckpointVersion]) {
        for (const [label, snapPath, digest] of snapshotCases) {
          const sessionId = `reject-ckpt-${seq}`;
          const attachmentId = seq;
          seq += 1;
          await fx.result("libfx/new", { sessionId });
          const modified = clone(savedCheckpointJson);
          modified.history[0].user.images = [{
            id: 1,
            path: "inline://image-1",
            media_type: "image/png",
            snapshot_path: snapPath,
            snapshot_sha256: digest,
          }];
          const bytes = version === 1 ? packCheckpointV1(modified) : packCheckpointV2(modified, [], version);
          addon.writeCoreAttachment(fx.core, attachmentId, bytes);
          const restored = await fx.request("libfx/restore", { sessionId, checkpointAttachment: attachmentId });
          assert.ok(restored.error, `v${version} restore accepted snapshot_path (${label})`);
          assert.equal(restored.error.code, -32602, `v${version} restore (${label}) unexpected error: ${JSON.stringify(restored.error)}`);
          if (label === "matching hash") {
            const before = fx.fetches.length;
            const prompted = await fx.result("session/prompt", {
              sessionId,
              prompt: [{ type: "text", text: "after rejected restore" }],
            });
            assert.equal(prompted.stopReason, "end_turn");
            const sent = fx.fetches.slice(before).filter((call) => call.method === "POST");
            assert.equal(sent.length, 1);
            assert.ok(!sent[0].body.includes(PNG_BASE64), `v${version} prompt included PNG from rejected snapshot_path`);
          }
        }
      }

      // 4. `libfx/journal_open` accepts the normal journal and rejects `snapshot_path` in committed and progress events.
      await fx.result("libfx/new", { sessionId: "journal-ok" });
      addon.writeCoreAttachment(fx.core, 100, Buffer.from(JSON.stringify(savedJournal)));
      const openedOk = await fx.request("libfx/journal_open", { sessionId: "journal-ok", journalAttachment: 100 });
      assert.equal(openedOk.error, undefined, `normal journal failed: ${JSON.stringify(openedOk.error)}`);
      assert.equal(openedOk.result.turns, 1);

      let jSeq = 101;
      for (const [label, snapPath, digest] of snapshotCases) {
        const modified = clone(savedJournal);
        const committed = modified.find((event) => event.type === "turn_committed");
        committed.data.user.images = [{
          id: 1,
          path: "inline://image-1",
          media_type: "image/png",
          snapshot_path: snapPath,
          snapshot_sha256: digest,
        }];
        await fx.result("libfx/new", { sessionId: `journal-bad-${jSeq}` });
        addon.writeCoreAttachment(fx.core, jSeq, Buffer.from(JSON.stringify(modified)));
        const opened = await fx.request("libfx/journal_open", { sessionId: `journal-bad-${jSeq}`, journalAttachment: jSeq });
        assert.ok(opened.error, `journal_open accepted committed snapshot_path (${label})`);
        assert.equal(opened.error.code, -32602, `journal_open (${label}) unexpected error: ${JSON.stringify(opened.error)}`);
        jSeq += 1;
      }

      const firstProgressIndex = savedJournal.findIndex((event) => event.type === "turn_progress" && event.data !== null);
      if (firstProgressIndex !== -1) {
        const progressOnly = clone(savedJournal.slice(0, firstProgressIndex + 1));
        progressOnly[firstProgressIndex].data.user.images = [{
          id: 1,
          path: "inline://image-1",
          media_type: "image/png",
          snapshot_path: samplePng,
          snapshot_sha256: PNG_SHA256,
        }];
        await fx.result("libfx/new", { sessionId: "journal-bad-progress" });
        addon.writeCoreAttachment(fx.core, 200, Buffer.from(JSON.stringify(progressOnly)));
        const opened = await fx.request("libfx/journal_open", { sessionId: "journal-bad-progress", journalAttachment: 200 });
        assert.ok(opened.error, "journal_open accepted turn_progress snapshot_path");
        assert.equal(opened.error.code, -32602);
      }

      // 5. Fixed-seed fuzz loop of random malformed/absolute `snapshot_path` values in `libfx/restore`.
      const next = mulberry32(0x5a17c0de);
      const alphabet = "abcxyz0123456789/.-_ \t\"'\\:?*\x00é";
      for (let i = 0; i < 64; i += 1) {
        const kind = Math.floor(next() * 9);
        let value;
        if (kind === 0) value = `/${randomString(next, alphabet, 0, 48)}`;
        else if (kind === 1) value = `../${randomString(next, alphabet, 1, 32)}`;
        else if (kind === 2) value = "";
        else if (kind === 3) value = `${samplePng}${randomString(next, "/\x00 .", 0, 4)}`;
        else if (kind === 4) value = { encoding: "base64", data: Buffer.from(samplePng).toString("base64") };
        else if (kind === 5) value = { encoding: "base64", data: "not!valid!base64" };
        else if (kind === 6) value = Math.floor(next() * 1000) - 500;
        else if (kind === 7) value = next() < 0.5;
        else value = [samplePng, randomString(next, alphabet, 0, 8)];

        const digestChoice = Math.floor(next() * 3);
        const digest = digestChoice === 0 ? PNG_SHA256 : digestChoice === 1 ? WRONG_SHA256 : null;
        const modified = clone(savedCheckpointJson);
        modified.history[0].user.images = [{
          id: 1,
          path: "inline://image-1",
          media_type: "image/png",
          snapshot_path: value,
          snapshot_sha256: digest,
        }];
        const version = i % 2 === 0 ? 1 : savedCheckpointVersion;
        const bytes = version === 1 ? packCheckpointV1(modified) : packCheckpointV2(modified, [], version);
        const attId = 1000 + i;
        await fx.result("libfx/new", { sessionId: `fuzz-${i}` });
        addon.writeCoreAttachment(fx.core, attId, bytes);
        const restored = await fx.request("libfx/restore", { sessionId: `fuzz-${i}`, checkpointAttachment: attId });
        assert.ok(restored.error, `fuzz #${i} accepted snapshot_path=${JSON.stringify(value)}`);
        assert.equal(restored.error.code, -32602, `fuzz #${i} unexpected error: ${JSON.stringify(restored.error)}`);
      }
    } finally {
      await fx.close();
    }
  }

  // 6. `session/set_config_option` switching `codex` -> `gateway` without `apiKey` ignores ambient tokens.
  const baseEnv = { ...process.env };
  delete baseEnv.VERCEL_OIDC_TOKEN;
  delete baseEnv.AI_GATEWAY_API_KEY;
  for (const [label, extraEnv] of [
    ["oidc only", { VERCEL_OIDC_TOKEN: "ambient-oidc-placeholder" }],
    ["gateway key only", { AI_GATEWAY_API_KEY: "ambient-gateway-placeholder" }],
    ["both set", { VERCEL_OIDC_TOKEN: "ambient-oidc-placeholder", AI_GATEWAY_API_KEY: "ambient-gateway-placeholder" }],
  ]) {
    const child = spawnSync(process.execPath, [scriptPath, addonPath, "--provider-switch-env"], {
      env: { ...baseEnv, ...extraEnv },
      encoding: "utf8",
      timeout: STEP_MS,
    });
    assert.equal(child.status, 0, `provider switch env check (${label}) failed: ${child.stderr || child.stdout}`);
  }

  // 7. `session/set_config_option` switching providers skips `models.*` from home and workspace settings files.
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ models: { gateway: "settings/home-gateway", codex: "gpt-5.6-home" } }),
  );
  writeFileSync(
    join(workspace, ".fx.json"),
    JSON.stringify({ models: { gateway: "settings/workspace-gateway", codex: "gpt-5.6-workspace" } }),
  );

  // 7a. `codex` (with explicit `apiKey`) -> `gateway` picks first catalog model and uses explicit key.
  {
    const fx = openCore(
      addon,
      { provider: "codex", apiKey: "explicit-gateway-key", home, workspaceRoot: workspace },
      ({ request, headers }) => {
        if (request.method === "GET") {
          const auth = headers.find((header) => header.name.toLowerCase() === "authorization")?.value ?? "";
          assert.equal(auth, "Bearer explicit-gateway-key");
          return {
            status: 200,
            body: JSON.stringify({
              object: "list",
              data: [
                { id: "catalog/first-gateway", type: "language" },
                { id: "settings/home-gateway", type: "language" },
                { id: "settings/workspace-gateway", type: "language" },
              ],
            }),
          };
        }
        return { status: 200, body: sseText("switched ok") };
      },
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      const { sessionId } = await fx.result("session/new", { cwd: workspace, mcpServers: [] });
      const switched = await fx.result("session/set_config_option", {
        sessionId,
        configId: "provider",
        value: "gateway",
      });
      const modelOption = switched.configOptions.find((option) => option.id === "model");
      assert.equal(modelOption?.currentValue, "catalog/first-gateway");
      const prompted = await fx.result("session/prompt", {
        sessionId,
        prompt: [{ type: "text", text: "ping" }],
      });
      assert.equal(prompted.stopReason, "end_turn");
    } finally {
      await fx.close();
    }
  }

  // 7b. `gateway` -> `codex` skips `models.codex` from home and workspace settings files.
  {
    const fx = openCore(
      addon,
      { apiKey: "explicit-gateway-key", model: "catalog/first-gateway", home, workspaceRoot: workspace },
      ({ request }) => {
        if (request.method === "GET") {
          return {
            status: 200,
            body: JSON.stringify({
              models: [
                { slug: "gpt-6.1-sol", visibility: "list", supported_in_api: true, priority: 1, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
                { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, priority: 2, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
                { slug: "gpt-5.6-home", visibility: "list", supported_in_api: true, priority: 3, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
                { slug: "gpt-5.6-workspace", visibility: "list", supported_in_api: true, priority: 4, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
              ],
            }),
          };
        }
        return { status: 200, body: sseText("unexpected") };
      },
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      const { sessionId } = await fx.result("session/new", { cwd: workspace, mcpServers: [] });
      const switched = await fx.result("session/set_config_option", {
        sessionId,
        configId: "provider",
        value: "codex",
      });
      const modelOption = switched.configOptions.find((option) => option.id === "model");
      assert.equal(modelOption?.currentValue, "gpt-6.1-sol");
    } finally {
      await fx.close();
    }
  }

  // 7c. Malformed settings files do not interfere with provider switch either.
  writeFileSync(join(home, ".fx", "settings.json"), "{invalid json");
  writeFileSync(join(workspace, ".fx.json"), "{invalid json");
  {
    const fx = openCore(
      addon,
      { provider: "codex", apiKey: "explicit-gateway-key", home, workspaceRoot: workspace },
      () => ({
        status: 200,
        body: JSON.stringify({ object: "list", data: [{ id: "catalog/first-gateway", type: "language" }] }),
      }),
    );
    try {
      await fx.result("initialize", { protocolVersion: 1, clientCapabilities: {} });
      const { sessionId } = await fx.result("session/new", { cwd: workspace, mcpServers: [] });
      const switched = await fx.result("session/set_config_option", {
        sessionId,
        configId: "provider",
        value: "gateway",
      });
      const modelOption = switched.configOptions.find((option) => option.id === "model");
      assert.equal(modelOption?.currentValue, "catalog/first-gateway");
    } finally {
      await fx.close();
    }
  }
} finally {
  rmSync(root, { recursive: true, force: true });
}
console.log("native core kernel boundaries passed: snapshot_path rejected, inline checkpoints preserved, and provider switch isolated from env and settings");
