#!/usr/bin/env node
// A Google Gemini agent: key mode reaches /v1beta/interactions with the host's
// Gemini API key in `x-goog-api-key`; explicit `googlePlan: true` reaches
// /v1beta/interactions:createPerUserQuota with `Authorization: Bearer`, never
// DPoP or AI Gateway, and fails closed on credential crossover. No network:
// every request is answered here.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { googleApiKeySpec, googlePlanSpec, isGooglePlanRequest, isGoogleRequest } from "../google.js";
import { createFxAgent, createFxEngine, memory, supportsJspi } from "../node.js";
import { createSubscriptionAuthorizer } from "../subscription.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-google.mjs [native|wasm]");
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

const interactionsUrl = "https://generativelanguage.googleapis.com/v1beta/interactions";
const pngData = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
const planUrl = "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota";

const sse = (...events) => events.map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`).join("");
const textReply = (text) => sse(
  ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_1", status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" } }],
  ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
  ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }],
  ["step.stop", { event_type: "step.stop", index: 0 }],
  ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_1", status: "completed", usage: { total_input_tokens: 23, total_output_tokens: 7 } } }],
  ["done", "[DONE]"],
);
const toolCallReply = sse(
  ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_1", status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" } }],
  ["step.start", { event_type: "step.start", index: 0, step: { type: "thought" } }],
  ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "thought_signature", signature: "sig-step-0" } }],
  ["step.stop", { event_type: "step.stop", index: 0 }],
  ["step.start", { event_type: "step.start", index: 1, step: { type: "function_call", id: "call_1", name: "lookup", arguments: { key: "alpha" } } }],
  ["step.stop", { event_type: "step.stop", index: 1 }],
  ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_1", status: "requires_action", usage: { total_input_tokens: 20, total_output_tokens: 9 } } }],
  ["done", "[DONE]"],
);

/** A host fetch that plays Google's Interactions API. */
function googleWorld({ answer = () => textReply("libfx on google"), endpoint = interactionsUrl } = {}) {
  const log = [];
  let replies = 0;
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const method = (init.method ?? "GET").toUpperCase();
    const headers = new Headers(init.headers);
    const body = init.body === undefined ? undefined : typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body);
    const entry = { method, url, headers, body };
    log.push(entry);
    if (url === endpoint && method === "POST") {
      const answered = answer(replies++, entry);
      if (answered instanceof Response) return answered;
      return new Response(answered, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${method} ${url}`, { status: 599 });
  };
  return { fetch, log };
}

async function runTurn(options, prompt = "say ok") {
  const events = [];
  const turnEvents = [];
  const engine = await createFxEngine({ ...backendOptions, provider: "google", model: "gemini-4-hydrogen", onEvent: (event) => events.push(event), ...options });
  try {
    const turn = engine.prompt(prompt);
    let text = "";
    for await (const event of turn) {
      turnEvents.push(event);
      if (event.type === "text_delta") text += event.delta;
    }
    return { result: await turn.result, text, events, turnEvents, sessionId: engine.sessionId };
  } finally {
    await engine.close();
  }
}

const replyRequests = (log) => log.filter((entry) => entry.url === interactionsUrl);
const assertNoSecrets = (value, secrets) => {
  const text = JSON.stringify(value);
  for (const secret of secrets) assert.equal(text.includes(secret), false, "libfx diagnostics must not expose Gemini API keys");
};

