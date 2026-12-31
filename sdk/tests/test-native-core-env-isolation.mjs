#!/usr/bin/env node
// The native addon keeps its environment empty instead of reading the host
// process environment. Host variables for endpoint overrides or durable-write
// exits must not change request URLs or terminate the process, and changing or
// removing process.env entries concurrently while native cores run prompts must
// keep every emitted fetch record valid and on its canonical endpoint.
//
//   node sdk/tests/test-native-core-env-isolation.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { Socket } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { SHARE_ENV, Worker } from "node:worker_threads";

const scriptPath = fileURLToPath(import.meta.url);
const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultAddon = resolve(scriptDir, "../../zig-out/lib/libfx.node");
const MODES = ["overrides", "durable", "toggle", "fuzz"];
const addonPath = resolve(process.argv[2] && !MODES.includes(process.argv[2]) ? process.argv[2] : defaultAddon);
const mode = process.argv.at(-1);

const pins = readFileSync(resolve(scriptDir, "../../src/core/gateway/provider_versions.zig"), "utf8");
const codexClientVersion = pins.match(/pub const codex_client_version = "(\d+\.\d+\.\d+)";/)[1];

const CODEX_MODELS_URL = `https://chatgpt.com/backend-api/codex/models?client_version=${codexClientVersion}`;
const CODEX_RESPONSES_URL = "https://chatgpt.com/backend-api/codex/responses";
const GROK_MODELS_URL = "https://cli-chat-proxy.grok.com/v1/models";
const GROK_MODALITIES_URL = "https://api.x.ai/v1/language-models";
const GROK_RESPONSES_URL = "https://cli-chat-proxy.grok.com/v1/responses";
const GOOGLE_INTERACTIONS_URL = "https://generativelanguage.googleapis.com/v1beta/interactions";
const GATEWAY_MODELS_URL = "https://ai-gateway.vercel.sh/coding-agent/v1/models";
const GATEWAY_CHAT_URL = "http://127.0.0.1:9/chat";

const OVERRIDE_ENV = {
  FX_TEST_OPENAI_CODEX_MODELS_URL: "http://127.0.0.1:41001/models",
  FX_TEST_OPENAI_CODEX_RESPONSES_URL: "http://127.0.0.1:41002/responses",
  FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:41003",
  FX_TEST_XAI_GROK_RESPONSES_URL: "http://127.0.0.1:41004/responses",
  FX_TEST_XAI_GROK_MODELS_URL: "http://127.0.0.1:41005/models",
  FX_TEST_XAI_GROK_MODALITIES_URL: "http://127.0.0.1:41006/modalities",
  FX_TEST_FAIL_ON_DURABLE_MUTATION: "1",
  FX_PROVIDER: "grok",
};

const CODEX_MODELS_BODY = JSON.stringify({
  models: [{
    slug: "gpt-6.1-sol",
    visibility: "list",
    supported_in_api: true,
    priority: 1,
    supported_reasoning_levels: [{ effort: "low" }],
    additional_speed_tiers: [],
    input_modalities: ["text"],
    context_window: 272000,
  }],
});
const RESPONSES_SSE =
  'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message"}}\n\n' +
  'data: {"type":"response.output_text.delta","output_index":0,"delta":"ok"}\n\n' +
  'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":1,"output_tokens":1}}}\n\n';
const GROK_MODELS_BODY = JSON.stringify({
  data: [{
    id: "grok-4.5",
    model: "grok-4.5",
    api_backend: "responses",
    context_window: 500000,
    supports_reasoning_effort: true,
    reasoning_efforts: [{ value: "low" }],
  }],
});
const GROK_MODALITIES_BODY = JSON.stringify({
  models: [{ id: "grok-4.5", input_modalities: ["text"], output_modalities: ["text"] }],
});
const GOOGLE_SSE =
  'event: interaction.created\ndata: {"event_type":"interaction.created","interaction":{"id":"int_1","status":"in_progress","object":"interaction","model":"gemini-4-hydrogen"}}\n\n' +
  'event: step.start\ndata: {"event_type":"step.start","index":0,"step":{"type":"model_output"}}\n\n' +
  'event: step.delta\ndata: {"event_type":"step.delta","index":0,"delta":{"type":"text","text":"ok"}}\n\n' +
  'event: step.stop\ndata: {"event_type":"step.stop","index":0}\n\n' +
  'event: interaction.completed\ndata: {"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_input_tokens":1,"total_output_tokens":1}}}\n\n' +
  "event: done\ndata: [DONE]\n\n";
