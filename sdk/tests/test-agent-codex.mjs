#!/usr/bin/env node
// A Codex (ChatGPT plan) agent: the engine's requests reach Codex through the
// host fetch with the host's ChatGPT credentials, refreshed when needed, and
// never touch AI Gateway. No network: every request is answered here.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, createFxEngine, memory, supportsJspi } from "../node.js";
import { opaqueRedirect, redirectingIssuer } from "./redirecting-issuer.mjs";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-agent-codex.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const pins = await readFile(resolve(scriptDir, "../../src/core/gateway/provider_versions.zig"), "utf8");
const codexClientVersion = pins.match(/pub const codex_client_version = "(\d+\.\d+\.\d+)";/)[1];
const backendOptions = {
  backend,
  nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
  ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
};

const accountId = "acct-fixture";
const tenDays = 864000;
function jwt(label, expiresInSeconds, id = accountId) {
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  return `${part({ alg: "none" })}.${part({
    exp: Math.floor(Date.now() / 1000) + expiresInSeconds,
    "https://api.openai.com/auth": { chatgpt_account_id: id, chatgpt_plan_type: "business" },
    label,
  })}.signature`;
}

const models = {
  models: [
    { slug: "gpt-6.1-sol", visibility: "list", supported_in_api: true, priority: 1, supported_reasoning_levels: [{ effort: "low" }, { effort: "high" }], additional_speed_tiers: [], input_modalities: ["text", "image"], context_window: 272000 },
    { slug: "gpt-5.6-luna", visibility: "list", supported_in_api: true, priority: 2, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 },
  ],
};
const replySse =
  'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message"}}\n\n' +
  'data: {"type":"response.output_text.delta","output_index":0,"delta":"libfx ok"}\n\n' +
  'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":23,"output_tokens":7}}}\n\n';

/** A host fetch that plays Codex and OpenAI's token endpoint. `refuse(headers)` answers every reply request. */
function codexWorld({ rejectFirstReply = false, rejectToken, refreshedToken, refreshedRefreshToken = "rt-2", reply = replySse, refuse }) {
  const log = [];
  let replies = 0;
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    const method = (init.method ?? "GET").toUpperCase();
    const headers = new Headers(init.headers);
    const body = init.body === undefined ? undefined : typeof init.body === "string" ? init.body : new TextDecoder().decode(init.body);
    log.push({ method, url, headers, body });
    if (url === `https://chatgpt.com/backend-api/codex/models?client_version=${codexClientVersion}`) return Response.json(models);
    if (url === "https://auth.openai.com/oauth/token" && method === "POST") {
      return Response.json({ access_token: refreshedToken, refresh_token: refreshedRefreshToken, expires_in: tenDays });
    }
    if (url === "https://chatgpt.com/backend-api/codex/responses" && method === "POST") {
      replies += 1;
      if (refuse) return refuse(headers);
      if (rejectToken && headers.get("authorization") === `Bearer ${rejectToken}`) return Response.json({ detail: "token expired" }, { status: 401 });
      if (rejectFirstReply && replies === 1) return Response.json({ detail: "token expired" }, { status: 401 });
      return new Response(reply, { status: 200, headers: { "content-type": "text/event-stream" } });
    }
    return new Response(`unexpected ${method} ${url}`, { status: 599 });
  };
  return { fetch, log };
}

async function runTurn(options) {
  const events = [];
  const engine = await createFxEngine({ ...backendOptions, provider: "codex", model: "gpt-6.1-sol", onEvent: (event) => events.push(event), ...options });
  try {
    const turn = engine.prompt("say ok");
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    return { result: await turn.result, text, events };
  } finally {
    await engine.close();
  }
}

const replyRequests = (log) => log.filter((entry) => entry.url === "https://chatgpt.com/backend-api/codex/responses");
const assertNoSecrets = (value, secrets) => {
  const text = JSON.stringify(value, (_key, entry) => (
    entry instanceof Error ? { name: entry.name, message: entry.message, stack: entry.stack, cause: entry.cause, ...entry } : entry
  ));
  for (const secret of secrets) assert.equal(text.includes(secret), false, "libfx diagnostics must not expose ChatGPT credentials");
};