// 1. A Google turn on the host's Gemini API key reaches /v1beta/interactions
// with x-goog-api-key and no AI Gateway or plan request.
{
  const world = googleWorld({});
  const asked = [];
  const { result, text, events, sessionId } = await runTurn({
    fetch: world.fetch,
    credentials: (request) => { asked.push(request); return { apiKey: "gm-first" }; },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx on google");
  assert.equal(world.log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false, "a Google agent must not call AI Gateway");
  assert.equal(world.log.some((entry) => entry.url.includes("createPerUserQuota")), false, "only the API key route is used");
  assert.deepEqual(world.log.map((entry) => entry.url), [interactionsUrl]);
  const [reply] = replyRequests(world.log);
  assert.equal(reply.headers.get("x-goog-api-key"), "gm-first");
  assert.equal(reply.headers.get("authorization"), null);
  assert.equal(reply.headers.get("accept"), "text/event-stream");
  const payload = JSON.parse(reply.body);
  assert.equal(payload.model, "gemini-4-hydrogen");
  assert.equal(payload.store, false);
  assert.equal(payload.stream, true);
  assert.equal(payload.max_output_tokens, undefined);
  assert.match(JSON.stringify(payload.input), /say ok/);
  assert.ok(asked.some((request) => request.sessionId === sessionId), "credentials() learns which session the request is for");
  assert.ok(asked.length > 0 && asked.every((request) => request.provider === "google"), "credentials() learns the provider");
  assertNoSecrets(events, ["gm-first"]);
}

// 2. A 429 daily-limit body maps to the same failure the CLI path gives.
{
  const dailyBody = JSON.stringify({
    error: {
      code: "too_many_requests",
      message: "You've reached today's AI Ultra limit for gemini-4-hydrogen in third-party apps. Your daily limit refreshes in 5 hours, 18 minutes. Until then, you can switch to other models.",
    },
  });
  const world = googleWorld({
    answer: () => new Response(dailyBody, {
      status: 429,
      headers: { "content-type": "application/json", "retry-after": "19104" },
    }),
  });
  const { result, events } = await runTurn({
    fetch: world.fetch,
    credentials: () => ({ apiKey: "gm-quota" }),
  });
  assert.equal(result.stopReason, "refused");
  const failureText = `${result.error?.message ?? ""} ${JSON.stringify(events)}`;
  assert.match(
    failureText,
    /Daily limit reached for gemini-4-hydrogen; resets in 5 h 18 min\. Switch models or try again after reset\./,
  );
  assert.equal(failureText.includes("Or use a Gemini API key"), false);
  assert.equal(failureText.includes("one.google.com"), false);
  assert.equal(replyRequests(world.log).length, 1, "quota_exhausted is not retried");
}

// 2b. A refusal of the request's image goes again once without it, and the app
// reads so. A refusal for another cause keeps the image and is not resent.
for (const { message, code = "invalid_request", sent, shows } of [
  { message: "Image input modality is not enabled for this model.", sent: [true, false], shows: "The provider refused a request with 1 new image" },
  { message: "Request contains an invalid argument.", sent: [true, false], shows: "The request failed, so fx tried again without the new image." },
  { message: "Invalid value for thinking_level: high", sent: [true] },
  { message: "Request blocked due to safety violations.", code: "safety", sent: [true] },
]) {
  const image = { type: "image", data: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=", mimeType: "image/png" };
  const world = googleWorld({
    answer: (index) => index === 0 ? Response.json({ error: { code, message } }, { status: 400 }) : textReply("went on"),
  });
  const { result, text } = await runTurn({ fetch: world.fetch, credentials: () => ({ apiKey: "gm-image" }) }, [{ type: "text", text: "what is this" }, image]);
  assert.deepEqual(world.log.map((entry) => entry.body.includes('"type":"image"')), sent, message);
  assert.equal(result.stopReason === "end_turn", sent.length === 2, message);
  if (shows) assert.ok(text.startsWith(shows) && text.endsWith("went on"), text);
  else assert.doesNotMatch(text, /without the/);
}

// 2c. A model that only makes images: Google refuses it, or it answers with only
// an image. Each ends on a clear error after one request, never on "Done.".
// The app holds the key, so fx never repeats Google's own sentence.
{
  const onlyImage = sse(
    ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_image", status: "in_progress", object: "interaction", model: "gemini-3.1-flash-image" } }],
    ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
    ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "image", mime_type: "image/png", data: "A".repeat(2_000_000) } }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_image", status: "completed", usage: { total_input_tokens: 12, total_output_tokens: 1290 } } }],
    ["done", "[DONE]"],
  );
  const refusal = () => Response.json({ error: { code: "invalid_request", message: "Function calling is not enabled. gm-model-key" } }, { status: 400 });
  // fx keeps the answered turn in the session, so it ends with end_turn, as its
  // other kept failures do (tests/tla/acp/AcpStopReasons.tla).
  for (const [answer, stopReason, shows, model = "gemini-3.1-flash-image"] of [
    [() => onlyImage, "end_turn", /gemini-3\.1-flash-image answered with only an image or other media, which fx cannot show\. Choose a chat model\./],
    [refusal, "refused", /gemini-3\.1-flash-image is not made for chat\. Choose a chat model\./],
    [refusal, "refused", /Gemini request failed \(HTTP 400\)\./, "gemini-4-hydrogen"],
  ]) {
    const world = googleWorld({ answer });
    const { result, text, turnEvents } = await runTurn({ model, fetch: world.fetch, credentials: () => ({ apiKey: "gm-model-key" }) }, "draw a cat");
    assert.equal(world.log.length, 1);
    assert.match(text + JSON.stringify(turnEvents), shows);
    assert.equal(result.stopReason, stopReason);
    assert.doesNotMatch(text, /Done\.|Google says/);
    assertNoSecrets(turnEvents, ["gm-model-key"]);
  }
}

// 3. A tool call round-trips through Gemini Interactions, preserving thought replay.
{
  const world = googleWorld({ answer: (index) => index === 0 ? toolCallReply : textReply("alpha is beta") });
  const lookup = {
    name: "lookup",
    description: "Looks up a key",
    idempotent: true,
    inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
    execute: async ({ key }) => `value of ${key} is beta`,
  };
  const { result, text } = await runTurn({ fetch: world.fetch, credentials: () => ({ apiKey: "gm-tools" }), tools: [lookup] }, "look up alpha");
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "alpha is beta");
  const [first, second] = replyRequests(world.log);
  assert.ok(JSON.parse(first.body).tools.some((tool) => tool.name === "lookup"), "the model is offered the host tool");
  const secondInput = JSON.stringify(JSON.parse(second.body).input);
  assert.match(secondInput, /sig-step-0/, "thought signature replays on the next turn");
  assert.match(secondInput, /value of alpha is beta/);
  assert.equal(second.headers.get("x-goog-api-key"), "gm-tools");
}

// 3b. An image a host tool returns rides in its function result.
{
  const data = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
  const world = googleWorld({ answer: (index) => index === 0 ? toolCallReply : textReply("a small dot") });
  const lookup = {
    name: "lookup",
    description: "Looks up a picture",
    idempotent: true,
    inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
    execute: async () => ({ type: "libfx.tool-result", text: "the picture", images: [{ type: "image", data, mimeType: "image/png" }] }),
  };
  const { result, text } = await runTurn({ fetch: world.fetch, credentials: () => ({ apiKey: "gm-tool-image" }), tools: [lookup] }, "look up alpha");
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "a small dot");
  const step = JSON.parse(replyRequests(world.log)[1].body).input.find((entry) => entry.type === "function_result");
  assert.deepEqual(step.result.at(-1), { type: "image", mime_type: "image/png", data });
  assert.match(step.result[0].text, /the picture/);
}