const GATEWAY_MODELS_BODY = JSON.stringify({
  object: "list",
  data: [{ id: "native/test-model", type: "language" }],
});
const GATEWAY_SSE =
  'data: {"type":"text-delta","delta":"ok"}\n\n' +
  'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n' +
  "data: [DONE]\n\n";

const STEP_MS = 10_000;
const FUZZ_SEED = 0x51a7f00d;

function fallbackBodyFor(provider, method, url) {
  if (provider === "codex") return method === "GET" ? CODEX_MODELS_BODY : RESPONSES_SSE;
  if (provider === "grok") {
    if (method === "GET") return String(url).includes("modalit") || String(url).includes("language-models") ? GROK_MODALITIES_BODY : GROK_MODELS_BODY;
    return RESPONSES_SSE;
  }
  if (provider === "google") return GOOGLE_SSE;
  return method === "GET" ? GATEWAY_MODELS_BODY : GATEWAY_SSE;
}

function responseBodyFor(provider, url, method) {
  if (provider === "codex") {
    if (url === CODEX_MODELS_URL && method === "GET") return { status: 200, body: CODEX_MODELS_BODY };
    if (url === CODEX_RESPONSES_URL && method === "POST") return { status: 200, body: RESPONSES_SSE };
  } else if (provider === "grok") {
    if (url === GROK_MODELS_URL && method === "GET") return { status: 200, body: GROK_MODELS_BODY };
    if (url === GROK_MODALITIES_URL && method === "GET") return { status: 200, body: GROK_MODALITIES_BODY };
    if (url === GROK_RESPONSES_URL && method === "POST") return { status: 200, body: RESPONSES_SSE };
  } else if (provider === "google") {
    if (url === GOOGLE_INTERACTIONS_URL && method === "POST") return { status: 200, body: GOOGLE_SSE };
  } else if (provider === "gateway") {
    if (url === GATEWAY_MODELS_URL && method === "GET") return { status: 200, body: GATEWAY_MODELS_BODY };
    if (url === GATEWAY_CHAT_URL && method === "POST") return { status: 200, body: GATEWAY_SSE };
  }
  return null;
}

function coreOptionsFor(provider, home, workspace) {
  if (provider === "codex") {
    return { provider: "codex", model: "gpt-6.1-sol", effort: "low", home, workspaceRoot: workspace };
  }
  if (provider === "grok") {
    return { provider: "grok", model: "grok-4.5", effort: "low", home, workspaceRoot: workspace };
  }
  if (provider === "google") {
    return { provider: "google", model: "gemini-4-hydrogen", home, workspaceRoot: workspace };
  }
  return {
    apiKey: "env-isolation-key",
    model: "native/test-model",
    home,
    workspaceRoot: workspace,
    gatewayChatUrl: GATEWAY_CHAT_URL,
  };
}

