#!/usr/bin/env node
// Journaled turns on every provider persist a turn_progress barrier before the
// first model POST reaches fetch, stay resumable if the host stops before any
// response arrives, and honor yieldAt before a follow-up tool step. No network:
// every request is answered here.
//
//   node sdk/tests/test-native-core-nongateway-checkpoint.mjs [libfx.node]
import { strict as assert } from "node:assert";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxEngine, FxFencedError } from "../node.js";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const nativeAddon = resolve(process.argv[2] || resolve(scriptDir, "../../zig-out/lib/libfx.node"));
const decodeRecord = (data) => JSON.parse(new TextDecoder().decode(data)).events;
const event = (value) => `data: ${JSON.stringify(value)}\n\n`;
const namedSse = (...frames) => frames.map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`).join("");
const yieldTick = () => new Promise((done) => setImmediate(() => setImmediate(done)));

const accountId = "acct-checkpoint-fixture";
function codexJwt() {
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return `${part({ alg: "none" })}.${part({
    exp: Math.floor(Date.now() / 1000) + 86400,
    "https://api.openai.com/auth": { chatgpt_account_id: accountId },
  })}.sig`;
}

const responsesProtocol = {
  sawToolOutput: (payload) => JSON.stringify(payload.input).includes("function_call_output"),
  bodyText: (payload) => JSON.stringify(payload.input),
  textReply: (text) =>
    event({ type: "response.output_item.added", output_index: 0, item: { type: "message" } }) +
    event({ type: "response.output_text.delta", output_index: 0, delta: text }) +
    event({ type: "response.completed", response: { status: "completed", usage: { input_tokens: 5, output_tokens: 2 } } }),
  lookupCall:
    event({ type: "response.output_item.added", output_index: 0, item: { type: "function_call", call_id: "call_lookup", name: "lookup" } }) +
    event({ type: "response.function_call_arguments.delta", output_index: 0, delta: JSON.stringify({ key: "order-7" }) }) +
    event({ type: "response.completed", response: { status: "completed", usage: { input_tokens: 5, output_tokens: 2 } } }),
};

const googleProtocol = {
  sawToolOutput: (payload) => JSON.stringify(payload.input).includes("function_result"),
  bodyText: (payload) => JSON.stringify(payload.input),
  textReply: (text) => namedSse(
    ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_1", status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" } }],
    ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
    ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_1", status: "completed", usage: { total_input_tokens: 5, total_output_tokens: 2 } } }],
    ["done", "[DONE]"],
  ),
  lookupCall: namedSse(
    ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_1", status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" } }],
    ["step.start", { event_type: "step.start", index: 0, step: { type: "function_call", id: "call_lookup", name: "lookup", arguments: { key: "order-7" } } }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_1", status: "requires_action", usage: { total_input_tokens: 5, total_output_tokens: 2 } } }],
    ["done", "[DONE]"],
  ),
};

const chatProtocol = {
  sawToolOutput: (payload) => payload.messages.some((message) => message.role === "tool"),
  bodyText: (payload) => JSON.stringify(payload.messages),
  textReply: (text) =>
    event({ choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] }) +
    event({ choices: [{ index: 0, delta: {}, finish_reason: "stop" }] }) +
    "data: [DONE]\n\n",
  lookupCall:
    event({ choices: [{ index: 0, delta: { role: "assistant", tool_calls: [{ index: 0, id: "call_lookup", type: "function", function: { name: "lookup", arguments: JSON.stringify({ key: "order-7" }) } }] }, finish_reason: null }] }) +
    event({ choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] }) +
    "data: [DONE]\n\n",
};

const gatewayChatUrl = "http://127.0.0.1:9/chat";
const gatewayProtocol = {
  sawToolOutput: (payload) => JSON.stringify(payload.prompt).includes("tool-result"),
  bodyText: (payload) => JSON.stringify(payload.prompt),
  textReply: (text) =>
    event({ type: "text-delta", id: "answer", delta: text }) +
    event({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 2 } } }) +
    "data: [DONE]\n\n",
  lookupCall:
    event({ type: "tool-call", toolCallId: "call_lookup", toolName: "lookup", input: { key: "order-7" } }) +
    event({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 5 }, outputTokens: { total: 2 } } }) +
    "data: [DONE]\n\n",
};

const providers = {
  gateway: {
    protocol: gatewayProtocol,
    replyUrl: gatewayChatUrl,
    engineOptions: () => ({ apiKey: "gateway-fixture-key", gatewayChatUrl, model: "fixture/model" }),
    serve: (url) => url.startsWith("https://ai-gateway.vercel.sh/")
      ? Response.json({ object: "list", data: [{ id: "fixture/model", type: "language" }] })
      : null,
  },
  codex: {
    protocol: responsesProtocol,
    replyUrl: "https://chatgpt.com/backend-api/codex/responses",
    engineOptions: () => ({
      provider: "codex",
      model: "gpt-6.1-sol",
      credentials: () => ({ accessToken: codexJwt(), refreshToken: "rt-fixture" }),
    }),
    serve: (url) => url.startsWith("https://chatgpt.com/backend-api/codex/models")
      ? Response.json({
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
      })
      : null,
  },
  grok: {
    protocol: responsesProtocol,
    replyUrl: "https://cli-chat-proxy.grok.com/v1/responses",
    engineOptions: () => ({
      provider: "grok",
      model: "grok-4.5",
      credentials: () => ({ accessToken: "at-fixture", refreshToken: "rt-fixture", accountId, expiresAt: Date.now() + 3600_000 }),
    }),
    serve: (url) => {
      if (url === "https://cli-chat-proxy.grok.com/v1/models") {
        return Response.json({ data: [{ id: "grok-4.5", model: "grok-4.5", api_backend: "responses", context_window: 500000, supports_reasoning_effort: true, reasoning_efforts: [{ value: "low" }] }] });
      }
      if (url === "https://api.x.ai/v1/language-models") return Response.json({ models: [] });
      return null;
    },
  },
  google: {
    protocol: googleProtocol,
    replyUrl: "https://generativelanguage.googleapis.com/v1beta/interactions",
    engineOptions: () => ({
      provider: "google",
      model: "gemini-4-hydrogen",
      credentials: () => ({ apiKey: "gm-fixture" }),
    }),
    serve: () => null,
  },
  custom: {
    protocol: chatProtocol,
    replyUrl: "https://models.example/v1/chat/completions",
    engineOptions: () => ({
      provider: { name: "local", baseUrl: "https://models.example/v1", models: { "local-model": { supportsToolUse: true } } },
      model: "local-model",
      credentials: () => ({ apiKey: "sk-fixture" }),
    }),
    serve: () => null,
  },
};

function createStore(initial = [], { slowBarrier = false, trace = [] } = {}) {
  const records = initial.map((record) => ({ cursor: record.cursor, data: record.data.slice() }));
  const appends = [];
  let head = records.length ? records.at(-1).cursor : null;
  return {
    records,
    appends,
    snapshot: () => records.map((record) => ({ cursor: record.cursor, data: record.data.slice() })),
    persistence: {
      async load() {
        return { journal: records.map((record) => ({ cursor: record.cursor, data: record.data.slice() })) };
      },
      async append({ expected, data, barrier }) {
        const events = decodeRecord(data);
        const entry = { barrier: Boolean(barrier), types: events.map((item) => item.type), completed: false };
        appends.push(entry);
        trace.push({ kind: "append_start", barrier: entry.barrier, types: entry.types });
        if (slowBarrier && entry.barrier) await yieldTick();
        if (expected !== head) throw new FxFencedError(`expected ${expected}, head ${head}`);
        const cursor = String(records.length + 1);
        records.push({ cursor, data: data.slice() });
        head = cursor;
        entry.completed = true;
        trace.push({ kind: "append_done", barrier: entry.barrier, types: entry.types });
        return { cursor };
      },
    },
  };
}

function createProviderFetch(spec, { trace = [], holdFirstPost = false, onFirstPost, replyText = "ok" } = {}) {
  const posts = [];
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const method = (init.method ?? "GET").toUpperCase();
    const served = spec.serve(url);
    if (served) return served;
    if (url === spec.replyUrl && method === "POST") {
      const body = typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body);
      const payload = JSON.parse(body);
      posts.push(payload);
      trace.push({ kind: "post", index: posts.length });
      if (posts.length === 1) {
        onFirstPost?.(payload);
        if (holdFirstPost) {
          return await new Promise((_, reject) => {
            const abort = () => {
              const err = new Error("aborted");
              err.name = "AbortError";
              reject(err);
            };
            if (init.signal?.aborted) return abort();
            init.signal?.addEventListener("abort", abort, { once: true });
          });
        }
      }
      const sawTool = spec.protocol.sawToolOutput(payload);
      const wantsTool = spec.protocol.bodyText(payload).includes("use lookup");
      const sse = wantsTool && !sawTool
        ? spec.protocol.lookupCall
        : spec.protocol.textReply(sawTool ? "found order-7" : replyText);
      return new Response(sse, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${method} ${url}`, { status: 599 });
  };
  return { fetch, posts };
}