// 4. A server that quotes the Gemini API key back in an error never leaks it
// into the turn, events, or saved session, even escaped.
{
  const key = "gm-quoted-secret";
  const escaped = [...key].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
  const world = googleWorld({
    answer: (_index, request) => new Response(
      `{"error":{"code":403,"message":"bad credential ${request.headers.get("x-goog-api-key")}","escaped":"${escaped}"}}`,
      { status: 403, headers: { "content-type": "application/json" } },
    ),
  });
  const durability = memory();
  const events = [];
  const streamed = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability,
    provider: "google",
    model: "gemini-4-hydrogen",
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
  assert.equal(replyRequests(world.log)[0].headers.get("x-goog-api-key"), key, "the key reached the server");
  assert.match(JSON.stringify(streamed), /Google refused this Gemini API key \(HTTP 403\)/);
  const stored = await durability.create().session(sessionId);
  const log = JSON.stringify(await stored.readSince(0), (_, value) => value instanceof Uint8Array ? Buffer.from(value).toString("latin1") : value);
  const decoded = (text) => text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
  for (const [where, content] of [["the stream", JSON.stringify(streamed)], ["the events", JSON.stringify(events)], ["the saved log", log]]) {
    assert.equal(decoded(content).includes(key), false, `${where} must not repeat the key`);
  }
}

// 5. The API key goes only to /v1beta/interactions; the plan route fails closed.
{
  const auth = createSubscriptionAuthorizer([googleApiKeySpec(() => undefined)], { credentials: () => ({ apiKey: "gm-only-api" }) });
  assert.equal(isGoogleRequest(interactionsUrl), true);
  assert.equal(isGoogleRequest(planUrl), false);
  assert.ok(auth.specFor(interactionsUrl), "the API key endpoint is authorized");
  for (const endpoint of [
    planUrl,
    "https://generativelanguage.googleapis.com/v1beta/models",
    "https://generativelanguage.googleapis.com/v1beta/interactions/extra",
    "http://generativelanguage.googleapis.com/v1beta/interactions",
    "https://ai-gateway.vercel.sh/v4/ai/language-model",
  ]) {
    assert.equal(auth.specFor(endpoint), undefined, `${endpoint} must not carry the Gemini API key`);
  }

  assert.throws(
    () => auth.specFor(interactionsUrl).normalize({ accessToken: "ya29.plan-token" }),
    /Google plan credentials are not supported/,
  );

  // Plan-style credentials ({ accessToken }) fail closed without sending.
  const world = googleWorld({});
  const outcome = await runTurn({
    fetch: world.fetch,
    credentials: () => ({ accessToken: "ya29.plan-token" }),
  }).catch((error) => ({ error }));
  assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", "plan credentials fail closed");
  assert.equal(world.log.length, 0, "nothing is sent when the host supplies plan credentials");
}

// 6. A durable Google agent asks for its own session's credentials and checks
// session-level model selection.
{
  const world = googleWorld({});
  const asked = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "google",
    fetch: world.fetch,
    credentials: (request) => { asked.push(request.sessionId); return { apiKey: "gm-durable" }; },
  });
  try {
    const named = agent.session(undefined, { model: "gemini-4-hydrogen" }).prompt("say ok");
    const { sessionId } = await named.accepted;
    for await (const event of named) void event;
    assert.equal((await named.result).stopReason, "end_turn");
    assert.ok(asked.includes(sessionId), "credentials() learns the durable session's id");
    const unnamed = agent.session().prompt("say ok");
    for await (const event of unnamed) void event;
    const refused = await unnamed.result;
    assert.equal(refused.stopReason, "error");
    assert.match(refused.error.message, /provider "google" needs a model; fx's default model is an AI Gateway id/);
    assert.equal(replyRequests(world.log).length, 1, "nothing is sent for the session without a model");
  } finally {
    await agent.close();
  }
}

// 7. Options are checked before anything starts.
await assert.rejects(createFxEngine({ ...backendOptions, provider: "google", model: "gemini-4-hydrogen" }), /provider "google" needs a credentials\(\) function/);
await assert.rejects(
  createFxEngine({ ...backendOptions, provider: "google", model: "gemini-4-hydrogen", credentials: () => ({ apiKey: "gm-k" }), onCredentials: () => {} }),
  /onCredentials needs provider "codex" or "grok"/,
);
await assert.rejects(
  createFxEngine({ ...backendOptions, provider: "google", model: "gemini-4-hydrogen", credentials: () => ({ apiKey: "gm-k" }), refreshLock: async (_info, refresh) => refresh() }),
  /refreshLock needs provider "codex" or "grok"/,
);
await assert.rejects(
  createFxEngine({ ...backendOptions, provider: { name: "google", baseUrl: "https://models.example/v1" }, model: "gemini-4-hydrogen" }),
  /provider\.name must be/,
);
{
  const world = googleWorld({});
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "google", fetch: world.fetch, credentials: () => ({ apiKey: "gm-k" }) }),
    /provider "google" needs a model; fx's default model is an AI Gateway id/,
  );
  assert.deepEqual(world.log, []);
}

