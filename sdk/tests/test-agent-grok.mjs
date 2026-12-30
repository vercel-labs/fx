#!/usr/bin/env node
// A Grok (Grok plan) agent: the engine's requests reach xAI's subscription
// proxy through the host fetch with the host's Grok credentials, refreshed
// when needed, and never touch AI Gateway. No network: every request is
// answered here.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, createFxEngine, memory, supportsJspi } from "../node.js";
import { opaqueRedirect, redirectingIssuer } from "./redirecting-issuer.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-grok.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const pins = await readFile(resolve(scriptDir, "../../src/core/gateway/provider_versions.zig"), "utf8");
const grokClientVersion = pins.match(/pub const grok_client_version = "(\d+\.\d+\.\d+)";/)[1];
const backendOptions = {
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
};

const clientId = "b1a00492-073a-47ea-816f-4c329264a828";
const accountId = "xai-account-fixture";
const sixHours = 6 * 3600 * 1000;
const responsesUrl = "https://cli-chat-proxy.grok.com/v1/responses";
const modelsUrl = "https://cli-chat-proxy.grok.com/v1/models";
const languageModelsUrl = "https://api.x.ai/v1/language-models";
const tokenUrl = "https://auth.x.ai/oauth2/token";
const userinfoUrl = "https://auth.x.ai/oauth2/userinfo";

const models = {
  data: [
    { id: "grok-4.5", model: "grok-4.5", api_backend: "responses", context_window: 500000, supports_reasoning_effort: true, reasoning_efforts: [{ value: "low" }, { value: "high" }] },
    { id: "grok-4.7", model: "grok-4.7", api_backend: "responses", context_window: 500000, supports_reasoning_effort: false, reasoning_efforts: [] },
  ],
};
const languageModels = { models: [{ id: "grok-4.5", input_modalities: ["text", "image"], output_modalities: ["text"] }] };
const replySse =
  'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message"}}\n\n' +
  'data: {"type":"response.output_text.delta","output_index":0,"delta":"libfx on grok"}\n\n' +
  'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":23,"output_tokens":7}}}\n\n';

