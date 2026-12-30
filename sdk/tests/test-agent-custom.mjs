#!/usr/bin/env node
// A custom provider agent: the engine's requests reach an OpenAI-compatible
// server through the host fetch, with the host's API key on that server's chat
// URL only, and never touch AI Gateway. No network: every request is answered
// here.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { codexSubscription } from "../chatgpt.js";
import { customProviderDefinition, customProviderSpec } from "../custom-provider.js";
import { googleApiKeySpec, googlePlanSpec } from "../google.js";
import { grokSubscription } from "../grok.js";
import { createFxAgent, createFxEngine, memory, supportsJspi } from "../node.js";
import { createSubscriptionAuthorizer } from "../subscription.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-custom.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const backendOptions = {
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
};

const baseUrl = "https://models.example/v1/";
const chatUrl = "https://models.example/v1/chat/completions";
const provider = { name: "local", baseUrl, models: { "local-model": { contextWindow: 32768, maxOutputTokens: 4096, supportsToolUse: true } } };

const sse = (...chunks) => chunks.map((chunk) => `data: ${JSON.stringify(chunk)}\n\n`).join("") + "data: [DONE]\n\n";
const reply = (text) => sse(
  { id: "chat-1", model: "local-model", choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
  { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
);
const toolCall = sse(
  { choices: [{ index: 0, delta: { role: "assistant", tool_calls: [{ index: 0, id: "call-1", type: "function", function: { name: "lookup", arguments: "{\"key\":\"alpha\"}" } }] }, finish_reason: null }] },
  { choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
);

/** A host fetch that plays an OpenAI-compatible server; `answer(index, request)` picks each reply. */
function server({ answer = () => reply("libfx on a custom provider") } = {}) {
  const log = [];
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const method = (init.method ?? "GET").toUpperCase();
    const headers = new Headers(init.headers);
    const body = init.body === undefined ? undefined : typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body);
    const entry = { method, url, headers, body };
    log.push(entry);
    if (url === chatUrl && method === "POST") {
      const answered = answer(log.filter((logged) => logged.url === chatUrl).length - 1, entry);
      if (answered instanceof Response) return answered;
      return new Response(answered, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${method} ${url}`, { status: 599 });
  };
  return { fetch, log };
}

async function runTurn(options, prompt = "say ok") {
  const events = [];
  const engine = await createFxEngine({ ...backendOptions, provider, model: "local-model", onEvent: (event) => events.push(event), ...options });
  try {
    const turn = engine.prompt(prompt);
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    return { result: await turn.result, text, events, sessionId: engine.sessionId };
  } finally {
    await engine.close();
  }
}

const chatRequests = (log) => log.filter((entry) => entry.url === chatUrl);
const assertNoGateway = (log) => assert.equal(log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false, "a custom provider agent must not call AI Gateway");

// 1. A turn on the host's API key reaches only the provider's chat URL.
{
  const world = server();
  const asked = [];
  const { result, text, events, sessionId } = await runTurn({
    fetch: world.fetch,
    credentials: (request) => { asked.push(request); return { apiKey: "sk-provider" }; },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx on a custom provider");
  assertNoGateway(world.log);
  assert.deepEqual(world.log.map((entry) => entry.url), [chatUrl], "the only request is the chat request");
  const [request] = chatRequests(world.log);
  assert.equal(request.headers.get("authorization"), "Bearer sk-provider");
  assert.equal(request.headers.get("accept"), "text/event-stream");
  const payload = JSON.parse(request.body);
  assert.equal(payload.model, "local-model");
  assert.equal(payload.stream, true);
  assert.match(JSON.stringify(payload.messages), /say ok/);
  assert.ok(asked.length > 0 && asked.every((entry) => entry.provider === "local"), "credentials() learns the provider's name");
  assert.ok(asked.some((entry) => entry.sessionId === sessionId), "credentials() learns which session the request is for");
  assert.equal(JSON.stringify(events).includes("sk-provider"), false, "libfx diagnostics must not expose the API key");
}

// 2. Without credentials(), requests carry no key, as a local server expects.
{
  const world = server();
  const { result, text } = await runTurn({ fetch: world.fetch });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx on a custom provider");
  assert.equal(chatRequests(world.log)[0].headers.get("authorization"), null);
}

// 3. A tool call round-trips through Chat Completions.
{
  const world = server({ answer: (index) => index === 0 ? toolCall : reply("alpha is beta") });
  const lookup = {
    name: "lookup",
    description: "Looks up a key",
    idempotent: true,
    inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
    execute: async ({ key }) => `value of ${key} is beta`,
  };
  const { result, text } = await runTurn({ fetch: world.fetch, credentials: () => ({ apiKey: "sk-provider" }), tools: [lookup] }, "look up alpha");
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "alpha is beta");
  const [first, second] = chatRequests(world.log);
  assert.ok(JSON.parse(first.body).tools.some((tool) => tool.function?.name === "lookup"), "the model is offered the host tool");
  const messages = JSON.parse(second.body).messages;
  const call = messages.find((message) => message.role === "assistant" && message.tool_calls);
  assert.equal(call.tool_calls[0].id, "call-1");
  const answer = messages.find((message) => message.role === "tool");
  assert.equal(answer.tool_call_id, "call-1");
  assert.match(JSON.stringify(answer.content), /value of alpha is beta/);
  assert.equal(second.headers.get("authorization"), "Bearer sk-provider");
}

// 4. A rejected key is not refreshed or resent; the turn reports the failure.
{
  const world = server({ answer: () => Response.json({ error: { message: "invalid api key" } }, { status: 401 }) });
  let asked = 0;
  const outcome = await runTurn({ fetch: world.fetch, credentials: () => { asked += 1; return { apiKey: "sk-wrong" }; } }).catch((error) => ({ error }));
  assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", "the turn does not finish on a rejected key");
  assert.equal(chatRequests(world.log).length, 1, "a rejected request is not resent");
  assert.ok(asked >= 1);
}

// 5. A durable session continues in a new agent, and follows the agent's
// provider to another base URL with its history, like a change of model.
{
  const durability = memory();
  const world = server({ answer: (index) => reply(index === 0 ? "first reply" : "second reply") });
  const agentOptions = (overrides = {}) => ({
    ...backendOptions,
    durability,
    provider,
    model: "local-model",
    fetch: world.fetch,
    credentials: () => ({ apiKey: "sk-provider" }),
    ...overrides,
  });
  const first = createFxAgent(agentOptions());
  let id;
  try {
    const session = first.session();
    assert.equal((await session.prompt("first").result).stopReason, "end_turn");
    id = session.id;
  } finally {
    await first.close();
  }

  const second = createFxAgent(agentOptions());
  try {
    const turn = second.session(id).prompt("second");
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    assert.equal((await turn.result).stopReason, "end_turn");
    assert.equal(text, "second reply");
    const resumed = JSON.parse(chatRequests(world.log)[1].body).messages;
    assert.match(JSON.stringify(resumed), /first reply/, "the resumed session keeps its history");
  } finally {
    await second.close();
  }

  const elsewhereUrl = "https://elsewhere.example/v1/chat/completions";
  const elsewhere = [];
  const moved = createFxAgent(agentOptions({
    provider: { ...provider, baseUrl: "https://elsewhere.example/v1" },
    fetch: async (input, init = {}) => {
      const url = String(input?.url ?? input);
      const body = typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body);
      elsewhere.push({ url, headers: new Headers(init.headers), body });
      if (url !== elsewhereUrl) return new Response("unexpected", { status: 599 });
      return new Response(reply("third reply"), { status: 200, headers: { "content-type": "text/event-stream" } });
    },
  }));
  const before = world.log.length;
  try {
    assert.equal((await moved.session(id).prompt("third").result).stopReason, "end_turn");
  } finally {
    await moved.close();
  }
  assert.deepEqual(elsewhere.map((entry) => entry.url), [elsewhereUrl]);
  assert.equal(elsewhere[0].headers.get("authorization"), "Bearer sk-provider");
  assert.match(elsewhere[0].body, /second reply/, "the session's history goes with it");
  assert.equal(world.log.length, before, "the first server hears nothing more");
  assertNoGateway(world.log);
}

// 6. A server that quotes the key back in an error never gets it into the
// turn, its events, or the saved session, even escaped.
{
  const key = "sk-quoted-back";
  const escaped = [...key].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
  const world = server({
    answer: (_index, request) => new Response(
      `{"detail":"bad credential ${request.headers.get("authorization")}","escaped":"${escaped}"}`,
      { status: 403, headers: { "content-type": "application/json" } },
    ),
  });
  const durability = memory();
  const events = [];
  const streamed = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability,
    provider,
    model: "local-model",
    fetch: world.fetch,
    credentials: () => ({ apiKey: key }),
    onEvent: (event) => events.push(event),
  });
  let sessionId;
  try {
    const turn = agent.session().prompt("say ok");
    ({ sessionId } = await turn.accepted);
    for await (const event of turn) streamed.push(event);
    assert.notEqual((await turn.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
  assert.equal(chatRequests(world.log)[0].headers.get("authorization"), `Bearer ${key}`, "the key reached the server");
  assert.match(JSON.stringify(streamed), /bad credential Bearer \*{14}/, "the error reaches the turn with the key masked");
  // Everything the session saved: its log, with byte payloads as text, and its UI stream.
  const stored = await durability.create().session(sessionId);
  const log = JSON.stringify(await stored.readSince(0), (_, value) => value instanceof Uint8Array ? Buffer.from(value).toString("latin1") : value);
  const lines = await stored.ui.length();
  assert.ok(lines > 0, "the session saved its UI stream");
  const reader = stored.ui.read(0).getReader();
  let ui = "";
  for (let line = 0; line < lines; line += 1) ui += new TextDecoder().decode((await reader.read()).value);
  await reader.cancel();
  // Undoes \u escapes at any depth of JSON nesting, so an escaped copy counts.
  const decoded = (text) => text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
  for (const [where, text] of [["the stream", JSON.stringify(streamed)], ["the events", JSON.stringify(events)], ["the saved log", log], ["the saved UI stream", ui]]) {
    assert.equal(decoded(text).includes(key), false, `${where} must not repeat the key`);
  }
}

// 7. The key is added to the provider's chat URL and nowhere else, as the
// engine names a request: origin and path.
{
  const definition = customProviderDefinition(provider);
  const auth = createSubscriptionAuthorizer([customProviderSpec(definition, () => undefined)], { credentials: () => ({ apiKey: "sk-provider" }) });
  assert.ok(auth.specFor(chatUrl), "the chat URL carries the key");
  for (const endpoint of [
    "https://models.example/v1/models",
    "https://models.example/v1/chat/completions/extra",
    "https://models.example/chat/completions",
    "http://models.example/v1/chat/completions",
    "https://models.example.evil/v1/chat/completions",
    "https://ai-gateway.vercel.sh/v1/chat/completions",
  ]) {
    assert.equal(auth.specFor(endpoint), undefined, `${endpoint} must not carry the key`);
  }
  // A response with no body, such as a 204, has nothing to mask and passes as it is.
  const empty = await auth.fetch(auth.specFor(chatUrl), chatUrl, async () => new Response(null, { status: 204 }), chatUrl, { method: "POST" });
  assert.equal(empty.status, 204);
  // A host fetch may answer with a Response-like object whose body is undefined.
  for (const status of [204, 205, 304]) {
    const bodiless = { status, statusText: "", headers: new Headers(), body: undefined };
    assert.equal(await auth.fetch(auth.specFor(chatUrl), chatUrl, async () => bodiless, chatUrl, { method: "POST" }), bodiless);
  }
}

// 8. A model's request fields and its declared effort level reach the body,
// in the settings' names; with no level chosen, only the model's own fields go.
{
  const tuned = {
    ...provider,
    models: { "local-model": { ...provider.models["local-model"], outputLimitField: "max_completion_tokens", request: { temperature: 0.2 }, reasoningEfforts: { low: { reasoning_effort: "low" }, high: { reasoning_effort: "high", temperature: 0.7 } } } },
  };
  const world = server();
  const { result } = await runTurn({ fetch: world.fetch, provider: tuned, model: { id: "local-model", effort: "high" } });
  assert.equal(result.stopReason, "end_turn");
  const high = JSON.parse(chatRequests(world.log)[0].body);
  assert.equal(high.reasoning_effort, "high");
  assert.equal(high.temperature, 0.7);
  assert.equal(high.max_completion_tokens, 4096);
  assert.equal(high.max_tokens, undefined);
  const plain = server();
  await runTurn({ fetch: plain.fetch, provider: tuned });
  const body = JSON.parse(chatRequests(plain.log)[0].body);
  assert.equal(body.reasoning_effort, undefined);
  assert.equal(body.temperature, 0.2);
}

// 9. A server that answers with another model than the one the turn asked
// for: libfx shows fx's served-model notice, a session notice, after the
// reply. Only context notices stay out of libfx's text.
{
  const servedBy = (text) => sse(
    { id: "chat-1", model: "llama3", choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
  );
  const world = server({ answer: () => servedBy("hello there") });
  const { result, text } = await runTurn({ fetch: world.fetch, credentials: () => ({ apiKey: "sk-provider" }) });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, 'hello there\n\nrequested model "local-model", but the server answered with "llama3"');
}

// 11. The engine takes every status but 200 as a refusal and shows its body,
// so a redirect that quotes the key, plain and escaped, shows it masked.
for (const status of [302, 307]) {
  const key = `sk-redirect-${status}`;
  const escaped = [...key].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
  const world = server({
    answer: (_index, request) => new Response(
      `{"detail":"moved for ${request.headers.get("authorization")}","escaped":"${escaped}"}`,
      { status, headers: { "content-type": "application/json", location: "https://models.example/elsewhere" } },
    ),
  });
  const shown = [];
  const engine = await createFxEngine({
    ...backendOptions,
    provider,
    model: "local-model",
    fetch: world.fetch,
    onEvent: (event) => shown.push(event),
    credentials: () => ({ apiKey: key }),
  });
  try {
    const turn = engine.prompt("say ok");
    for await (const event of turn) shown.push(event);
    const result = await turn.result;
    assert.notEqual(result.stopReason, "end_turn");
    shown.push(result);
  } finally {
    await engine.close();
  }
  assert.equal(chatRequests(world.log)[0].headers.get("authorization"), `Bearer ${key}`, "the key reached the server");
  const text = JSON.stringify(shown);
  assert.match(text, new RegExp(`moved for Bearer \\*{${key.length}}`), `the ${status} reaches the host with the key masked`);
  const decoded = text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
  assert.equal(decoded.includes(key), false, `the ${status} must not repeat the key`);
}

// 12. A request that carries the key never follows a redirect: a 302 to
// another origin ends the turn as a refusal, and that origin hears nothing.
// The host fetch is the platform's own, which follows redirects by default.
{
  const listen = (handler) => new Promise((ready) => {
    const server = createServer(handler);
    server.listen(0, "127.0.0.1", () => ready(server));
  });
  const elsewhere = [];
  const other = await listen((request, response) => {
    elsewhere.push({ url: request.url, authorization: request.headers.authorization ?? null });
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(reply("followed the redirect"));
  });
  const keysSeen = [];
  const mover = await listen((request, response) => {
    keysSeen.push(request.headers.authorization ?? null);
    request.resume();
    response.writeHead(302, { location: `http://127.0.0.1:${other.address().port}/stolen`, "content-type": "text/plain" });
    response.end("moved");
  });
  const shown = [];
  let result;
  try {
    const engine = await createFxEngine({
      ...backendOptions,
      provider: { ...provider, baseUrl: `http://127.0.0.1:${mover.address().port}/v1` },
      model: "local-model",
      credentials: () => ({ apiKey: "sk-redirected" }),
      onEvent: (event) => shown.push(event),
    });
    try {
      const turn = engine.prompt("say ok");
      for await (const event of turn) shown.push(event);
      result = await turn.result;
      shown.push(result);
    } finally {
      await engine.close();
    }
    assert.deepEqual(elsewhere, [], "the redirect's origin gets no request and no key");
    assert.deepEqual(keysSeen, ["Bearer sk-redirected"], "the key reached only the endpoint the engine chose");
    assert.notEqual(result.stopReason, "end_turn");
    assert.match(JSON.stringify(shown), /HTTP 302/, "the turn names the redirect it refused");
  } finally {
    for (const server of [other, mover]) {
      server.closeAllConnections?.();
      server.close();
    }
  }
}

// 13. A refusal that quotes tokens of a known shape, JSON-escaped in a field
// other than `error.message`, never gets them into the turn, its events, or
// the saved session, though the engine holds no key of its own to mask.
{
  const world = server({
    answer: () => new Response(
      `{"detail":"rejected \\u0076ck_HostCustomLeak01234567890 and 1\\/\\/0gHostCustomRefresh0123456789abcde"}`,
      { status: 400, headers: { "content-type": "application/json" } },
    ),
  });
  const durability = memory();
  const events = [];
  const streamed = [];
  const agent = createFxAgent({ ...backendOptions, durability, provider, model: "local-model", fetch: world.fetch, onEvent: (event) => events.push(event) });
  let sessionId;
  try {
    const turn = agent.session().prompt("say ok");
    ({ sessionId } = await turn.accepted);
    for await (const event of turn) streamed.push(event);
    assert.notEqual((await turn.result).stopReason, "end_turn");
  } finally {
    await agent.close();
  }
  assert.match(JSON.stringify(streamed), /rejected \[redacted\] and \[redacted\]/, "the refusal reaches the turn with the tokens masked");
  const stored = await durability.create().session(sessionId);
  const log = JSON.stringify(await stored.readSince(0), (_, value) => value instanceof Uint8Array ? Buffer.from(value).toString("latin1") : value);
  for (const [where, text] of [["the stream", JSON.stringify(streamed)], ["the events", JSON.stringify(events)], ["the saved log", log]]) {
    for (const piece of ["HostCustomLeak", "HostCustomRefresh"]) assert.equal(text.includes(piece), false, `${where} must not repeat ${piece}`);
  }
}

// 14. A custom-provider key with leading or trailing whitespace is still masked
// when a refusal echoes its trimmed copy (plain text, JSON, or \u-escaped).
// Use a non-`sk-` prefix and tight bracket delimiters so neither the engine's
// generic token redactor nor surrounding sentence spaces hide an unmasked key.
const escapeUnicode = (text) => [...text].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
const decodeUnicode = (text) => text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
const assertMasked = (label, text, raw) => {
  const trimmed = raw.trim();
  const decoded = decodeUnicode(text);
  for (const needle of [raw, trimmed, JSON.stringify(raw).slice(1, -1), JSON.stringify(trimmed).slice(1, -1), escapeUnicode(trimmed)]) {
    assert.equal(text.includes(needle), false, `${label} must not repeat ${JSON.stringify(needle)}`);
    assert.equal(decoded.includes(needle), false, `${label} (decoded) must not repeat ${JSON.stringify(needle)}`);
  }
};
{
  // Fetch rejects \r/\n inside `Bearer <key>` after the prefix, so leading
  // \r/\n is exercised on `x-goog-api-key` and `refreshToken` in test 15.
  // The engine surfaces non-retryable statuses (400, 403, 501) immediately,
  // while 500 enters retry wait because ACP sets no retry budget.
  const cases = [
    { status: 403, lead: " ", trail: " ", tag: "space", kind: "json" },
    { status: 400, lead: "\t", trail: "\t", tag: "tab", kind: "json" },
    { status: 501, lead: "", trail: "\n", tag: "lf", kind: "json" },
    { status: 403, lead: "", trail: "\r", tag: "cr", kind: "text" },
    { status: 400, lead: " \t", trail: "\r\n", tag: "mixed", kind: "json" },
    { status: 500, lead: " ", trail: "\n", tag: "srv", kind: "json", retryable: true },
  ];
  for (const { status, lead, trail, tag, kind, retryable } of cases) {
    const trimmed = `cp-pad-${tag}-${status}`;
    const raw = `${lead}${trimmed}${trail}`;
    const escaped = escapeUnicode(trimmed);
    const world = server({
      answer: (_index, request) => {
        const authHeader = request.headers.get("authorization");
        const body = kind === "json"
          ? `{"detail":${JSON.stringify(`hdr=[${authHeader}] trimmed=[${trimmed}] raw=[${raw}]`)},"escaped":"${escaped}"}`
          : `hdr=[${authHeader}] trimmed=[${trimmed}] raw=[${raw}]`;
        return new Response(body, {
          status,
          headers: {
            "content-type": kind === "json" ? "application/json" : "text/plain",
            ...(retryable ? { "retry-after": "30" } : {}),
          },
        });
      },
    });
    const events = [];
    const streamed = [];
    let turn;
    let result;
    const engine = await createFxEngine({
      ...backendOptions,
      provider,
      model: "local-model",
      fetch: world.fetch,
      onEvent: (event) => {
        events.push(event);
        if (retryable && event.type === "acp.receive" && event.message?.params?.update?._meta?.fx?.modelResponseRecovery?.state === "waiting") {
          turn?.cancel();
        }
      },
      credentials: () => ({ apiKey: raw }),
    });
    try {
      turn = engine.prompt("say ok");
      for await (const event of turn) streamed.push(event);
      result = await turn.result;
      assert.notEqual(result.stopReason, "end_turn");
    } finally {
      await engine.close();
    }
    const outputs = [
      ["events", JSON.stringify(events)],
      ["stream", JSON.stringify(streamed)],
      ["result", JSON.stringify(result)],
    ];
    for (const [where, text] of outputs) {
      assertMasked(`HTTP ${status} ${tag} ${where}`, text, raw);
    }
    if (!retryable) {
      const combined = outputs.map(([, text]) => text).join("\n");
      assert.match(combined, new RegExp(`trimmed=\\[\\*{${trimmed.length}}\\]`), `HTTP ${status} ${tag} masks trimmed key`);
      assert.equal(combined.includes("[redacted]"), false, `HTTP ${status} ${tag} was masked before reaching the engine`);
    }
  }
}

// 15. createSubscriptionAuthorizer masks trimmed and escaped forms across all
// provider specs, ignores empty trimmed tokens, and replaces longest-first.
{
  const definition = customProviderDefinition(provider);
  const googleApiSpec = googleApiKeySpec(() => undefined);
  const googlePlan = googlePlanSpec(() => undefined);
  const customSpec = customProviderSpec(definition, () => undefined);
  const future = Date.now() + 3600_000;

  // Normalization keeps the caller's raw string (e.g. a trailing newline from a file).
  assert.equal(googleApiSpec.normalize({ apiKey: " gm-keep\n" }).accessToken, " gm-keep\n");
  assert.equal(customSpec.normalize({ apiKey: " sk-keep\n" }).accessToken, " sk-keep\n");

  const runAuth = async (spec, endpoint, creds, makeResponse) => {
    const auth = createSubscriptionAuthorizer([spec], { credentials: () => creds });
    let sentHeaders;
    const response = await auth.fetch(spec, endpoint, async (_input, init) => {
      sentHeaders = new Headers(init.headers);
      return makeResponse(sentHeaders);
    }, endpoint, { method: "POST" });
    return { status: response.status, text: await response.text(), sentHeaders };
  };

  const googleApiUrl = "https://generativelanguage.googleapis.com/v1beta/interactions";
  const googlePlanUrl = "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota";
  const codexUrl = "https://chatgpt.com/backend-api/codex/responses";
  const grokUrl = "https://cli-chat-proxy.grok.com/v1/responses";

  const providerCases = [
    {
      label: "google api key",
      spec: googleApiSpec,
      url: googleApiUrl,
      creds: { apiKey: " \t\r\ngm-padded-api-key\n\r\t " },
      secrets: [" \t\r\ngm-padded-api-key\n\r\t "],
      checkHeader: (h) => assert.equal(h.get("x-goog-api-key"), "gm-padded-api-key"),
    },
    {
      label: "google api key with quotes and backslash",
      spec: googleApiSpec,
      url: googleApiUrl,
      creds: { apiKey: ' \tgm-"quoted"\\key\r\n' },
      secrets: [' \tgm-"quoted"\\key\r\n'],
      checkHeader: (h) => assert.equal(h.get("x-goog-api-key"), 'gm-"quoted"\\key'),
    },
    {
      label: "google plan",
      spec: googlePlan,
      url: googlePlanUrl,
      creds: { accessToken: " \tya29.padded-plan\r\n" },
      secrets: [" \tya29.padded-plan\r\n"],
    },
    {
      label: "codex",
      spec: codexSubscription,
      url: codexUrl,
      creds: { accessToken: " \tcx-padded-access\r\n", refreshToken: "\r\n\t cx-padded-refresh \t\r\n", accountId: "acct-1", expiresAt: future },
      secrets: [" \tcx-padded-access\r\n", "\r\n\t cx-padded-refresh \t\r\n"],
    },
    {
      label: "grok",
      spec: grokSubscription,
      url: grokUrl,
      creds: { accessToken: "\t gk-padded-access \n", refreshToken: "\n\rgk-padded-refresh\r\n", accountId: "user-1", expiresAt: future },
      secrets: ["\t gk-padded-access \n", "\n\rgk-padded-refresh\r\n"],
    },
  ];
  for (const entry of providerCases) {
    const trimmedList = entry.secrets.map((secret) => secret.trim());
    const plain = await runAuth(entry.spec, entry.url, entry.creds, (headers) => {
      entry.checkHeader?.(headers);
      return new Response(`refused[${trimmedList.join(",")}]raw[${entry.secrets.join(",")}]`, { status: 403, headers: { "content-type": "text/plain" } });
    });
    assert.equal(plain.status, 403);
    for (const secret of entry.secrets) {
      assertMasked(`${entry.label} plain`, plain.text, secret);
      assert.ok(plain.text.includes("*".repeat(secret.trim().length)), `${entry.label} plain masks trimmed length`);
    }

    const escapedFields = trimmedList.map((trimmed, index) => `"e${index}":"${escapeUnicode(trimmed)}"`).join(",");
    const json = await runAuth(entry.spec, entry.url, entry.creds, () => new Response(
      `{"detail":${JSON.stringify(`refused[${trimmedList.join(",")}]raw[${entry.secrets.join(",")}]`)},${escapedFields}}`,
      { status: 403, headers: { "content-type": "application/json" } },
    ));
    assert.equal(json.status, 403);
    assert.notEqual(json.text, "Provider error details could not be decoded", `${entry.label} JSON stays decodable`);
    for (const secret of entry.secrets) {
      assertMasked(`${entry.label} json`, json.text, secret);
      const escapedTrimmed = JSON.stringify(secret.trim()).slice(1, -1);
      assert.ok(json.text.includes("*".repeat(escapedTrimmed.length)), `${entry.label} json masks trimmed form`);
    }
  }

  // Explicit 500 body masking check (createFxEngine retries 500 until cancelled).
  const srv500 = await runAuth(customSpec, chatUrl, { apiKey: " cp-srv-500\n" }, () => new Response('{"error":"[cp-srv-500]"}', { status: 500, headers: { "content-type": "application/json" } }));
  assert.equal(srv500.status, 500);
  assert.equal(srv500.text, '{"error":"[**********]"}');

  // Whitespace-only credentials must not skip into split("") and corrupt the body.
  for (const [spec, url, creds] of [
    [googleApiSpec, googleApiUrl, { apiKey: "   \n" }],
    [customSpec, chatUrl, { apiKey: "   \n" }],
    [codexSubscription, codexUrl, { accessToken: "   \n", refreshToken: "\t\r\n ", accountId: "acct-1", expiresAt: future }],
  ]) {
    const plain = await runAuth(spec, url, creds, () => new Response("bad request body", { status: 403, headers: { "content-type": "text/plain" } }));
    assert.equal(plain.text, "bad request body");
    const json = await runAuth(spec, url, creds, () => new Response('{"error":"bad request"}', { status: 403, headers: { "content-type": "application/json" } }));
    assert.equal(json.text, '{"error":"bad request"}');
  }

  // Overlapping access/refresh pairs and padded/unpadded forms mask longest-first.
  for (const [accessToken, refreshToken] of [["sk-abc", "sk-abcdef"], ["sk-abcdef", "sk-abc"]]) {
    const res = await runAuth(codexSubscription, codexUrl, { accessToken, refreshToken, accountId: "acct-1", expiresAt: future }, () => new Response("echo sk-abcdef and sk-abc", { status: 403 }));
    assert.equal(res.text, "echo ********* and ******");
  }
  const paddedOverlap = await runAuth(customSpec, chatUrl, { apiKey: " sk-pad " }, () => new Response("a sk-pad bsk-pad", { status: 403 }));
  assert.equal(paddedOverlap.text, "a********b******");
  const jsonEscapedOverlap = await runAuth(customSpec, chatUrl, { apiKey: "sk-pad\n" }, () => new Response('{"a":"sk-pad\\n","b":"sk-pad"}', { status: 403, headers: { "content-type": "application/json" } }));
  assert.equal(jsonEscapedOverlap.text, '{"a":"********","b":"******"}');
  const quotedOverlap = await runAuth(customSpec, chatUrl, { apiKey: 'sk-a"b\n' }, () => new Response('{"a":"sk-a\\"b\\n","b":"sk-a\\"b"}', { status: 403, headers: { "content-type": "application/json" } }));
  assert.equal(quotedOverlap.text, '{"a":"*********","b":"*******"}');

  // 16. Seeded fuzz (20 cases) of padded tokens across status codes and specs.
  let state = 0x5eed2026;
  const next = () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state;
  };
  const pick = (items) => items[next() % items.length];
  const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_";
  const randToken = (prefix) => {
    const len = 8 + (next() % 9);
    let out = prefix;
    for (let i = 0; i < len; i += 1) out += alphabet[next() % alphabet.length];
    return out;
  };
  const statuses = [400, 403, 429, 500, 502];
  const pads = [" ", "\t", "\n", "\r\n", "  ", "\t ", " \t\r\n"];
  const bearerLeads = ["", " ", "\t", "  ", "\t "];
  const allPads = ["", ...pads];
  const padToken = (token, allowLeadingNewline) => {
    const lead = pick(allowLeadingNewline ? allPads : bearerLeads);
    const trail = lead === "" ? pick(pads) : pick(allPads);
    return `${lead}${token}${trail}`;
  };
  const targets = [
    { name: "google-api", spec: googleApiSpec, url: googleApiUrl, keyField: "apiKey", allowLeadingNewline: true, hasRefresh: false },
    { name: "google-plan", spec: googlePlan, url: googlePlanUrl, keyField: "accessToken", allowLeadingNewline: false, hasRefresh: false },
    { name: "custom", spec: customSpec, url: chatUrl, keyField: "apiKey", allowLeadingNewline: false, hasRefresh: false },
    { name: "codex", spec: codexSubscription, url: codexUrl, keyField: "accessToken", allowLeadingNewline: false, hasRefresh: true },
    { name: "grok", spec: grokSubscription, url: grokUrl, keyField: "accessToken", allowLeadingNewline: false, hasRefresh: true },
  ];
  for (let i = 0; i < 20; i += 1) {
    const target = targets[i % targets.length];
    const status = pick(statuses);
    const primary = padToken(randToken("tok-"), target.allowLeadingNewline);
    const creds = { [target.keyField]: primary };
    const secrets = [primary];
    if (target.hasRefresh) {
      const refresh = padToken(randToken("ref-"), true);
      creds.refreshToken = refresh;
      creds.accountId = `acct-${i}`;
      creds.expiresAt = future;
      secrets.push(refresh);
    }
    const trimmed = secrets.map((secret) => secret.trim());
    const plain = await runAuth(target.spec, target.url, creds, () => new Response(`err[${trimmed.join(",")}]|[${secrets.join(",")}]`, { status, headers: { "content-type": "text/plain" } }));
    assert.equal(plain.status, status);
    const escaped = trimmed.map((value, idx) => `"k${idx}":"${escapeUnicode(value)}"`).join(",");
    const json = await runAuth(target.spec, target.url, creds, () => new Response(`{"err":${JSON.stringify(`[${trimmed.join(",")}]|[${secrets.join(",")}]`)},${escaped}}`, { status, headers: { "content-type": "application/json" } }));
    assert.equal(json.status, status);
    assert.notEqual(json.text, "Provider error details could not be decoded");
    for (const secret of secrets) {
      assertMasked(`fuzz#${i} ${target.name} ${status} plain`, plain.text, secret);
      assertMasked(`fuzz#${i} ${target.name} ${status} json`, json.text, secret);
      assert.ok(plain.text.includes("*".repeat(secret.trim().length)), `fuzz#${i} ${target.name} plain masked`);
      assert.ok(json.text.includes("*".repeat(secret.trim().length)), `fuzz#${i} ${target.name} json masked`);
    }
  }
}

// 17. Seeded outside fuzz (20 cases) of padded custom-provider keys through
// createFxEngine across non-retryable statuses and body shapes.
{
  let state = 0x80332026;
  const next = () => {
    state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
    return state;
  };
  const pick = (items) => items[next() % items.length];
  const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
  const randSuffix = () => {
    const len = 8 + (next() % 13);
    let out = "";
    for (let i = 0; i < len; i += 1) out += alphabet[next() % alphabet.length];
    return out;
  };
  // Headers.set rejects \r/\n inside `Bearer <key>` after the prefix, so
  // leading padding is limited to horizontal whitespace.
  const leads = ["", " ", "\t", " \t", "\t ", "  "];
  const trails = [" ", "\t", "\n", "\r", "\r\n", " \t", " \t\r\n"];
  const allTrails = ["", ...trails];
  const statuses = [400, 403, 404, 422, 501];
  const shapes = ["plain", "json", "json-escaped"];
  const escapeFirst = (text) => `${escapeUnicode(text[0])}${text.slice(1)}`;
  const runCase = async (label, status, shape, raw) => {
    const trimmed = raw.trim();
    const world = server({
      answer: (_index, request) => {
        const authHeader = request.headers.get("authorization");
        let body;
        let contentType;
        if (shape === "plain") {
          body = `hdr=[${authHeader}] trimmed=[${trimmed}] raw=[${raw}]`;
          contentType = "text/plain";
        } else if (shape === "json") {
          body = JSON.stringify(`hdr=[${authHeader}] trimmed=[${trimmed}] raw=[${raw}]`);
          contentType = "application/json";
        } else {
          body = `{"detail":"trimmed=[${escapeFirst(trimmed)}]","raw":${JSON.stringify(raw)}}`;
          contentType = "application/json";
        }
        return new Response(body, { status, headers: { "content-type": contentType } });
      },
    });
    const events = [];
    const streamed = [];
    let result;
    const engine = await createFxEngine({
      ...backendOptions,
      provider,
      model: "local-model",
      fetch: world.fetch,
      onEvent: (event) => events.push(event),
      credentials: () => ({ apiKey: raw }),
    });
    try {
      const turn = engine.prompt("say ok");
      for await (const event of turn) streamed.push(event);
      result = await turn.result;
      assert.notEqual(result.stopReason, "end_turn", `${label} refuses`);
    } finally {
      await engine.close();
    }
    assert.equal(chatRequests(world.log).length, 1, `${label} sends once without retrying`);
    const outputs = [
      ["events", JSON.stringify(events)],
      ["stream", JSON.stringify(streamed)],
      ["result", JSON.stringify(result)],
    ];
    for (const [where, text] of outputs) assertMasked(`${label} ${where}`, text, raw);
    const combined = outputs.map(([, text]) => text).join("\n");
    assert.equal(combined.includes("[redacted]"), false, `${label} was masked before reaching the engine`);
    return combined;
  };
  for (let i = 0; i < 20; i += 1) {
    const trimmed = `cp-fuzz-${i}-${randSuffix()}`;
    const lead = pick(leads);
    const trail = lead === "" ? pick(trails) : pick(allTrails);
    const raw = `${lead}${trimmed}${trail}`;
    const status = pick(statuses);
    const shape = pick(shapes);
    const label = `outside fuzz#${i} HTTP ${status} ${shape}`;
    const combined = await runCase(label, status, shape, raw);
    assert.match(combined, new RegExp(`trimmed=\\[\\*{${trimmed.length}}\\]`), `${label} masks trimmed key`);
  }
  // 401 omits the provider body and does not refresh without a refreshToken.
  const unauth = await runCase("outside fuzz 401", 401, "json-escaped", " \tcp-fuzz-unauth-401\r\n");
  assert.ok(unauth.includes("HTTP 401"), "outside fuzz 401 reports auth failure");
}

// 10. Options are checked before anything starts.
const base = { ...backendOptions, model: "local-model" };
for (const name of ["gateway", "google", "codex", "grok", "Google"]) {
  await assert.rejects(createFxEngine({ ...base, provider: { ...provider, name } }), /provider\.name must be .* and not gateway, google, codex or grok$/);
}
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, name: "1local" } }), /provider.name must be/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, baseUrl: "http://models.example/v1" } }), /https, or http on localhost/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, baseUrl: "https://models.example/v1?key=1" } }), /credentials, a query or a fragment/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, apiKey: "sk" } }), /unknown field apiKey/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, models: { "local-model": { context: 1 } } } }), /unknown field context/);
await assert.rejects(createFxEngine({ ...backendOptions, provider }), /a custom provider needs a model/);
await assert.rejects(createFxEngine({ ...base, provider, credentials: "sk" }), /credentials must be a function/);
await assert.rejects(createFxEngine({ ...base, provider, onCredentials: () => {} }), /onCredentials needs provider "codex" or "grok"/);
await assert.rejects(createFxEngine({ ...base, provider, refreshLock: async (_info, refresh) => refresh() }), /refreshLock needs provider "codex" or "grok"/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, models: { "local-model": { contextWindow: 100, maxOutputTokens: 100 } } } }), /maxOutputTokens must be less than contextWindow/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, models: { "local-model": { supportsVision: "yes" } } } }), /supportsVision must be a boolean/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, models: { "local-model": { reasoningEfforts: { high: "high" } } } } }), /reasoningEfforts must map each effort level/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, models: { "local-model": { outputLimitField: "limit" } } } }), /outputLimitField must be/);
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, titleModel: "" } }), /provider.titleModel must be a model id/);
// The provider is read once, though node.js and the engine both check the
// options, and a model's limits once, so what is checked is what the engine
// gets.
{
  const reads = {};
  const counted = (name, value) => ({ enumerable: true, get() { reads[name] = (reads[name] ?? 0) + 1; return value; } });
  const model = Object.defineProperties({}, { contextWindow: counted("contextWindow", 32768), maxOutputTokens: counted("maxOutputTokens", 4096) });
  const counting = Object.defineProperties({}, { name: counted("name", "local"), baseUrl: counted("baseUrl", baseUrl), models: counted("models", { "local-model": model }) });
  const engine = await createFxEngine({ ...base, provider: counting, fetch: server().fetch });
  await engine.close();
  assert.deepEqual(reads, { name: 1, baseUrl: 1, models: 1, contextWindow: 1, maxOutputTokens: 1 });
}
// The engine applies the CLI's complete rules to what passes the quick checks.
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, baseUrl: "https://models_example.test/v1" } }));
// A field fx writes itself cannot be replaced.
await assert.rejects(createFxEngine({ ...base, provider: { ...provider, models: { "local-model": { request: { messages: [] } } } } }));

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} custom provider agent passed`);