// 8. A request that carries the key never follows a redirect: a 302 to another
// origin ends the turn as a refusal, and that origin hears nothing. Fetch would
// keep x-goog-api-key on the redirected request; it drops only Authorization.
{
  const listen = (handler) => new Promise((ready) => {
    const server = createServer(handler);
    server.listen(0, "127.0.0.1", () => ready(server));
  });
  const elsewhere = [];
  const other = await listen((request, response) => {
    elsewhere.push({ url: request.url, key: request.headers["x-goog-api-key"] ?? null });
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(textReply("followed the redirect"));
  });
  const keysSeen = [];
  const mover = await listen((request, response) => {
    keysSeen.push(request.headers["x-goog-api-key"] ?? null);
    request.resume();
    response.writeHead(302, { location: `http://127.0.0.1:${other.address().port}/stolen`, "content-type": "text/plain" });
    response.end("moved");
  });
  const shown = [];
  let result;
  try {
    const engine = await createFxEngine({
      ...backendOptions,
      provider: "google",
      model: "gemini-4-hydrogen",
      // The host sends Google's request to a local server that redirects it.
      fetch: (_input, init) => globalThis.fetch(`http://127.0.0.1:${mover.address().port}/v1beta/interactions`, init),
      credentials: () => ({ apiKey: "gm-redirected" }),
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
    assert.deepEqual(keysSeen, ["gm-redirected"], "the key reached only the endpoint the engine chose");
    assert.notEqual(result.stopReason, "end_turn");
    assert.match(JSON.stringify(shown), /HTTP 302/, "the turn names the redirect it refused");
  } finally {
    for (const server of [other, mover]) {
      server.closeAllConnections?.();
      server.close();
    }
  }
}

const planRequests = (log) => log.filter((entry) => entry.url === planUrl);

// 9. Explicit googlePlan: true runs on Google's per-user quota plan endpoint
// with Authorization: Bearer, never x-goog-api-key, DPoP, or AI Gateway.
{
  const world = googleWorld({ endpoint: planUrl, answer: () => textReply("libfx on google plan") });
  const asked = [];
  const { result, text, events, sessionId } = await runTurn({
    googlePlan: true,
    fetch: world.fetch,
    credentials: (request) => { asked.push(request); return { accessToken: "ya29.plan-first" }; },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx on google plan");
  assert.equal(world.log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false, "a Google plan agent must not call AI Gateway");
  assert.equal(world.log.some((entry) => entry.url === interactionsUrl), false, "googlePlan: true must not send to the API key path");
  assert.deepEqual(world.log.map((entry) => entry.url), [planUrl]);
  const [reply] = planRequests(world.log);
  assert.equal(reply.headers.get("authorization"), "Bearer ya29.plan-first");
  assert.match(reply.headers.get("user-agent"), /^fx\/\d+\.\d+\.\d+/);
  assert.equal(reply.headers.get("x-goog-api-key"), null);
  assert.equal(reply.headers.get("dpop"), null);
  assert.equal(reply.headers.get("x-goog-user-project"), null);
  assert.equal(reply.headers.get("accept"), "text/event-stream");
  const payload = JSON.parse(reply.body);
  assert.equal(payload.model, "gemini-4-hydrogen");
  assert.equal(payload.store, false);
  assert.equal(payload.stream, true);
  assert.equal(payload.max_output_tokens, undefined);
  assert.ok(asked.some((request) => request.sessionId === sessionId), "credentials() learns which session the plan request is for");
  assert.ok(asked.length > 0 && asked.every((request) => request.provider === "google"), "credentials() learns the provider");
  assertNoSecrets(events, ["ya29.plan-first"]);
}

// 9b. Gemini Helium takes each of its thinking levels and an attached image,
// on the API key route and on the plan.
for (const googlePlan of [false, true]) {
  const endpoint = googlePlan ? planUrl : interactionsUrl;
  for (const effort of ["minimal", "low", "medium", "high", "xhigh"]) {
    const world = googleWorld({ endpoint });
    const { result, text } = await runTurn({
      model: "gemini-helium",
      effort,
      fetch: world.fetch,
      credentials: () => googlePlan ? { accessToken: "ya29.helium" } : { apiKey: "gm-helium" },
      ...(googlePlan ? { googlePlan } : {}),
    }, [{ type: "text", text: "what is this" }, { type: "image", data: pngData, mimeType: "image/png" }]);
    assert.equal(result.stopReason, "end_turn");
    assert.equal(text, "libfx on google");
    assert.deepEqual(world.log.map((entry) => entry.url), [endpoint]);
    const payload = JSON.parse(world.log[0].body);
    assert.equal(payload.model, "gemini-helium");
    assert.equal(payload.generation_config.thinking_level, effort);
    assert.deepEqual(payload.input.at(-1).content.at(-1), { type: "image", mime_type: "image/png", data: pngData });
  }
}

// 10. Plan HTTP errors classify as plan: 429 monthly allowance, 403 not
// entitled, and 401 unauthenticated (without libfx refreshing or retrying).
{
  const allowanceBody = JSON.stringify({
    error: {
      code: "too_many_requests",
      message: "You've reached your monthly AI Ultra allowance for gemini-4-hydrogen. Your monthly allowance refreshes in 5 hours, 18 minutes.",
    },
  });
  const allowanceWorld = googleWorld({
    endpoint: planUrl,
    answer: () => new Response(allowanceBody, {
      status: 429,
      headers: { "content-type": "application/json", "retry-after": "19104" },
    }),
  });
  const allowance = await runTurn({
    googlePlan: true,
    fetch: allowanceWorld.fetch,
    credentials: () => ({ accessToken: "ya29.plan-quota" }),
  });
  assert.equal(allowance.result.stopReason, "refused");
  const allowanceText = `${allowance.result.error?.message ?? ""} ${JSON.stringify(allowance.events)}`;
  assert.match(allowanceText, /Monthly Google AI Ultra plan allowance used up; resets in 5 h 18 min\. All Gemini models share it\./);
  assert.equal(allowanceText.includes("Daily limit reached for gemini-4-hydrogen"), false, "plan 429 must classify as monthly plan allowance, not per-model key quota");
  assert.equal(planRequests(allowanceWorld.log).length, 1, "plan monthly allowance is not retried");

  const notEntitledBody = JSON.stringify({
    error: {
      code: 403,
      message: "Your Google account needs an active Google AI Ultra subscription. Please upgrade your tier.",
      details: [{ "@type": "type.googleapis.com/google.rpc.QuotaFailure", violations: [{ quotaId: "PerMonth", quotaValue: "0" }] }],
    },
  });
  const notEntitledWorld = googleWorld({
    endpoint: planUrl,
    answer: () => new Response(notEntitledBody, { status: 403, headers: { "content-type": "application/json" } }),
  });
  const notEntitled = await runTurn({
    googlePlan: true,
    fetch: notEntitledWorld.fetch,
    credentials: () => ({ accessToken: "ya29.plan-not-entitled" }),
  });
  const notEntitledText = `${notEntitled.text} ${notEntitled.result.error?.message ?? ""} ${JSON.stringify(notEntitled.turnEvents)} ${JSON.stringify(notEntitled.events)}`;
  assert.match(notEntitledText, /HTTP 403: Your Google account needs an active Google AI Ultra subscription/);
  assert.match(notEntitledText, /https:\/\/ai\.dev\/ultra/);
  assert.equal(notEntitledText.includes("Google refused this Gemini API key"), false);
  assert.equal(planRequests(notEntitledWorld.log).length, 1, "not_entitled is not retried");

  // A 401 returns the plan auth error without libfx attempting refresh; the
  // host owns renewal and supplies a fresh access token on the next turn.
  let token = "ya29.plan-expired";
  const authWorld = googleWorld({
    endpoint: planUrl,
    answer: (_index, request) => request.headers.get("authorization") === "Bearer ya29.plan-renewed"
      ? textReply("renewed by host")
      : new Response(JSON.stringify({ error: { code: 401, message: "Request had invalid authentication credentials." } }), {
        status: 401,
        headers: { "content-type": "application/json" },
      }),
  });
  const engine = await createFxEngine({
    ...backendOptions,
    provider: "google",
    googlePlan: true,
    model: "gemini-4-hydrogen",
    fetch: authWorld.fetch,
    credentials: () => ({ accessToken: token }),
  });
  try {
    const firstTurn = engine.prompt("first");
    const firstEvents = [];
    for await (const event of firstTurn) firstEvents.push(event);
    const firstResult = await firstTurn.result;
    assert.equal(firstResult.stopReason, "refused");
    assert.match(`${firstResult.error?.message ?? ""} ${JSON.stringify(firstEvents)}`, /host managed authentication failed .*HTTP 401/);
    assert.equal(planRequests(authWorld.log).length, 1, "libfx must not refresh or retry a rejected Google plan token");

    token = "ya29.plan-renewed";
    const secondTurn = engine.prompt("second");
    let secondText = "";
    for await (const event of secondTurn) if (event.type === "text_delta") secondText += event.delta;
    assert.equal((await secondTurn.result).stopReason, "end_turn");
    assert.equal(secondText, "renewed by host");
    assert.equal(planRequests(authWorld.log).length, 2);
    assert.equal(planRequests(authWorld.log)[1].headers.get("authorization"), "Bearer ya29.plan-renewed");
  } finally {
    await engine.close();
  }
}

// 11. Plan mode preserves tool round-trips, thought signature replay, and
// masks quoted access tokens (raw and JSON-escaped) across stream, events, and log.
{
  const world = googleWorld({ endpoint: planUrl, answer: (index) => index === 0 ? toolCallReply : textReply("plan alpha is beta") });
  const lookup = {
    name: "lookup",
    description: "Looks up a key",
    idempotent: true,
    inputSchema: { type: "object", properties: { key: { type: "string" } }, required: ["key"] },
    execute: async ({ key }) => `value of ${key} is beta`,
  };
  const { result, text } = await runTurn({
    googlePlan: true,
    fetch: world.fetch,
    credentials: () => ({ accessToken: "ya29.plan-tools" }),
    tools: [lookup],
  }, "look up alpha");
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "plan alpha is beta");
  const [first, second] = planRequests(world.log);
  assert.ok(JSON.parse(first.body).tools.some((tool) => tool.name === "lookup"), "the plan model is offered the host tool");
  const secondInput = JSON.stringify(JSON.parse(second.body).input);
  assert.match(secondInput, /sig-step-0/, "thought signature replays on the plan route");
  assert.equal(second.headers.get("authorization"), "Bearer ya29.plan-tools");
  assert.equal(second.headers.get("x-goog-api-key"), null);
  assert.equal(second.headers.get("dpop"), null);

  const token = "ya29.plan-quoted-secret";
  const escaped = [...token].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
  const leakWorld = googleWorld({
    endpoint: planUrl,
    answer: (_index, request) => new Response(
      `{"error":{"code":400,"message":"bad token ${request.headers.get("authorization")}","escaped":"${escaped}"}}`,
      { status: 400, headers: { "content-type": "application/json" } },
    ),
  });
  const durability = memory();
  const events = [];
  const streamed = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability,
    provider: "google",
    googlePlan: true,
    model: "gemini-4-hydrogen",
    fetch: leakWorld.fetch,
    credentials: () => ({ accessToken: token }),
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
  assert.equal(planRequests(leakWorld.log)[0].headers.get("authorization"), `Bearer ${token}`);
  const stored = await durability.create().session(sessionId);
  const log = JSON.stringify(await stored.readSince(0), (_, value) => value instanceof Uint8Array ? Buffer.from(value).toString("latin1") : value);
  const decoded = (text) => text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
  for (const [where, content] of [["the stream", JSON.stringify(streamed)], ["the events", JSON.stringify(events)], ["the saved log", log]]) {
    assert.equal(decoded(content).includes(token), false, `${where} must not repeat the plan access token`);
  }
}

// 12. Plan bearer token goes only to /v1beta/interactions:createPerUserQuota,
// never DPoP, and exact-key credential validation prevents any crossover.
{
  const planSpec = googlePlanSpec(() => undefined);
  const auth = createSubscriptionAuthorizer([planSpec], { credentials: () => ({ accessToken: "ya29.only-plan" }) });
  assert.equal(isGooglePlanRequest(planUrl), true);
  assert.equal(isGooglePlanRequest(interactionsUrl), false);
  assert.ok(auth.specFor(planUrl), "the plan endpoint is authorized");
  for (const endpoint of [
    interactionsUrl,
    "https://generativelanguage.googleapis.com/v1beta/models",
    "https://generativelanguage.googleapis.com/v1alpha:getUsagePerUserQuota",
    "https://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota/extra",
    "http://generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota",
    "https://ai-gateway.vercel.sh/v4/ai/language-model",
  ]) {
    assert.equal(auth.specFor(endpoint), undefined, `${endpoint} must not carry the Google plan bearer token`);
  }

  // Exact keys in plan mode: reject apiKey, refreshToken, or any extra field.
  for (const bad of [
    null,
    [],
    {},
    { apiKey: "gm-not-plan" },
    { accessToken: "ya29.ok", apiKey: "gm-mixed" },
    { accessToken: "ya29.ok", refreshToken: "1//refresh-not-allowed" },
    { accessToken: "ya29.ok", accountId: "acct-1" },
    { accessToken: "ya29.ok", extra: true },
  ]) {
    assert.throws(() => planSpec.normalize(bad), TypeError, `plan mode must reject ${JSON.stringify(bad)}`);
  }

  // Existing key callbacks can return metadata but not credentials for both modes.
  const keySpec = googleApiKeySpec(() => undefined);
  assert.deepEqual(keySpec.normalize({ apiKey: "gm-ok", extra: true }), { accessToken: "gm-ok" });
  for (const bad of [
    { apiKey: "gm-ok", accessToken: "ya29.mixed" },
    { apiKey: "gm-ok", refreshToken: "1//refresh" },
  ]) {
    assert.throws(() => keySpec.normalize(bad), TypeError, `key mode must reject ${JSON.stringify(bad)}`);
  }

  // authorize() strips any pre-existing DPoP or opposite credential header.
  const planHeaders = new Headers({ dpop: "bad-proof", "x-goog-api-key": "gm-bad" });
  planSpec.authorize(planHeaders, planUrl, { accessToken: "ya29.clean" });
  assert.equal(planHeaders.get("authorization"), "Bearer ya29.clean");
  assert.equal(planHeaders.get("x-goog-api-key"), null);
  assert.equal(planHeaders.get("dpop"), null);

  // Plan mode fails closed without sending when credentials() returns { apiKey } or refreshToken.
  for (const badCreds of [{ apiKey: "gm-crossover" }, { accessToken: "ya29.tok", refreshToken: "1//rt" }]) {
    const world = googleWorld({ endpoint: planUrl });
    const outcome = await runTurn({
      googlePlan: true,
      fetch: world.fetch,
      credentials: () => badCreds,
    }).catch((error) => ({ error }));
    assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", "mismatched plan credentials fail closed");
    assert.equal(world.log.length, 0, "nothing is sent when plan credentials are invalid");
  }
}

// 13. Option checks, explicit googlePlan: false key mode, cancellation, and redirect refusal on plan mode.
{
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "google", googlePlan: "true", model: "gemini-4-hydrogen", credentials: () => ({ accessToken: "ya29.k" }) }),
    /googlePlan must be a boolean/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, apiKey: "gw-k", googlePlan: true }),
    /googlePlan needs provider "google"/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "gateway", apiKey: "gw-k", googlePlan: false }),
    /googlePlan needs provider "google"/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "codex", googlePlan: true, model: "gpt-5.4", credentials: () => ({ accessToken: "tok", accountId: "a" }) }),
    /googlePlan needs provider "google"/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "google", googlePlan: true, model: "gemini-4-hydrogen" }),
    /provider "google" needs a credentials\(\) function/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "google", googlePlan: true, model: "gemini-4-hydrogen", credentials: () => ({ accessToken: "ya29.k" }), onCredentials: () => {} }),
    /onCredentials needs provider "codex" or "grok"/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "google", googlePlan: true, model: "gemini-4-hydrogen", credentials: () => ({ accessToken: "ya29.k" }), refreshLock: async (_info, refresh) => refresh() }),
    /refreshLock needs provider "codex" or "grok"/,
  );
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "google", googlePlan: true, credentials: () => ({ accessToken: "ya29.k" }) }),
    /provider "google" needs a model; fx's default model is an AI Gateway id/,
  );

  // Explicit googlePlan: false keeps API key mode on /v1beta/interactions.
  const keyWorld = googleWorld({ endpoint: interactionsUrl });
  const keyRun = await runTurn({
    googlePlan: false,
    fetch: keyWorld.fetch,
    credentials: () => ({ apiKey: "gm-explicit-false" }),
  });
  assert.equal(keyRun.result.stopReason, "end_turn");
  assert.deepEqual(keyWorld.log.map((entry) => entry.url), [interactionsUrl]);
  assert.equal(keyWorld.log[0].headers.get("x-goog-api-key"), "gm-explicit-false");
  assert.equal(keyWorld.log[0].headers.get("authorization"), null);

  // Durable Google plan agent forwards googlePlan: true with session-level model selection.
  {
    const durableWorld = googleWorld({ endpoint: planUrl, answer: () => textReply("durable google plan") });
    const asked = [];
    const agent = createFxAgent({
      ...backendOptions,
      durability: memory(),
      provider: "google",
      googlePlan: true,
      fetch: durableWorld.fetch,
      credentials: (request) => { asked.push(request.sessionId); return { accessToken: "ya29.plan-durable" }; },
    });
    try {
      const named = agent.session(undefined, { model: "gemini-4-hydrogen" }).prompt("say ok");
      const { sessionId } = await named.accepted;
      for await (const event of named) void event;
      assert.equal((await named.result).stopReason, "end_turn");
      assert.ok(asked.includes(sessionId), "credentials() learns the durable plan session's id");
      assert.equal(planRequests(durableWorld.log).length, 1);
      assert.equal(planRequests(durableWorld.log)[0].headers.get("authorization"), "Bearer ya29.plan-durable");
      assert.equal(planRequests(durableWorld.log)[0].headers.get("x-goog-api-key"), null);
      const unnamed = agent.session().prompt("say ok");
      for await (const event of unnamed) void event;
      const refused = await unnamed.result;
      assert.equal(refused.stopReason, "error");
      assert.match(refused.error.message, /provider "google" needs a model; fx's default model is an AI Gateway id/);
      assert.equal(planRequests(durableWorld.log).length, 1, "nothing is sent for a plan session without a model");
    } finally {
      await agent.close();
    }
  }

  // Cancellation aborts an in-flight plan fetch cleanly.
  let fetchAborted = false;
  let fetchStarted;
  const started = new Promise((resolve) => { fetchStarted = resolve; });
  const engine = await createFxEngine({
    ...backendOptions,
    provider: "google",
    googlePlan: true,
    model: "gemini-4-hydrogen",
    credentials: () => ({ accessToken: "ya29.cancel" }),
    fetch: (input, init = {}) => new Promise((_resolve, reject) => {
      assert.equal(String(input?.url ?? input), planUrl);
      fetchStarted();
      init.signal?.addEventListener("abort", () => {
        fetchAborted = true;
        reject(new DOMException("Aborted", "AbortError"));
      }, { once: true });
    }),
  });
  try {
    const turn = engine.prompt("wait");
    await started;
    turn.cancel();
    for await (const event of turn) void event;
    const cancelled = await turn.result;
    assert.equal(cancelled.stopReason, "cancelled");
    assert.equal(fetchAborted, true, "cancelling a plan turn aborts the host fetch");
  } finally {
    await engine.close();
  }

  // Redirect refusal on plan mode: 302 never forwards Authorization to another origin.
  const listen = (handler) => new Promise((ready) => {
    const server = createServer(handler);
    server.listen(0, "127.0.0.1", () => ready(server));
  });
  const elsewhere = [];
  const other = await listen((request, response) => {
    elsewhere.push({ url: request.url, auth: request.headers.authorization ?? null });
    response.writeHead(200, { "content-type": "text/event-stream" });
    response.end(textReply("followed redirect"));
  });
  const authSeen = [];
  const mover = await listen((request, response) => {
    authSeen.push(request.headers.authorization ?? null);
    request.resume();
    response.writeHead(302, { location: `http://127.0.0.1:${other.address().port}/stolen`, "content-type": "text/plain" });
    response.end("moved");
  });
  try {
    const redirectEngine = await createFxEngine({
      ...backendOptions,
      provider: "google",
      googlePlan: true,
      model: "gemini-4-hydrogen",
      fetch: (_input, init) => globalThis.fetch(`http://127.0.0.1:${mover.address().port}/v1beta/interactions:createPerUserQuota`, init),
      credentials: () => ({ accessToken: "ya29.redirected" }),
    });
    let redirectResult;
    const shown = [];
    try {
      const turn = redirectEngine.prompt("say ok");
      for await (const event of turn) shown.push(event);
      redirectResult = await turn.result;
      shown.push(redirectResult);
    } finally {
      await redirectEngine.close();
    }
    assert.deepEqual(elsewhere, [], "the redirect's origin gets no request and no bearer token");
    assert.deepEqual(authSeen, ["Bearer ya29.redirected"], "the bearer token reached only the plan endpoint");
    assert.notEqual(redirectResult.stopReason, "end_turn");
    assert.match(JSON.stringify(shown), /HTTP 302/);
  } finally {
    for (const server of [other, mover]) {
      server.closeAllConnections?.();
      server.close();
    }
  }
}