function assertBarrierBeforeFirstPost(label, trace) {
  const firstPost = trace.findIndex((item) => item.kind === "post" && item.index === 1);
  assert.ok(firstPost !== -1, `${label}: expected a POST request`);
  const before = trace.slice(0, firstPost);
  const completedBarrier = before.some((item) => item.kind === "append_done" && item.barrier && item.types.includes("turn_progress"));
  assert.equal(completedBarrier, true, `${label}: expected a completed barrier turn_progress before the first POST; saw ${JSON.stringify(before)}`);
}

const lookupTool = {
  name: "lookup",
  description: "Looks up an order",
  idempotent: true,
  inputSchema: { type: "object", properties: { key: { type: "string" } } },
  execute: async ({ key }) => ({ content: `${key} shipped` }),
};

async function drain(turn) {
  let text = "";
  for await (const update of turn) {
    if (update.type === "text_delta") text += update.delta;
  }
  return { text, result: await turn.result };
}

function makeRng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 0x100000000;
  };
}

// 1. Pre-request turn_progress barrier + resume after stopping before any response.
for (const name of ["codex", "grok", "google", "custom"]) {
  const spec = providers[name];
  const trace = [];
  const store = createStore([], { slowBarrier: true, trace });
  let crashedRecords = null;
  let reachedPost;
  const postReached = new Promise((done) => { reachedPost = done; });
  const firstWorld = createProviderFetch(spec, {
    trace,
    holdFirstPost: true,
    onFirstPost: () => {
      crashedRecords = store.snapshot();
      reachedPost();
    },
  });
  const engine = await createFxEngine({
    backend: "native",
    nativeAddon,
    ...spec.engineOptions(),
    fetch: firstWorld.fetch,
    persistence: store.persistence,
  });
  const promptText = `remember-${name}-before-reply`;
  const turn = engine.prompt(promptText);
  const drained = drain(turn).catch(() => null);
  try {
    await postReached;
    assertBarrierBeforeFirstPost(`${name} pre-response`, trace);
  } finally {
    await engine.close();
    await drained;
  }

  assert.ok(crashedRecords && crashedRecords.length > 0, `${name}: expected saved records before the response`);
  const crashedEvents = crashedRecords.flatMap((record) => decodeRecord(record.data));
  assert.ok(crashedEvents.some((item) => item.type === "turn_progress"), `${name}: snapshot must contain turn_progress`);

  const resumeWorld = createProviderFetch(spec, { replyText: `resumed-${name}` });
  const resumedEngine = await createFxEngine({
    backend: "native",
    nativeAddon,
    ...spec.engineOptions(),
    fetch: resumeWorld.fetch,
    persistence: createStore(crashedRecords).persistence,
  });
  try {
    const resumed = await drain(resumedEngine.resume());
    assert.equal(resumed.result.stopReason, "end_turn", `${name}: resumed turn should finish`);
    assert.equal(resumed.text, `resumed-${name}`, `${name}: resumed reply text`);
    assert.ok(resumeWorld.posts.length >= 1, `${name}: resumed turn should send a model request`);
    assert.match(spec.protocol.bodyText(resumeWorld.posts[0]), new RegExp(promptText), `${name}: resumed request should keep prompt`);
  } finally {
    await resumedEngine.close();
  }
}