/** A host fetch that plays the subscription proxy and xAI's OAuth endpoints. `refuse(headers)` answers every reply request. */
function grokWorld({ rejectFirstReply = false, rejectToken, refreshedToken = "unused", refreshedAccount = accountId, refuse }) {
  const log = [];
  let replies = 0;
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const method = (init.method ?? "GET").toUpperCase();
    const headers = new Headers(init.headers);
    const body = init.body === undefined ? undefined : typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body);
    log.push({ method, url, headers, body });
    if (url === modelsUrl) return Response.json(models);
    if (url === languageModelsUrl) return Response.json(languageModels);
    if (url === tokenUrl && method === "POST") {
      return Response.json({ access_token: refreshedToken, refresh_token: "rt-2", expires_in: 21600, token_type: "Bearer" });
    }
    if (url === userinfoUrl) {
      const token = headers.get("authorization")?.replace(/^Bearer /, "");
      return Response.json({ sub: token === refreshedToken ? refreshedAccount : accountId, email: "user@example.com" });
    }
    if (url === responsesUrl && method === "POST") {
      replies += 1;
      if (refuse) return refuse(headers);
      if (rejectFirstReply && replies === 1) return Response.json({ error: "token expired" }, { status: 401 });
      if (rejectToken && headers.get("authorization") === `Bearer ${rejectToken}`) return Response.json({ error: "token expired" }, { status: 401 });
      return new Response(replySse, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${method} ${url}`, { status: 599 });
  };
  return { fetch, log };
}

async function runTurn(options) {
  const events = [];
  const engine = await createFxEngine({ ...backendOptions, provider: "grok", model: "grok-4.5", onEvent: (event) => events.push(event), ...options });
  try {
    const turn = engine.prompt("say ok");
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    return { result: await turn.result, text, events };
  } finally {
    await engine.close();
  }
}

const credentialsFor = (accessToken, extra = {}) => ({ accessToken, refreshToken: "rt-1", accountId, expiresAt: Date.now() + sixHours, ...extra });
const replyRequests = (log) => log.filter((entry) => entry.url === responsesUrl);
const assertNoSecrets = (value, secrets) => {
  const text = JSON.stringify(value);
  for (const secret of secrets) assert.equal(text.includes(secret), false, "libfx diagnostics must not expose Grok credentials");
};

// 1. A Grok turn on the host's credentials, with no Gateway request.
{
  const world = grokWorld({});
  const asked = [];
  const { result, text, events } = await runTurn({
    fetch: world.fetch,
    credentials: (request) => { asked.push(request); return credentialsFor("at-first"); },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx on grok");
  assert.equal(world.log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false, "a Grok agent must not call AI Gateway");
  assert.equal(world.log.some((entry) => entry.url.startsWith("https://x.ai/")), false, "the Grok client version is pinned, not looked up");
  assert.equal(world.log.some((entry) => entry.url.startsWith("https://auth.x.ai/")), false, "fresh credentials need no refresh");
  const [reply] = replyRequests(world.log);
  assert.ok(reply, "the turn must reach Grok");
  assert.equal(reply.headers.get("authorization"), "Bearer at-first");
  assert.equal(reply.headers.get("x-grok-user-id"), accountId);
  assert.equal(reply.headers.get("X-XAI-Token-Auth"), "xai-grok-cli");
  assert.equal(reply.headers.get("x-authenticateresponse"), "authenticate-response");
  assert.equal(reply.headers.get("x-grok-client-version"), grokClientVersion);
  assert.equal(reply.headers.get("x-grok-client-identifier"), "fx");
  assert.equal(reply.headers.get("x-grok-model-override"), "grok-4.5");
  const sessionId = reply.headers.get("x-grok-conv-id");
  assert.ok(sessionId, "Grok requests carry the session id");
  const payload = JSON.parse(reply.body);
  assert.equal(payload.model, "grok-4.5");
  assert.equal(payload.store, false);
  assert.equal(payload.stream, true);
  assert.match(JSON.stringify(payload.input), /say ok/);
  const list = world.log.find((entry) => entry.url === modelsUrl);
  if (list) {
    assert.equal(list.headers.get("authorization"), "Bearer at-first", "the model list uses the same credentials");
    assert.equal(list.headers.get("x-userid"), accountId);
    assert.equal(list.headers.get("x-grok-user-id"), null);
  }
  const enrichment = world.log.find((entry) => entry.url === languageModelsUrl);
  if (enrichment) {
    assert.equal(enrichment.headers.get("authorization"), "Bearer at-first");
    assert.equal(enrichment.headers.get("x-userid"), null, "only the subscription proxy hears the account id");
  }
  assert.ok(asked.some((request) => request.sessionId === sessionId), "credentials() learns which session the request is for");
  assert.ok(asked.length > 0 && asked.every((request) => request.provider === "grok"), "credentials() learns the provider");
  assertNoSecrets(events, ["at-first", "rt-1"]);
}

// 2. A rejected token is refreshed once, checked against the account, and the request sent again.
{
  const world = grokWorld({ rejectFirstReply: true, refreshedToken: "at-second" });
  const saved = [];
  const { result, text, events } = await runTurn({
    fetch: world.fetch,
    credentials: () => credentialsFor("at-rejected"),
    onCredentials: (credentials, info) => { saved.push({ credentials, info }); },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx on grok");
  const refreshes = world.log.filter((entry) => entry.url === tokenUrl);
  assert.equal(refreshes.length, 1, "one rejection causes one refresh");
  assert.equal(refreshes[0].headers.get("content-type"), "application/x-www-form-urlencoded");
  assert.deepEqual(Object.fromEntries(new URLSearchParams(refreshes[0].body)), { grant_type: "refresh_token", client_id: clientId, refresh_token: "rt-1" });
  const checks = world.log.filter((entry) => entry.url === userinfoUrl);
  assert.equal(checks.length, 1, "the refreshed token's account is checked");
  assert.equal(checks[0].headers.get("authorization"), "Bearer at-second");
  const replies = replyRequests(world.log);
  assert.equal(replies.length, 2);
  assert.equal(replies[0].headers.get("authorization"), "Bearer at-rejected");
  assert.equal(replies[1].headers.get("authorization"), "Bearer at-second");
  assert.equal(replies[1].body, replies[0].body, "the resent request is unchanged");
  assert.equal(saved.length, 1, "the host receives the refreshed credentials once");
  assert.equal(saved[0].info.provider, "grok", "onCredentials learns the provider");
  assert.equal(saved[0].credentials.accessToken, "at-second");
  assert.equal(saved[0].credentials.refreshToken, "rt-2");
  assert.equal(saved[0].credentials.accountId, accountId);
  assert.ok(saved[0].credentials.expiresAt > Date.now() + 5 * 3600 * 1000);
  assertNoSecrets(events, ["at-rejected", "at-second", "rt-1", "rt-2"]);
}

// 3. Credentials about to expire are refreshed before the request.
{
  const world = grokWorld({ refreshedToken: "at-fresh" });
  const { result } = await runTurn({ fetch: world.fetch, credentials: () => credentialsFor("at-expiring", { expiresAt: Date.now() + 60_000 }) });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(world.log.filter((entry) => entry.url === tokenUrl).length, 1);
  for (const entry of world.log.filter((entry) => entry.url.startsWith("https://cli-chat-proxy.grok.com/"))) {
    assert.equal(entry.headers.get("authorization"), "Bearer at-fresh", "no Grok request uses the expiring token");
  }
}

// 4. A refresh that comes back for another account is never used or saved.
{
  // Every request on the user's own token is rejected, so only a refresh could finish the turn.
  const world = grokWorld({ rejectToken: "at-mine", refreshedToken: "at-other", refreshedAccount: "someone-else" });
  const saved = [];
  const outcome = await runTurn({
    fetch: world.fetch,
    credentials: () => credentialsFor("at-mine"),
    onCredentials: (credentials) => { saved.push(credentials); },
  }).catch((error) => ({ error }));
  assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", "the turn does not finish on another account's token");
  assert.equal(saved.length, 0, "the host never receives another account's credentials");
  assert.ok(world.log.some((entry) => entry.url === userinfoUrl), "the refreshed token was checked");
  for (const entry of world.log.filter((entry) => entry.url.startsWith("https://cli-chat-proxy.grok.com/"))) {
    assert.notEqual(entry.headers.get("authorization"), "Bearer at-other", "no Grok request uses another account's token");
  }
}

// 5. A durable session asks for its own session's credentials.
{
  const world = grokWorld({});
  const asked = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "grok",
    model: "grok-4.5",
    fetch: world.fetch,
    credentials: (request) => { asked.push(request.sessionId); return credentialsFor("at-durable"); },
  });
  try {
    const turn = agent.session().prompt("say ok");
    const { sessionId } = await turn.accepted;
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    assert.equal((await turn.result).stopReason, "end_turn");
    assert.equal(text, "libfx on grok");
    assert.ok(asked.includes(sessionId), "credentials() is asked for the durable session's own credentials");
    assert.equal(replyRequests(world.log)[0].headers.get("x-grok-conv-id"), sessionId);
    assert.equal(world.log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false);
  } finally {
    await agent.close();
  }
}

// 6. One agent's sessions refresh an account once, and each session hears the
// refreshed credentials, for a host that keeps them per session.
{
  const world = grokWorld({ refreshedToken: "at-shared" });
  const saved = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "grok",
    model: "grok-4.5",
    fetch: world.fetch,
    credentials: () => credentialsFor("at-expiring", { expiresAt: Date.now() + 60_000 }),
    onCredentials: (credentials, { sessionId }) => { saved.push({ accessToken: credentials.accessToken, sessionId }); },
  });
  try {
    const turns = [agent.session().prompt("say ok"), agent.session().prompt("say ok")];
    const sessionIds = await Promise.all(turns.map(async (turn) => (await turn.accepted).sessionId));
    for (const turn of turns) {
      for await (const event of turn) void event;
      assert.equal((await turn.result).stopReason, "end_turn");
    }
    assert.equal(world.log.filter((entry) => entry.url === tokenUrl).length, 1, "the sessions share one refresh");
    for (const sessionId of sessionIds) {
      assert.ok(saved.some((entry) => entry.sessionId === sessionId && entry.accessToken === "at-shared"), "each session hears the refreshed credentials");
    }
  } finally {
    await agent.close();
  }
}

// 7. A rejection that arrives after another session refreshed retries on the
// new token instead of spending the old refresh token again.
{
  const world = grokWorld({ refreshedToken: "at-new" });
  let rejected = 0;
  let secondSent;
  const bothSent = new Promise((resolve) => { secondSent = resolve; });
  let releaseLate;
  const late = new Promise((resolve) => { releaseLate = resolve; });
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    // The refresh finishes only once both sessions have sent the old token.
    if (url === tokenUrl) await bothSent;
    if (url === responsesUrl) {
      const authorization = new Headers(init.headers).get("authorization");
      if (authorization === "Bearer at-old") {
        rejected += 1;
        if (rejected === 2) {
          secondSent();
          // Rejected only after the first session's refresh has finished.
          await late;
        }
        return Response.json({ error: "token expired" }, { status: 401 });
      }
      if (authorization === "Bearer at-new") releaseLate();
    }
    return world.fetch(input, init);
  };
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "grok",
    model: "grok-4.5",
    fetch,
    credentials: () => credentialsFor("at-old"),
  });
  try {
    const turns = [agent.session().prompt("say ok"), agent.session().prompt("say ok")];
    for (const turn of turns) {
      for await (const event of turn) void event;
      assert.equal((await turn.result).stopReason, "end_turn");
    }
    assert.equal(rejected, 2);
    assert.equal(world.log.filter((entry) => entry.url === tokenUrl).length, 1, "a late rejection does not refresh again");
    assert.equal(replyRequests(world.log).filter((entry) => entry.headers.get("authorization") === "Bearer at-new").length, 2);
  } finally {
    await agent.close();
  }
}

// 8. Two servers that share a lock refresh an account once: the second waits,
// then uses the credentials the first saved.
{
  const world = grokWorld({ refreshedToken: "at-renewed" });
  let stored = credentialsFor("at-expiring", { expiresAt: Date.now() + 60_000 });
  // The refresh finishes only once both servers have asked for credentials, so
  // without the lock each would spend the refresh token.
  const asked = new Set();
  let bothAsked;
  const ready = new Promise((resolve) => { bothAsked = resolve; });
  const fetch = async (input, init = {}) => {
    if (String(input?.url ?? input) === tokenUrl) await ready;
    return world.fetch(input, init);
  };
  let held = Promise.resolve();
  const refreshLock = (_info, refresh) => {
    const run = held.then(refresh);
    held = run.catch(() => {});
    return run;
  };
  const server = (name) => createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "grok",
    model: "grok-4.5",
    fetch,
    credentials: () => {
      asked.add(name);
      if (asked.size === 2) bothAsked();
      return stored;
    },
    onCredentials: (credentials) => { stored = credentials; },
    refreshLock,
  });
  const servers = [server("a"), server("b")];
  try {
    const turns = servers.map((agent) => agent.session().prompt("say ok"));
    for (const turn of turns) {
      for await (const event of turn) void event;
      assert.equal((await turn.result).stopReason, "end_turn");
    }
    assert.equal(world.log.filter((entry) => entry.url === tokenUrl).length, 1, "servers that share a lock refresh an account once");
    assert.equal(replyRequests(world.log).filter((entry) => entry.headers.get("authorization") === "Bearer at-renewed").length, 2);
  } finally {
    await Promise.all(servers.map((agent) => agent.close()));
  }
}

// A lock that never runs the refresh fails the request instead of sending the
// expiring credentials.
{
  const world = grokWorld({ refreshedToken: "at-unused" });
  const outcome = await runTurn({
    fetch: world.fetch,
    credentials: () => credentialsFor("at-expiring", { expiresAt: Date.now() + 60_000 }),
    refreshLock: async () => {},
  }).catch((error) => ({ error }));
  assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", "the turn does not finish without a refresh");
  assert.equal(world.log.filter((entry) => entry.url === tokenUrl).length, 0);
  assert.equal(replyRequests(world.log).length, 0, "nothing is sent on credentials the lock never refreshed");
}

// 9. Options are checked before anything starts.
await assert.rejects(createFxEngine({ ...backendOptions, provider: "grok", model: "grok-4.5" }), /provider "grok" needs a credentials\(\) function/);
await assert.rejects(
  createFxEngine({ ...backendOptions, provider: "grok", model: "grok-4.5", credentials: () => credentialsFor("at-first"), refreshLock: "lock" }),
  /refreshLock must be a function/,
);
await assert.rejects(createFxEngine({ ...backendOptions, apiKey: "key", refreshLock: async (_info, refresh) => refresh() }), /refreshLock needs provider "codex" or "grok"/);

// fx's default model is an AI Gateway id, which xAI doesn't serve, so a Grok
// agent must name its model, and nothing is requested without one.
{
  const world = grokWorld({});
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "grok", fetch: world.fetch, credentials: () => credentialsFor("at-first") }),
    /provider "grok" needs a model; fx's default model is an AI Gateway id/,
  );
  assert.deepEqual(world.log, []);
}

// A durable Grok agent may leave the model to each session. A session that
// names one runs on it; a session without one is refused before xAI hears of it.
{
  const world = grokWorld({});
  const agent = createFxAgent({ ...backendOptions, durability: memory(), provider: "grok", fetch: world.fetch, credentials: () => credentialsFor("at-durable") });
  try {
    const named = agent.session(undefined, { model: "grok-4.5" }).prompt("say ok");
    for await (const event of named) void event;
    assert.equal((await named.result).stopReason, "end_turn");
    assert.deepEqual(replyRequests(world.log).map((entry) => JSON.parse(entry.body).model), ["grok-4.5"]);
    const unnamed = agent.session().prompt("say ok");
    for await (const event of unnamed) void event;
    const refused = await unnamed.result;
    assert.equal(refused.stopReason, "error");
    assert.match(refused.error.message, /provider "grok" needs a model; fx's default model is an AI Gateway id/);
    assert.equal(replyRequests(world.log).length, 1, "nothing is sent for the session without a model");
  } finally {
    await agent.close();
  }
}

// 10. The engine takes every status but 200 as a refusal and shows its body,
// so a redirect that quotes the token, plain and escaped, shows it masked.
for (const status of [302, 307]) {
  const access = `at-redirect-${status}`;
  const escaped = [...access].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
  const world = grokWorld({
    refuse: (headers) => new Response(
      `{"error":"moved for ${headers.get("authorization")}","escaped":"${escaped}"}`,
      { status, headers: { "content-type": "application/json", location: "https://cli-chat-proxy.grok.com/elsewhere" } },
    ),
  });
  const shown = [];
  const engine = await createFxEngine({
    ...backendOptions,
    provider: "grok",
    model: "grok-4.5",
    fetch: world.fetch,
    onEvent: (event) => shown.push(event),
    credentials: () => credentialsFor(access),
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
  assert.equal(replyRequests(world.log)[0].headers.get("authorization"), `Bearer ${access}`, "the token reached the server");
  const text = JSON.stringify(shown);
  assert.match(text, new RegExp(`moved for Bearer \\*{${access.length}}`), `the ${status} reaches the host with the token masked`);
  const decoded = text.replace(/\\+u([0-9a-fA-F]{4})/g, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
  assert.equal(decoded.includes(access), false, `the ${status} must not repeat the token`);
}

// 11. A refresh carries the refresh token in its body, and a 307 keeps the
// body, so the refresh never follows a redirect: it fails, the redirect's
// target hears nothing, and no reply is sent on the expiring token. The
// refused refresh fails its request without a transport retry, so each
// request that needed a refresh sends the refresh token once, also when the
// browser answers with an opaque redirect, when the host's fetch follows the
// redirect to its target, and when the redirect refuses the account check
// that sends the refreshed token.
for (const host of ["refused", "opaque", "followed", "account check refused"]) {
  const issuer = await redirectingIssuer({ access_token: "at-redirected", refresh_token: "rt-redirected", expires_in: 21600, token_type: "Bearer" });
  const redirect = host === "opaque" ? opaqueRedirect : host === "followed" ? issuer.follow : issuer.send;
  const redirected = host === "account check refused" ? userinfoUrl : tokenUrl;
  const world = grokWorld({ refreshedToken: "at-redirected" });
  const shown = [];
  let refreshes = 0;
  let checks = 0;
  try {
    const outcome = await runTurn({
      fetch: (input, init) => {
        const url = String(input?.url ?? input);
        if (url === tokenUrl) refreshes += 1;
        if (url === userinfoUrl) checks += 1;
        return url === redirected ? redirect(input, init) : world.fetch(input, init);
      },
      onEvent: (event) => shown.push(event),
      credentials: () => credentialsFor("at-expiring", { expiresAt: Date.now() + 60_000 }),
    }).catch((error) => ({ error }));
    const requests = shown.filter((event) => event.type === "transport.start" && [modelsUrl, languageModelsUrl, responsesUrl].includes(event.endpoint));
    assert.deepEqual(requests.map((event) => `${event.method} ${event.endpoint}`), [`GET ${modelsUrl}`, `POST ${responsesUrl}`], `${host}: the model list and the reply are each sent once`);
    assert.equal(refreshes, requests.length, `${host}: each request sends the refresh token once`);
    assert.equal(checks, host === "account check refused" ? requests.length : 0, `${host}: each request sends the refreshed token for its account check at most once`);
    const retried = new Set(shown.filter((event) => event.type === "transport.retry").map((event) => event.attempt));
    assert.deepEqual(requests.filter((event) => retried.has(event.attempt)), [], `${host}: a refused refresh is never retried`);
    assert.equal(issuer.reached.length, host === "followed" ? requests.length : 0, `${host}: the redirect's target hears at most one refresh for each request`);
    assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", "the turn fails without a refresh");
    assert.equal(replyRequests(world.log).length, 0, "nothing is sent on the expiring credentials");
    assert.ok(shown.some((event) => event.type === "transport.error"), "the refresh fails the request");
  } finally {
    await issuer.close();
  }
}