const created = JSON.stringify({
  event_type: "interaction.created",
  interaction: { id: "int_1", status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" },
});
const decoded = (text) => text
  .replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
  .replace(/\\+\//g, "/");
async function assertMaskedStreamFailure({ label, googlePlan, body, credentials, needles }) {
  const world = googleWorld({ endpoint: googlePlan ? planUrl : interactionsUrl, answer: () => body });
  const durability = memory();
  const events = [];
  const streamed = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability,
    provider: "google",
    ...(googlePlan ? { googlePlan } : {}),
    model: "gemini-4-hydrogen",
    fetch: world.fetch,
    credentials,
    onEvent: (event) => events.push(event),
  });
  let sessionId;
  let turnResult;
  try {
    const turn = agent.session().prompt("say ok");
    ({ sessionId } = await turn.accepted);
    for await (const event of turn) streamed.push(event);
    turnResult = await turn.result;
  } finally {
    await agent.close();
  }
  const tag = `${label} (${googlePlan ? "plan" : "key"})`;
  assert.equal(turnResult.stopReason, "refused", `${tag} ends as refused`);
  assert.equal(world.log.length, 1, `${tag} is not retried`);
  const streamedText = JSON.stringify(streamed);
  assert.equal(streamedText.includes("[redacted]"), true, `${tag} shows masked detail`);
  const stored = await durability.create().session(sessionId);
  const log = JSON.stringify(await stored.readSince(0), (_, value) => value instanceof Uint8Array ? Buffer.from(value).toString("latin1") : value);
  for (const [where, content] of [["stream", streamedText], ["events", JSON.stringify(events)], ["result", JSON.stringify(turnResult)], ["saved log", log]]) {
    const plain = decoded(content);
    for (const needle of needles) {
      assert.equal(plain.includes(needle), false, `${tag} ${where} must not repeat ${needle.slice(0, 6)}`);
    }
  }
}