// 1. A Codex turn on the host's credentials, with no Gateway request.
{
  const access = jwt("first", tenDays);
  const world = codexWorld({ refreshedToken: jwt("unused", tenDays) });
  const asked = [];
  const { result, text, events } = await runTurn({
    fetch: world.fetch,
    credentials: (request) => { asked.push(request); return { accessToken: access, refreshToken: "rt-1" }; },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx ok");
  assert.equal(world.log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false, "a Codex agent must not call AI Gateway");
  assert.equal(world.log.some((entry) => entry.url.startsWith("https://registry.npmjs.org/")), false, "the Codex client version is pinned, not looked up");
  assert.equal(world.log.some((entry) => entry.url.startsWith("https://auth.openai.com/")), false, "fresh credentials need no refresh");
  const [reply] = replyRequests(world.log);
  assert.ok(reply, "the turn must reach Codex");
  assert.equal(reply.headers.get("authorization"), `Bearer ${access}`);
  assert.equal(reply.headers.get("chatgpt-account-id"), accountId);
  assert.equal(reply.headers.get("originator"), "fx");
  assert.equal(reply.headers.get("OpenAI-Beta"), "responses=experimental");
  const sessionId = reply.headers.get("session-id");
  assert.ok(sessionId, "Codex requests carry the session id");
  assert.equal(reply.headers.get("x-client-request-id"), sessionId);
  const payload = JSON.parse(reply.body);
  assert.equal(payload.model, "gpt-6.1-sol");
  assert.equal(payload.store, false);
  assert.equal(payload.stream, true);
  assert.match(JSON.stringify(payload.input), /say ok/);
  const models = world.log.find((entry) => entry.url.startsWith("https://chatgpt.com/backend-api/codex/models"));
  if (models) {
    assert.equal(models.headers.get("authorization"), `Bearer ${access}`, "the model list uses the same credentials");
    assert.equal(models.headers.get("chatgpt-account-id"), accountId);
  }
  assert.ok(asked.some((request) => request.sessionId === sessionId), "credentials() learns which session the request is for");
  assert.ok(asked.length > 0 && asked.every((request) => request.provider === "codex"), "credentials() learns the provider");
  assertNoSecrets(events, [access, "rt-1"]);
}

// 2. A rejected token is refreshed once and the request sent again.
{
  const first = jwt("rejected", tenDays);
  const second = jwt("refreshed", tenDays);
  const world = codexWorld({ rejectFirstReply: true, refreshedToken: second });
  const saved = [];
  const { result, text, events } = await runTurn({
    fetch: world.fetch,
    credentials: () => ({ accessToken: first, refreshToken: "rt-1" }),
    onCredentials: (credentials, info) => { saved.push({ credentials, info }); },
  });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(text, "libfx ok");
  const refreshes = world.log.filter((entry) => entry.url === "https://auth.openai.com/oauth/token");
  assert.equal(refreshes.length, 1, "one rejection causes one refresh");
  assert.deepEqual(JSON.parse(refreshes[0].body), { client_id: "app_EMoamEEZ73f0CkXaXp7hrann", grant_type: "refresh_token", refresh_token: "rt-1" });
  const replies = replyRequests(world.log);
  assert.equal(replies.length, 2);
  assert.equal(replies[0].headers.get("authorization"), `Bearer ${first}`);
  assert.equal(replies[1].headers.get("authorization"), `Bearer ${second}`);
  assert.equal(replies[1].body, replies[0].body, "the resent request is unchanged");
  assert.equal(saved.length, 1, "the host receives the refreshed credentials once");
  assert.equal(saved[0].credentials.accessToken, second);
  assert.equal(saved[0].info.provider, "codex", "onCredentials learns the provider");
  assert.equal(saved[0].credentials.refreshToken, "rt-2");
  assert.equal(saved[0].credentials.accountId, accountId);
  assert.ok(saved[0].credentials.expiresAt > Date.now() + 9 * 24 * 3600 * 1000);
  assertNoSecrets(events, [first, second, "rt-1", "rt-2"]);
}

// 3. Credentials about to expire are refreshed before the request.
{
  const expiring = jwt("expiring", 60);
  const fresh = jwt("fresh", tenDays);
  const world = codexWorld({ refreshedToken: fresh });
  const { result } = await runTurn({ fetch: world.fetch, credentials: () => ({ accessToken: expiring, refreshToken: "rt-1" }) });
  assert.equal(result.stopReason, "end_turn");
  assert.equal(world.log.filter((entry) => entry.url === "https://auth.openai.com/oauth/token").length, 1);
  for (const entry of world.log.filter((entry) => entry.url.startsWith("https://chatgpt.com/"))) {
    assert.equal(entry.headers.get("authorization"), `Bearer ${fresh}`, "no Codex request uses the expiring token");
  }
}

// 5. A durable session asks for its own session's credentials.
{
  const access = jwt("durable", tenDays);
  const world = codexWorld({ refreshedToken: jwt("unused", tenDays) });
  const asked = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "codex",
    model: "gpt-6.1-sol",
    fetch: world.fetch,
    credentials: (request) => { asked.push(request.sessionId); return { accessToken: access, refreshToken: "rt-1" }; },
  });
  try {
    const turn = agent.session().prompt("say ok");
    const { sessionId } = await turn.accepted;
    let text = "";
    for await (const event of turn) if (event.type === "text_delta") text += event.delta;
    assert.equal((await turn.result).stopReason, "end_turn");
    assert.equal(text, "libfx ok");
    assert.ok(asked.includes(sessionId), "credentials() is asked for the durable session's own credentials");
    assert.equal(replyRequests(world.log)[0].headers.get("session-id"), sessionId);
    assert.equal(world.log.some((entry) => entry.url.includes("ai-gateway.vercel.sh")), false);
  } finally {
    await agent.close();
  }
}