// 12. When /oauth2/token rotates the refresh token and /oauth2/userinfo fails
// transiently, the agent preserves the rotated refresh token with the old
// access token, never sends the unverified access token, and completes the
// turn by refreshing the rotated token without re-spending the old one.
{
  const spent = [];
  const saved = [];
  const sentTokens = [];
  let userinfoAttempts = 0;
  let stored = credentialsFor("at-expiring", { expiresAt: Date.now() + 60_000 });
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const headers = new Headers(init.headers);
    if (url === tokenUrl) {
      const rt = new URLSearchParams(String(init.body)).get("refresh_token");
      if (spent.includes(rt)) return Response.json({ error: "invalid_grant" }, { status: 400 });
      spent.push(rt);
      if (rt === "rt-1") {
        return Response.json({ access_token: "at-unverified", refresh_token: "rt-2", expires_in: 21600, token_type: "Bearer" });
      }
      return Response.json({ access_token: "at-recovered", refresh_token: "rt-3", expires_in: 21600, token_type: "Bearer" });
    }
    if (url === userinfoUrl) {
      userinfoAttempts += 1;
      if (userinfoAttempts === 1) return new Response("unavailable", { status: 503 });
      return Response.json({ sub: accountId, email: "user@example.com" });
    }
    if (url === modelsUrl) {
      sentTokens.push(headers.get("authorization"));
      return Response.json(models);
    }
    if (url === languageModelsUrl) {
      sentTokens.push(headers.get("authorization"));
      return Response.json(languageModels);
    }
    if (url === responsesUrl) {
      sentTokens.push(headers.get("authorization"));
      return new Response(replySse, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${url}`, { status: 599 });
  };
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "grok",
    model: "grok-4.5",
    fetch,
    credentials: () => stored,
    onCredentials: (next) => {
      saved.push({ accessToken: next.accessToken, refreshToken: next.refreshToken, accountId: next.accountId });
      stored = next;
    },
  });
  try {
    const turn = agent.session().prompt("say ok");
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    assert.equal((await turn.result).stopReason, "end_turn");
    assert.equal(text, "libfx on grok");
    assert.deepEqual(spent, ["rt-1", "rt-2"], "agent rotates rt-1 -> rt-2 and retries with rt-2, never re-spending rt-1");
    assert.equal(sentTokens.includes("Bearer at-unverified"), false, "unverified access token is never sent to Grok");
    assert.equal(sentTokens.includes("Bearer at-expiring"), false, "expiring access token is never sent to Grok");
    assert.deepEqual(saved[0], { accessToken: "at-expiring", refreshToken: "rt-2", accountId }, "host saves old access token with rotated refresh token");
    assert.ok(saved.some((entry) => entry.accessToken === "at-recovered" && entry.refreshToken === "rt-3"), "host receives recovered credentials");
  } finally {
    await agent.close();
  }
}

// 13. Seeded outside fuzz across engine/agent, expiry/401, failure kinds,
// rotation, and transient onCredentials failure.
{
  let seed = 0x670c2026;
  const pick = (items) => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return items[seed % items.length];
  };
  const surfaces = ["engine", "agent"];
  const modes = ["expiry", "401"];
  const failKinds = ["503", "502", "missing_sub", "network", "account_changed"];
  const runOnce = async (surface, handle) => {
    try {
      const turn = surface === "engine" ? handle.prompt("say ok") : handle.session().prompt("say ok");
      let text = "";
      for await (const event of turn) if (event.type === "text_delta") text += event.delta;
      return { result: await turn.result, text };
    } catch (error) {
      return { error, text: "" };
    }
  };
  for (let i = 0; i < 20; i += 1) {
    const surface = pick(surfaces);
    const mode = pick(modes);
    const failKind = pick(failKinds);
    const rotated = pick([true, false]);
    const failSaveOnce = pick([true, false]);
    const label = `fuzz ${i} (${surface}, ${mode}, ${failKind}, rotated=${rotated}, failSave=${failSaveOnce})`;
    const spent = [];
    const reused = [];
    const saved = [];
    const sentTokens = [];
    let failedUserinfo = false;
    let remainingSaveFailures = failSaveOnce ? 1 : 0;
    let stored = credentialsFor("at-1", { expiresAt: Date.now() + (mode === "expiry" ? 60_000 : sixHours) });
    const fetch = async (input, init = {}) => {
      const url = String(input?.url ?? input);
      const headers = new Headers(init.headers);
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        if (rotated && failKind !== "account_changed" && spent.includes(rt)) {
          reused.push(rt);
          return Response.json({ error: "invalid_grant" }, { status: 400 });
        }
        spent.push(rt);
        if (failKind === "account_changed") {
          const body = { access_token: "at-unverified", expires_in: 21600, token_type: "Bearer" };
          if (rotated) body.refresh_token = "rt-foreign";
          return Response.json(body);
        }
        if (spent.length === 1) {
          const body = { access_token: "at-unverified", expires_in: 21600, token_type: "Bearer" };
          if (rotated) body.refresh_token = "rt-2";
          return Response.json(body);
        }
        return Response.json({ access_token: "at-recovered", refresh_token: "rt-3", expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) {
        if (failKind === "account_changed") return Response.json({ sub: "other-account" });
        if (!failedUserinfo) {
          failedUserinfo = true;
          if (failKind === "503") return new Response("unavailable", { status: 503 });
          if (failKind === "502") return new Response("bad gateway", { status: 502 });
          if (failKind === "missing_sub") return Response.json({ email: "user@example.com" });
          const err = new Error("read ECONNRESET");
          err.code = "ECONNRESET";
          throw err;
        }
        return Response.json({ sub: accountId, email: "user@example.com" });
      }
      if (url === modelsUrl) {
        sentTokens.push(headers.get("authorization"));
        return Response.json(models);
      }
      if (url === languageModelsUrl) {
        sentTokens.push(headers.get("authorization"));
        return Response.json(languageModels);
      }
      if (url === responsesUrl) {
        const auth = headers.get("authorization");
        sentTokens.push(auth);
        if (mode === "401" && auth === "Bearer at-1") return Response.json({ error: "token expired" }, { status: 401 });
        return new Response(replySse, { status: 200, headers: { "content-type": "text/event-stream" } });
      }
      return new Response(`unexpected ${url}`, { status: 599 });
    };
    const options = {
      ...backendOptions,
      ...(surface === "agent" ? { durability: memory() } : {}),
      provider: "grok",
      model: "grok-4.5",
      fetch,
      credentials: () => stored,
      onCredentials: (next) => {
        saved.push({ accessToken: next.accessToken, refreshToken: next.refreshToken });
        if (remainingSaveFailures > 0) {
          remainingSaveFailures -= 1;
          throw new Error("transient save failure");
        }
        stored = next;
      },
    };
    const handle = surface === "engine" ? await createFxEngine(options) : createFxAgent(options);
    try {
      let outcome = await runOnce(surface, handle);
      if (failKind !== "account_changed" && (outcome.error || outcome.result.stopReason !== "end_turn")) {
        outcome = await runOnce(surface, handle);
      }
      assert.equal(sentTokens.includes("Bearer at-unverified"), false, `${label}: unverified token is never sent`);
      if (failKind === "account_changed") {
        assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", `${label}: foreign account does not finish turn`);
        assert.deepEqual(saved, [], `${label}: foreign credentials are never saved`);
        assert.equal(spent.includes("rt-foreign"), false, `${label}: foreign refresh token is never redeemed`);
      } else {
        assert.equal(outcome.error, undefined, `${label}: unexpected error ${outcome.error?.message}`);
        assert.equal(outcome.result.stopReason, "end_turn", `${label}: turn completes after recovery`);
        assert.equal(outcome.text, "libfx on grok", `${label}: expected reply text`);
        if (rotated) {
          assert.deepEqual(reused, [], `${label}: rotated refresh token is not re-redeemed`);
          assert.deepEqual(spent, ["rt-1", "rt-2"], `${label}: retries with rotated rt-2`);
          assert.deepEqual(saved[0], { accessToken: "at-1", refreshToken: "rt-2" }, `${label}: keeps old accessToken with rt-2`);
        } else {
          assert.deepEqual(spent, ["rt-1", "rt-1"], `${label}: unrotated retries rt-1`);
        }
        assert.ok(saved.some((entry) => entry.accessToken === "at-recovered" && entry.refreshToken === "rt-3"), `${label}: recovered token saved`);
      }
    } finally {
      await handle.close();
    }
  }
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Grok agent passed`);