// 14. An HTTP 200 stream failure (error event or failed interaction) masks
// JSON-escaped tokens and credential-named fields across the turn stream,
// events, and saved log, on both API key and plan routes.
{
  const apiKey = "AIzaSyHostStreamFake0123456789abcdef";
  const oauthToken = "ya29.a0HostStreamFakeToken0123456789abcdef";
  const opaque = "opaque-stream-field-7Qm2";
  for (const googlePlan of [false, true]) {
    const payloads = [
      [
        "failed interaction",
        sse(
          ["interaction.created", created],
          ["interaction.completed", `{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"failed","error":{"message":"bad \\u0041${apiKey.slice(1)} and \\u0079${oauthToken.slice(1)}"},"api_key":"${opaque}"}}`],
        ),
      ],
      [
        "raw error event",
        sse(
          ["interaction.created", created],
          ["error", `{"event_type":"error","detail":"bad \\u0041${apiKey.slice(1)} and \\u0079${oauthToken.slice(1)}","api_key":"${opaque}"}`],
        ),
      ],
    ];
    for (const [label, body] of payloads) {
      await assertMaskedStreamFailure({
        label,
        googlePlan,
        body,
        credentials: () => googlePlan ? { accessToken: oauthToken } : { apiKey },
        needles: [apiKey, apiKey.slice(1), oauthToken, oauthToken.slice(1), opaque],
      });
    }
  }
}