// 4. Options are checked before anything starts.
await assert.rejects(createFxEngine({ ...backendOptions, provider: "codex", model: "gpt-6.1-sol" }), /needs a credentials\(\) function/);
await assert.rejects(createFxEngine({ ...backendOptions, provider: "custom", apiKey: "key" }), /provider must be "gateway", "google", "codex", "grok" or a custom provider/);
await assert.rejects(createFxEngine({ ...backendOptions, apiKey: "key", credentials: () => ({}) }), /credentials needs provider "google", "codex", "grok" or a custom provider/);
await assert.rejects(createFxEngine({ ...backendOptions, apiKey: "key", onCredentials: () => {} }), /onCredentials needs provider "codex"/);
await assert.rejects(createFxEngine({ ...backendOptions }), /apiKey is required/);

// fx's default model is an AI Gateway id, which Codex doesn't serve, so a
// Codex agent must name its model, and nothing is requested without one.
{
  const world = codexWorld({});
  await assert.rejects(
    createFxEngine({ ...backendOptions, provider: "codex", fetch: world.fetch, credentials: () => ({ accessToken: "at-first", refreshToken: "rt-1" }) }),
    /provider "codex" needs a model; fx's default model is an AI Gateway id/,
  );
  assert.deepEqual(world.log, []);
}