async function runCoreTurn(addon, provider, home, workspace, sessionId, useAcpSession = false) {
  const core = addon.createCore(coreOptionsFor(provider, home, workspace));
  let nextId = 1;
  let buffered = "";
  const answers = new Map();
  const waiters = new Set();
  const seen = [];
  const errors = [];

  let parseFailed = false;
  let streamEnded = false;

  const send = (message) => addon.writeCore(core, Buffer.from(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`));
  const pump = () => {
    for (let chunk = addon.drainCore(core); chunk.length > 0; chunk = addon.drainCore(core)) {
      buffered += chunk.toString("utf8");
    }
    const lines = buffered.split("\n");
    buffered = lines.pop();
    for (const line of lines) {
      if (!line) continue;
      let message;
      try {
        message = JSON.parse(line);
      } catch (error) {
        errors.push(`invalid ACP JSON: ${error.message}`);
        parseFailed = true;
        continue;
      }
      if (message.method === undefined && message.id !== undefined) answers.set(message.id, message);
    }
    for (let taken = addon.takeCoreFetch(core); taken; taken = addon.takeCoreFetch(core)) {
      const raw = taken.request.toString("utf8");
      let request;
      try {
        request = JSON.parse(raw);
      } catch (error) {
        errors.push(`invalid fetch JSON: ${error.message}: ${JSON.stringify(raw)}`);
        parseFailed = true;
        addon.abortCoreFetch(core);
        continue;
      }
      const method = String(request.method ?? "GET").toUpperCase();
      const url = request.url;
      if (typeof url !== "string" || url.length === 0) {
        errors.push(`missing fetch URL in ${raw}`);
      } else {
        seen.push(`${method} ${url}`);
      }
      const reply = responseBodyFor(provider, url, method);
      if (!reply) {
        errors.push(`${provider}: unexpected ${method} ${url}`);
        // Reply with a valid shape instead of a 5xx so the turn finishes
        // without waiting on retry backoff while keeping the failure recorded.
        addon.startCoreFetchResponse(core, request.handle, 200);
        addon.pushCoreFetchResponse(core, request.handle, Buffer.from(fallbackBodyFor(provider, method, url)));
        addon.finishCoreFetch(core, request.handle);
      } else {
        addon.startCoreFetchResponse(core, request.handle, reply.status);
        addon.pushCoreFetchResponse(core, request.handle, Buffer.from(reply.body));
        addon.finishCoreFetch(core, request.handle);
      }
    }
    for (const waiter of waiters) waiter();
  };

  const readyFd = addon.takeCoreReadyFd(core);
  const readySocket = new Socket({ fd: readyFd, readable: true, writable: false });
  const readyClosed = once(readySocket, "close");
  readySocket.on("data", pump);
  readySocket.on("end", () => {
    streamEnded = true;
    pump();
  });
  readySocket.on("close", () => {
    streamEnded = true;
    for (const waiter of waiters) waiter();
  });
  if (readySocket.pending) readySocket.connect({ fd: readyFd });

  const call = (method, params) => new Promise((resolveAnswer, rejectAnswer) => {
    const id = nextId++;
    const deadline = AbortSignal.timeout(STEP_MS);
    const settle = () => {
      waiters.delete(check);
      deadline.removeEventListener("abort", expire);
    };
    const check = () => {
      if (answers.has(id)) {
        settle();
        resolveAnswer(answers.get(id));
      } else if (parseFailed || streamEnded) {
        settle();
        resolveAnswer({ error: { message: parseFailed ? "aborted after invalid JSON" : "ready socket closed before reply" } });
      }
    };
    const expire = () => {
      settle();
      rejectAnswer(new Error(`${provider}: timed out waiting for ${method}; seen=${JSON.stringify(seen)}; errors=${JSON.stringify(errors)}`));
    };
    waiters.add(check);
    deadline.addEventListener("abort", expire, { once: true });
    send({ id, method, params });
    pump();
  });

  try {
    const init = await call("initialize", { protocolVersion: 1, clientCapabilities: {} });
    if (init.error) {
      errors.push(`${provider}: initialize failed: ${JSON.stringify(init.error)}`);
      return { seen, errors };
    }
    let activeSessionId = sessionId;
    if (useAcpSession) {
      const created = await call("session/new", { cwd: workspace, mcpServers: [] });
      if (created.error) {
        errors.push(`${provider}: session/new failed: ${JSON.stringify(created.error)}`);
        return { seen, errors };
      }
      activeSessionId = created.result.sessionId;
    } else {
      const created = await call("libfx/new", { sessionId });
      if (created.error) {
        errors.push(`${provider}: libfx/new failed: ${JSON.stringify(created.error)}`);
        return { seen, errors };
      }
    }
    const prompt = await call("session/prompt", {
      sessionId: activeSessionId,
      prompt: [{ type: "text", text: "say ok" }],
    });
    if (prompt.error) {
      errors.push(`${provider}: session/prompt failed: ${JSON.stringify(prompt.error)}`);
    } else if (prompt.result?.stopReason !== "end_turn") {
      errors.push(`${provider}: unexpected stopReason ${JSON.stringify(prompt.result)}`);
    }
    return { seen, errors };
  } finally {
    addon.closeCore(core);
    addon.destroyCore(core);
    readySocket.destroy();
    await readyClosed;
  }
}

async function startEnvMutator(workerSource, workerData) {
  const stopBuffer = new SharedArrayBuffer(4);
  const stopFlag = new Int32Array(stopBuffer);
  const worker = new Worker(workerSource, {
    eval: true,
    env: SHARE_ENV,
    workerData: { ...workerData, stopBuffer },
  });
  let iterations = 0;
  let workerError = null;
  worker.on("error", (error) => { workerError = error; });
  const exitPromise = once(worker, "exit");
  const [ready] = await once(worker, "message");
  assert.equal(ready, "ready");
  worker.on("message", (message) => {
    if (message && typeof message.iterations === "number") iterations = message.iterations;
  });
  return async () => {
    Atomics.store(stopFlag, 0, 1);
    const [code] = await exitPromise;
    if (workerError) throw workerError;
    assert.equal(code, 0, `environment mutator worker exited ${code}`);
    assert.ok(iterations > 0, "environment mutator worker ran zero iterations");
    return iterations;
  };
}

function makeTempDirs(prefix) {
  const root = mkdtempSync(join(tmpdir(), prefix));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  return { root, home, workspace };
}

if (mode === "overrides") {
  const addon = createRequire(import.meta.url)(addonPath);
  const { createFxEngine } = await import("../node.js");
  const dirs = makeTempDirs("libfx-env-iso-ov-");
  try {
    const failures = [];
    const expected = [
      ["codex", [`GET ${CODEX_MODELS_URL}`, `POST ${CODEX_RESPONSES_URL}`], false],
      ["google", [`POST ${GOOGLE_INTERACTIONS_URL}`], false],
      ["grok", [`GET ${GROK_MODELS_URL}`, `GET ${GROK_MODALITIES_URL}`, `POST ${GROK_RESPONSES_URL}`], false],
      ["gateway", [`POST ${GATEWAY_CHAT_URL}`], true],
    ];
    for (const [provider, required, useAcpSession] of expected) {
      const outcome = await runCoreTurn(addon, provider, dirs.home, dirs.workspace, `iso-${provider}`, useAcpSession);
      failures.push(...outcome.errors);
      for (const entry of required) {
        if (!outcome.seen.includes(entry)) {
          failures.push(`${provider}: expected ${entry}, saw ${JSON.stringify(outcome.seen)}`);
        }
      }
    }

    const engineSeen = [];
    const engine = await createFxEngine({
      nativeAddon: addonPath,
      backend: "native",
      provider: "google",
      model: "gemini-4-hydrogen",
      home: dirs.home,
      workspaceRoot: dirs.workspace,
      credentials: () => ({ apiKey: "iso-google-key" }),
      fetch: async (input, init = {}) => {
        const url = String(input?.url ?? input);
        const method = String(init.method ?? "GET").toUpperCase();
        engineSeen.push(`${method} ${url}`);
        if (url === GOOGLE_INTERACTIONS_URL && method === "POST") {
          return new Response(GOOGLE_SSE, { status: 200, headers: { "content-type": "text/event-stream" } });
        }
        return new Response("unexpected", { status: 400 });
      },
    });
    try {
      const turn = engine.prompt("say ok");
      for await (const _ of turn) {}
      assert.equal((await turn.result).stopReason, "end_turn");
    } catch (error) {
      failures.push(`engine google failed: ${error.message}`);
    } finally {
      await engine.close();
    }
    if (!engineSeen.includes(`POST ${GOOGLE_INTERACTIONS_URL}`) || engineSeen.some((entry) => entry.includes("127.0.0.1"))) {
      failures.push(`engine google: saw ${JSON.stringify(engineSeen)}`);
    }

    assert.deepEqual(failures, [], failures.join("\n"));
  } finally {
    rmSync(dirs.root, { recursive: true, force: true });
  }
  process.exit(0);
}

if (mode === "durable") {
  const addon = createRequire(import.meta.url)(addonPath);
  const dirs = makeTempDirs("libfx-env-iso-du-");
  try {
    const outcome = await runCoreTurn(addon, "gateway", dirs.home, dirs.workspace, "iso-durable", true);
    assert.deepEqual(outcome.errors, [], outcome.errors.join("\n"));
    assert.ok(outcome.seen.includes(`POST ${GATEWAY_CHAT_URL}`), `expected POST ${GATEWAY_CHAT_URL}, saw ${JSON.stringify(outcome.seen)}`);
  } finally {
    rmSync(dirs.root, { recursive: true, force: true });
  }
  process.exit(0);
}

if (mode === "toggle") {
  const modelsA = "http://127.0.0.1:41111/models-a";
  const modelsB = "http://127.0.0.1:42222/models-b";
  const replyA = "http://127.0.0.1:41111/reply-aa";
  const replyB = "http://127.0.0.1:42222/reply-bb";
  assert.equal(modelsA.length, modelsB.length);
  assert.equal(replyA.length, replyB.length);

  // Resolve addon and temporary paths before the shared-environment worker starts mutating.
  const addon = createRequire(import.meta.url)(addonPath);
  const dirs = makeTempDirs("libfx-env-iso-tg-");
  const stopMutator = await startEnvMutator(`
    const { parentPort, workerData } = require("node:worker_threads");
    const stop = new Int32Array(workerData.stopBuffer);
    const { modelsA, modelsB, replyA, replyB } = workerData;
    let iterations = 0;
    parentPort.postMessage("ready");
    while (Atomics.load(stop, 0) === 0) {
      const phase = iterations % 3;
      if (phase === 0) {
        process.env.FX_TEST_OPENAI_CODEX_MODELS_URL = modelsA;
        process.env.FX_TEST_OPENAI_CODEX_RESPONSES_URL = replyA;
      } else if (phase === 1) {
        process.env.FX_TEST_OPENAI_CODEX_MODELS_URL = modelsB;
        process.env.FX_TEST_OPENAI_CODEX_RESPONSES_URL = replyB;
      } else {
        delete process.env.FX_TEST_OPENAI_CODEX_MODELS_URL;
        delete process.env.FX_TEST_OPENAI_CODEX_RESPONSES_URL;
      }
      iterations += 1;
    }
    delete process.env.FX_TEST_OPENAI_CODEX_MODELS_URL;
    delete process.env.FX_TEST_OPENAI_CODEX_RESPONSES_URL;
    parentPort.postMessage({ iterations });
  `, { modelsA, modelsB, replyA, replyB });

  const failures = [];
  let iterations = 0;
  try {
    await Promise.all(Array.from({ length: 4 }, async (_, lane) => {
      for (let round = 0; round < 6; round += 1) {
        const outcome = await runCoreTurn(addon, "codex", dirs.home, dirs.workspace, `tg-${lane}-${round}`);
        failures.push(...outcome.errors);
        if (!outcome.seen.includes(`GET ${CODEX_MODELS_URL}`) || !outcome.seen.includes(`POST ${CODEX_RESPONSES_URL}`)) {
          failures.push(`lane ${lane} round ${round}: saw ${JSON.stringify(outcome.seen)}`);
        }
      }
    }));
  } finally {
    iterations = await stopMutator();
    rmSync(dirs.root, { recursive: true, force: true });
  }
  assert.deepEqual(failures, [], `after ${iterations} toggles:\n${failures.slice(0, 10).join("\n")}`);
  process.exit(0);
}

if (mode === "fuzz") {
  const addon = createRequire(import.meta.url)(addonPath);
  const dirs = makeTempDirs("libfx-env-iso-fz-");
  const watchedKeys = Object.keys(OVERRIDE_ENV).concat(["FX_MODEL"]);
  const stopMutator = await startEnvMutator(`
    const { parentPort, workerData } = require("node:worker_threads");
    const stop = new Int32Array(workerData.stopBuffer);
    const watched = workerData.watchedKeys;
    const churnCount = 256;
    const churnKeys = Array.from({ length: churnCount }, (_, i) => "LIBFX_ENV_CHURN_" + i);
    let state = workerData.seed >>> 0;
    const next = () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0);
    };
    const alpha = "abcdefghijklmnopqrstuvwxyz0123456789-._:/";
    let iterations = 0;
    parentPort.postMessage("ready");
    while (Atomics.load(stop, 0) === 0) {
      const pick = next();
      const key = (pick & 1) === 0 ? watched[next() % watched.length] : churnKeys[next() % churnCount];
      const op = next() % 5;
      if (op === 0) {
        delete process.env[key];
      } else if (op === 1) {
        const port = 40000 + (next() % 10000);
        process.env[key] = "http://127.0.0.1:" + port + "/p" + (next() % 10);
      } else if (op === 2) {
        process.env[key] = (next() & 1) === 0 ? "1" : "";
      } else {
        const len = 1 + (next() % 256);
        const ch = alpha[next() % alpha.length];
        process.env[key] = ch.repeat(len);
      }
      iterations += 1;
    }
    for (const key of watched) delete process.env[key];
    for (const key of churnKeys) delete process.env[key];
    parentPort.postMessage({ iterations });
  `, { seed: FUZZ_SEED, watchedKeys });

  const providers = ["codex", "grok", "google", "gateway"];
  let seedState = FUZZ_SEED ^ 0x9e3779b9;
  const nextInt = () => {
    seedState = (seedState + 0x6d2b79f5) >>> 0;
    let t = Math.imul(seedState ^ (seedState >>> 15), 1 | seedState);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return (t ^ (t >>> 14)) >>> 0;
  };
  const schedule = Array.from({ length: 4 }, () =>
    Array.from({ length: 6 }, () => providers[nextInt() % providers.length]));

  const failures = [];
  let iterations = 0;
  try {
    await Promise.all(schedule.map(async (laneProviders, lane) => {
      for (let round = 0; round < laneProviders.length; round += 1) {
        const provider = laneProviders[round];
        const outcome = await runCoreTurn(addon, provider, dirs.home, dirs.workspace, `fz-${lane}-${round}`);
        failures.push(...outcome.errors);
      }
    }));
  } finally {
    iterations = await stopMutator();
    rmSync(dirs.root, { recursive: true, force: true });
  }
  assert.deepEqual(failures, [], `seed ${FUZZ_SEED} after ${iterations} mutations:\n${failures.slice(0, 10).join("\n")}`);
  process.exit(0);
}

function runChild(childMode, extraEnv = {}) {
  const childHome = mkdtempSync(join(tmpdir(), `libfx-env-iso-home-${childMode}-`));
  try {
    const result = spawnSync(process.execPath, [scriptPath, addonPath, childMode], {
      encoding: "utf8",
      env: { PATH: process.env.PATH ?? "", HOME: childHome, ...extraEnv },
      timeout: 25_000,
    });
    assert.equal(result.error, undefined, `${childMode}: spawn failed: ${result.error?.message}`);
    assert.equal(result.signal, null, `${childMode}: exited on signal ${result.signal}\n${result.stderr}`);
    assert.equal(result.status, 0, `${childMode}: exit ${result.status}\n${result.stderr}`);
  } finally {
    rmSync(childHome, { recursive: true, force: true });
  }
}

const { FX_TEST_FAIL_ON_DURABLE_MUTATION: durableExitValue, ...overrideUrlEnv } = OVERRIDE_ENV;
runChild("overrides", overrideUrlEnv);
runChild("durable", { FX_TEST_FAIL_ON_DURABLE_MUTATION: durableExitValue });
runChild("toggle");
runChild("fuzz");
console.log("native environment isolation passed: overrides ignored, concurrent toggles and seeded churn stayed on canonical endpoints");