// 15. Seeded outside fuzzing: 24 randomized stream failure payloads with
// JSON-escaped tokens, slash escapes, and credential-named fields stay masked
// across the turn stream, events, result, and saved log.
{
  let seed = 0x20261230;
  const next = (n) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return (seed >>> 16) % n;
  };
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
  const prefixes = ["AIzaSy", "ya29.a0", "1//0g", "vck_"];
  const fieldNames = ["api_key", "apiKey", "access_token", "refresh_token", "client_secret", "password"];
  const kinds = ["error", "failed", "cancelled"];
  const makeBody = (len) => "Az9" + Array.from({ length: len - 3 }, () => alphabet[next(alphabet.length)]).join("");
  const escapeJson = (text, forceFirst) => [...text].map((ch, idx) => {
    const hex = `\\u${ch.charCodeAt(0).toString(16).padStart(4, "0")}`;
    if (ch === "/") return next(2) === 0 ? "\\/" : next(2) === 0 ? hex : ch;
    return (forceFirst && idx === 0) || next(4) === 0 ? hex : ch;
  }).join("");
  for (let i = 0; i < 24; i++) {
    const prefix = prefixes[next(prefixes.length)];
    const tokenSuffix = makeBody(32 + next(12));
    const token = prefix + tokenSuffix;
    const opaque = `opq${makeBody(20)}`;
    const field = fieldNames[next(fieldNames.length)];
    const kind = kinds[next(kinds.length)];
    const googlePlan = next(2) === 1;
    const wireToken = escapeJson(token, next(2) === 1);
    const wireField = escapeJson(field, next(2) === 1);
    const wireOpaque = escapeJson(opaque, next(2) === 1);
    const event = kind === "error"
      ? ["error", `{"event_type":"error","detail":"bad ${wireToken}","${wireField}":"${wireOpaque}"}`]
      : ["interaction.completed", `{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"${kind}","error":{"message":"bad ${wireToken}"},"${wireField}":"${wireOpaque}"}}`];
    await assertMaskedStreamFailure({
      label: `fuzz case ${i} (${kind})`,
      googlePlan,
      body: sse(["interaction.created", created], event),
      credentials: () => (googlePlan
        ? { accessToken: "ya29.a0Cred0000000000000000000000000000" }
        : { apiKey: "AIzaSyCred00000000000000000000000000" }),
      needles: [token, tokenSuffix, opaque],
    });
  }
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Google agent passed`);