// 6. A reply that spends its whole output limit with nothing to show gets a
// note to take a smaller step, up to two notes in a row. Codex picks its own
// output limit and the request never carries one, and each resend keeps the
// configured effort.
{
  const cutOff =
    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"reasoning"}}\n\n' +
    'data: {"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"usage":{"input_tokens":23,"output_tokens":4096}}}\n\n';
  const cutOffTurn = async (model) => {
    const access = jwt("limit", tenDays);
    const world = codexWorld({ refreshedToken: jwt("unused", tenDays), reply: cutOff });
    const seen = [];
    const engine = await createFxEngine({
      ...backendOptions,
      provider: "codex",
      model,
      fetch: world.fetch,
      onEvent: (event) => seen.push(event),
      credentials: () => ({ accessToken: access, refreshToken: "rt-1" }),
    });
    try {
      const turn = engine.prompt("say ok");
      for await (const event of turn) seen.push(event);
      assert.equal((await turn.result).stopReason, "max_output_tokens");
    } finally {
      await engine.close();
    }
    return { requests: replyRequests(world.log).map((entry) => JSON.parse(entry.body)), shown: JSON.stringify(seen) };
  };

  // Each reply cut before any text gets a note to take a smaller step, and
  // the third in a row ends the turn.
  const atLow = await cutOffTurn({ id: "gpt-5.6-luna", effort: "low" });
  assert.equal(atLow.requests.length, 3, "two notes, then the third cut reply ends the turn");
  assert.ok(JSON.stringify(atLow.requests[1]).includes("before any text or tool call"), "the request after a cut carries the note");
  assert.ok(atLow.shown.includes("Asking the model to take a smaller step."), "the notice says what fx asks");
  assert.equal(atLow.shown.includes("at low effort"), false, "an effort already at low is not lowered");

  const unset = await cutOffTurn("gpt-5.6-luna");
  assert.equal(unset.requests.length, 3, "two notes, then the third cut reply ends the turn");
  assert.equal(unset.requests[0].reasoning?.effort, undefined);
  assert.equal(unset.requests[1].reasoning?.effort, undefined, "the step after the first note keeps the configured effort");
  assert.equal(unset.requests[2].reasoning?.effort, undefined, "the step after the second note keeps the configured effort");
  assert.ok(unset.shown.includes("Asking the model to take a smaller step."), "the notice says what fx asks");
  assert.equal(unset.shown.includes("at low effort"), false, "the notice does not claim the effort was lowered");
  assert.equal(unset.shown.includes("The next requests allow"), false, "the notice does not claim a limit Codex never gets");
}