// 2. Codex multi-step tool turn honors yieldAt and resumes cleanly.
{
  const spec = providers.codex;
  const trace = [];
  const store = createStore([], { slowBarrier: true, trace });
  const world = createProviderFetch(spec, { trace });
  const engine = await createFxEngine({
    backend: "native",
    nativeAddon,
    ...spec.engineOptions(),
    fetch: world.fetch,
    persistence: store.persistence,
    tools: [lookupTool],
  });
  try {
    const first = await drain(engine.prompt("use lookup for order-7", { yieldAt: Date.now() }));
    assertBarrierBeforeFirstPost("codex yieldAt", trace);
    assert.equal(first.result.stopReason, "yielded", "codex tool turn should yield at yieldAt");
    assert.equal(world.posts.length, 1, "codex should stop before the follow-up POST");

    const second = await drain(engine.resume());
    assert.equal(second.result.stopReason, "end_turn", "codex resumed turn should complete");
    assert.equal(second.text, "found order-7");
    assert.equal(world.posts.length, 2, "resumed codex turn should send the follow-up POST");
  } finally {
    await engine.close();
  }
}

// 3. Fixed-seed check across gateway, codex, grok, and google.
{
  const rng = makeRng(0x5a17c0de);
  const names = ["gateway", "codex", "grok", "google"];
  const cases = [];
  for (let round = 0; round < 2; round += 1) {
    const order = names.slice();
    for (let i = order.length - 1; i > 0; i -= 1) {
      const j = Math.floor(rng() * (i + 1));
      [order[i], order[j]] = [order[j], order[i]];
    }
    for (const name of order) {
      cases.push({ name, withYield: rng() >= 0.5, token: Math.floor(rng() * 100_000) });
    }
  }
  for (const [index, entry] of cases.entries()) {
    const spec = providers[entry.name];
    const trace = [];
    const store = createStore([], { slowBarrier: true, trace });
    const world = createProviderFetch(spec, { trace, replyText: `seed-${entry.token}` });
    const engine = await createFxEngine({
      backend: "native",
      nativeAddon,
      ...spec.engineOptions(),
      fetch: world.fetch,
      persistence: store.persistence,
      tools: [lookupTool],
    });
    const label = `seed[${index}] ${entry.name} yield=${entry.withYield}`;
    try {
      if (entry.withYield) {
        const yielded = await drain(engine.prompt(`use lookup ${entry.token}`, { yieldAt: Date.now() }));
        assertBarrierBeforeFirstPost(label, trace);
        assert.equal(yielded.result.stopReason, "yielded", `${label}: expected yielded`);
        assert.equal(world.posts.length, 1, `${label}: expected 1 POST before yield`);
        const done = await drain(engine.resume());
        assert.equal(done.result.stopReason, "end_turn", `${label}: expected end_turn after resume`);
        assert.equal(done.text, "found order-7", `${label}: expected tool reply`);
        assert.equal(world.posts.length, 2, `${label}: expected 2 POSTs total`);
      } else {
        const done = await drain(engine.prompt(`plain ${entry.token}`));
        assertBarrierBeforeFirstPost(label, trace);
        assert.equal(done.result.stopReason, "end_turn", `${label}: expected end_turn`);
        assert.equal(done.text, `seed-${entry.token}`, `${label}: expected plain reply`);
      }
    } finally {
      await engine.close();
    }
  }
}

console.log("native core non-gateway pre-request checkpoint passed");