// 7. The engine takes every status but 200 as a refusal and shows its body, so
// a redirect that quotes the token, plain and escaped, shows it masked.
for (const status of [302, 307]) {
  const access = jwt(`redirect-${status}`, tenDays);
  const escaped = [...access].map((char) => `\\u${char.charCodeAt(0).toString(16).padStart(4, "0")}`).join("");
  const world = codexWorld({
    refuse: (headers) => new Response(
      `{"detail":"moved for ${headers.get("authorization")}","escaped":"${escaped}"}`,
      { status, headers: { "content-type": "application/json", location: "https://chatgpt.com/elsewhere" } },
    ),
  });
  const shown = [];
  const engine = await createFxEngine({
    ...backendOptions,
    provider: "codex",
    model: "gpt-6.1-sol",
    fetch: world.fetch,
    onEvent: (event) => shown.push(event),
    credentials: () => ({ accessToken: access, refreshToken: "rt-1" }),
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

// 8. A refresh carries the refresh token in its body, and a 307 keeps the
// body, so the refresh never follows a redirect: it fails, the redirect's
// target hears nothing, and no reply is sent on the expiring token. The
// refused refresh fails its request without a transport retry, so each
// request that needed a refresh (the model list and the reply) sends the
// refresh token once, also when the browser answers with an opaque redirect
// or the host's fetch follows the redirect to its target.
for (const host of ["refused", "opaque", "followed"]) {
  const issuer = await redirectingIssuer({ access_token: jwt("redirected", tenDays), refresh_token: "rt-redirected", expires_in: tenDays });
  const redirect = host === "refused" ? issuer.send : host === "opaque" ? opaqueRedirect : issuer.follow;
  const world = codexWorld({ refreshedToken: jwt("unused", tenDays) });
  const expiring = jwt("expiring", 60);
  const shown = [];
  let refreshes = 0;
  try {
    const outcome = await runTurn({
      fetch: (input, init) => {
        if (String(input?.url ?? input) !== "https://auth.openai.com/oauth/token") return world.fetch(input, init);
        refreshes += 1;
        return redirect(input, init);
      },
      onEvent: (event) => shown.push(event),
      credentials: () => ({ accessToken: expiring, refreshToken: "rt-1" }),
    }).catch((error) => ({ error }));
    const requests = shown.filter((event) => event.type === "transport.start" && event.endpoint.startsWith("https://chatgpt.com/backend-api/codex/"));
    assert.deepEqual(requests.map((event) => event.method), ["GET", "POST"], `${host}: the model list and the reply are each sent once`);
    assert.equal(refreshes, requests.length, `${host}: each request sends the refresh token once`);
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

// 9. A host fetch that drops redirect: "manual" follows a 307 on the reply
// request, and the redirect's target answers 401. That answer is not Codex's:
// fx fails the request at once, and neither spends the refresh token nor sends
// new credentials through the same fetch.
{
  const issuer = await redirectingIssuer({ detail: "token expired" }, "application/json", 401);
  const world = codexWorld({ refreshedToken: jwt("refreshed", tenDays) });
  const first = jwt("first", tenDays);
  const saved = [];
  let outcome;
  let elapsed;
  try {
    const startedAt = performance.now();
    outcome = await runTurn({
      fetch: (input, init) => String(input?.url ?? input) === "https://chatgpt.com/backend-api/codex/responses" ? issuer.follow(input, init) : world.fetch(input, init),
      credentials: () => ({ accessToken: first, refreshToken: "rt-1" }),
      onCredentials: (credentials) => { saved.push(credentials); },
    }).catch((error) => ({ error }));
    elapsed = performance.now() - startedAt;
  } finally {
    await issuer.close();
  }
  assert.equal(world.log.filter((entry) => entry.url === "https://auth.openai.com/oauth/token").length, 0, "a redirected 401 must not spend the refresh token");
  assert.equal(issuer.reached.length, 1, "the redirect's target hears the reply request once, and no new credentials");
  assert.deepEqual(saved, [], "no new credentials are saved");
  assert.equal(outcome.error?.message, "HostStreamFailed", "the turn fails as a failed request");
  assert.ok(elapsed < 2_000, `the turn must fail at once, took ${Math.round(elapsed)} ms`);
}

// 10. Codex rejects the first token, the refresh succeeds, and the host fetch
// follows a 307 on the resend to a target that answers 401 with its own body.
// That answer is not Codex's either: the turn fails at once, and neither the
// target's body nor its status reaches the turn. The host keeps one token: a
// new one after the 401 is sent again without a refresh.
{
  const issuer = await redirectingIssuer({ detail: "redirect target refused" }, "application/json", 401);
  const world = codexWorld({ rejectFirstReply: true, refreshedToken: jwt("refreshed", tenDays) });
  const first = jwt("first", tenDays);
  const shown = [];
  let replies = 0;
  let outcome;
  let elapsed;
  try {
    const startedAt = performance.now();
    outcome = await runTurn({
      fetch: (input, init) => String(input?.url ?? input) === "https://chatgpt.com/backend-api/codex/responses" && ++replies === 2
        ? issuer.follow(input, init)
        : world.fetch(input, init),
      credentials: () => ({ accessToken: first, refreshToken: "rt-1" }),
      onEvent: (event) => shown.push(event),
    }).catch((error) => ({ error }));
    elapsed = performance.now() - startedAt;
  } finally {
    await issuer.close();
  }
  assert.equal(world.log.filter((entry) => entry.url === "https://auth.openai.com/oauth/token").length, 1, "the first 401 is refreshed once");
  assert.equal(replies, 2, "the reply request is resent once, and not again");
  assert.equal(issuer.reached.length, 1, "the host's fetch followed the resend");
  assert.equal(outcome.result, undefined, `the target's answer must not end the turn, ended with ${outcome.result?.stopReason}`);
  assert.equal(outcome.error?.message, "HostStreamFailed", "the turn fails as a failed request");
  const text = JSON.stringify(shown);
  assert.equal(text.includes("redirect target refused"), false, "the target's body must not reach the turn");
  assert.equal(/HTTP 401/.test(text), false, "the target's status must not reach the turn");
  assert.ok(elapsed < 2_000, `the turn must fail at once, took ${Math.round(elapsed)} ms`);
}

// 11. A refresh that comes back for another account is never used or saved,
// whether triggered near expiry or after a 401, through both the engine and
// an agent sharing credential memory across sessions.
for (const mode of ["expiry", "401"]) {
  const initial = jwt(`mine-${mode}`, mode === "expiry" ? 60 : tenDays);
  const other = jwt(`other-${mode}`, tenDays, "acct-other");
  const rotated = `rt-other-${mode}`;
  const world = codexWorld({
    ...(mode === "401" ? { rejectToken: initial } : {}),
    refreshedToken: other,
    refreshedRefreshToken: rotated,
  });
  const saved = [];
  const shown = [];
  const outcome = await runTurn({
    fetch: world.fetch,
    onEvent: (event) => shown.push(event),
    credentials: () => ({ accessToken: initial, refreshToken: "rt-1" }),
    onCredentials: (credentials) => { saved.push(credentials); },
  }).catch((error) => ({ error }));
  assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", `${mode}: the turn does not finish on another account's token`);
  assert.ok(world.log.some((entry) => entry.url === "https://auth.openai.com/oauth/token"), `${mode}: refresh was attempted`);
  assert.equal(saved.length, 0, `${mode}: the host never receives another account's credentials`);
  for (const entry of world.log.filter((entry) => entry.url.startsWith("https://chatgpt.com/"))) {
    assert.notEqual(entry.headers.get("authorization"), `Bearer ${other}`, `${mode}: no Codex request uses another account's token`);
    assert.notEqual(entry.headers.get("chatgpt-account-id"), "acct-other", `${mode}: no Codex request carries another account id`);
  }
  assertNoSecrets([shown, outcome.error, outcome.result], [initial, other, "rt-1", rotated]);
}
for (const mode of ["expiry", "401"]) {
  const initial = jwt(`agent-mine-${mode}`, mode === "expiry" ? 60 : tenDays);
  const other = jwt(`agent-other-${mode}`, tenDays, "acct-other");
  const rotated = `rt-agent-other-${mode}`;
  const world = codexWorld({
    ...(mode === "401" ? { rejectToken: initial } : {}),
    refreshedToken: other,
    refreshedRefreshToken: rotated,
  });
  const saved = [];
  const shown = [];
  const agent = createFxAgent({
    ...backendOptions,
    durability: memory(),
    provider: "codex",
    model: "gpt-6.1-sol",
    fetch: world.fetch,
    onEvent: (event) => shown.push(event),
    credentials: () => ({ accessToken: initial, refreshToken: "rt-1" }),
    onCredentials: (credentials) => { saved.push(credentials); },
  });
  try {
    for (const prompt of ["first", "second"]) {
      const turn = agent.session().prompt(prompt);
      const outcome = await (async () => {
        for await (const event of turn) shown.push(event);
        return { result: await turn.result };
      })().catch((error) => ({ error }));
      assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", `agent ${mode} (${prompt}): does not finish on another account's token`);
      assertNoSecrets([shown, outcome.error, outcome.result], [initial, other, "rt-1", rotated]);
    }
  } finally {
    await agent.close();
  }
  assert.equal(saved.length, 0, `agent ${mode}: onCredentials is never called with another account's credentials`);
  for (const entry of world.log.filter((entry) => entry.url.startsWith("https://chatgpt.com/"))) {
    assert.notEqual(entry.headers.get("authorization"), `Bearer ${other}`, `agent ${mode}: no Codex request uses another account's token`);
    assert.notEqual(entry.headers.get("chatgpt-account-id"), "acct-other", `agent ${mode}: no Codex request carries another account id`);
  }
}

// 12. Seeded fuzz across 20 distinct account id pairs over engine and agent,
// covering both expiry and 401 refresh triggers.
{
  // Header-safe ASCII only, trimmed: Headers.set rejects CR/LF and code points > 0xFF and trims edge spaces, unlike test-chatgpt-sign-in.mjs.
  let seed = 0x51a7c0de;
  const nextRand = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const alphabet = "abcXYZ012-_.:/ ";
  const randomId = () => {
    let out = "";
    while (out.length === 0) {
      const length = 1 + (nextRand() % 18);
      let raw = "";
      for (let i = 0; i < length; i += 1) raw += alphabet[nextRand() % alphabet.length];
      out = raw.trim();
    }
    return out;
  };
  const pairs = [
    ["acct", "acct-2"],
    ["acct-2", "acct"],
    ["acct", "acct "],
    ["acct", "ACCT"],
    ["acct/1", "acct/2"],
  ];
  while (pairs.length < 20) {
    const first = randomId();
    let second = randomId();
    if (second === first) second = `${first}-alt`;
    pairs.push([first, second]);
  }
  for (let i = 0; i < pairs.length; i += 1) {
    const [expected, actual] = pairs[i];
    const surface = i % 2 === 0 ? "engine" : "agent";
    const mode = (i >> 1) % 2 === 0 ? "expiry" : "401";
    const label = `fuzz ${i} (${surface} ${mode})`;
    const initial = jwt(`fuzz-mine-${i}`, mode === "expiry" ? 60 : tenDays, expected);
    const other = jwt(`fuzz-other-${i}`, tenDays, actual);
    const refreshToken = `rt-fuzz-${i}`;
    const rotated = `rt-fuzz-other-${i}`;
    const world = codexWorld({
      ...(mode === "401" ? { rejectToken: initial } : {}),
      refreshedToken: other,
      refreshedRefreshToken: rotated,
    });
    const saved = [];
    const shown = [];
    let outcome;
    if (surface === "engine") {
      outcome = await runTurn({
        fetch: world.fetch,
        onEvent: (event) => shown.push(event),
        credentials: () => ({ accessToken: initial, refreshToken }),
        onCredentials: (credentials) => { saved.push(credentials); },
      }).catch((error) => ({ error }));
    } else {
      const agent = createFxAgent({
        ...backendOptions,
        durability: memory(),
        provider: "codex",
        model: "gpt-6.1-sol",
        fetch: world.fetch,
        onEvent: (event) => shown.push(event),
        credentials: () => ({ accessToken: initial, refreshToken }),
        onCredentials: (credentials) => { saved.push(credentials); },
      });
      try {
        const turn = agent.session().prompt("say ok");
        outcome = await (async () => {
          for await (const event of turn) shown.push(event);
          return { result: await turn.result };
        })().catch((error) => ({ error }));
      } finally {
        await agent.close();
      }
    }
    assert.ok(world.log.some((entry) => entry.url === "https://auth.openai.com/oauth/token"), `${label}: refresh was attempted`);
    assert.ok(outcome.error || outcome.result.stopReason !== "end_turn", `${label}: the turn does not finish on another account's token`);
    assert.equal(saved.length, 0, `${label}: onCredentials is never called with another account's credentials`);
    for (const entry of world.log.filter((entry) => entry.url.startsWith("https://chatgpt.com/"))) {
      assert.notEqual(entry.headers.get("authorization"), `Bearer ${other}`, `${label}: no Codex request uses another account's token`);
      assert.notEqual(entry.headers.get("chatgpt-account-id"), actual, `${label}: no Codex request carries another account id`);
    }
    assertNoSecrets([shown, outcome.error, outcome.result], [initial, other, refreshToken, rotated]);
  }
}

console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} Codex agent passed`);
