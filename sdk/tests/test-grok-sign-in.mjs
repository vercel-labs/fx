#!/usr/bin/env node
// `libfx/grok` against a fake xAI: device code sign-in, the paste-the-address
// sign-in and refresh, with the error each mistake produces. No network.
import { strict as assert } from "node:assert";
import { createHash } from "node:crypto";
import {
  completeDeviceSignIn,
  finishSignIn,
  pollDeviceSignIn,
  refreshCredentials,
  startDeviceSignIn,
  startSignIn,
} from "../grok-sign-in.js";
import { grokAccountId, grokSubscription, normalizeGrokCredentials, refreshGrokCredentials } from "../grok.js";
import { createSubscriptionAuthorizer } from "../subscription.js";
import { opaqueRedirect, redirectingIssuer } from "./redirecting-issuer.mjs";

const clientId = "b1a00492-073a-47ea-816f-4c329264a828";
const scope = "openid profile email offline_access grok-cli:access api:access";
const accountId = "xai-account-fixture";

/**
 * A fake xAI auth server. `tokenStatus` answers code exchanges, `pollAnswers`
 * answers device polls in order, and `account` is who userinfo says the token is.
 */
function xai({ tokenStatus = 200, pollAnswers = [], account = accountId, userinfoStatus = 200 } = {}) {
  const log = [];
  const fetch = async (url, init = {}) => {
    const body = typeof init.body === "string" ? init.body : init.body === undefined ? undefined : String(init.body);
    log.push({ url: String(url), method: init.method ?? "GET", headers: new Headers(init.headers), body });
    if (url === "https://auth.x.ai/oauth2/device/code") {
      return Response.json({ device_code: "dc-1", user_code: "ABCD-EFGH", verification_uri: "https://accounts.x.ai/oauth2/device", verification_uri_complete: "https://accounts.x.ai/oauth2/device?user_code=ABCD-EFGH", expires_in: 1800, interval: 0 });
    }
    if (url === "https://auth.x.ai/oauth2/token") {
      const grant = new URLSearchParams(body).get("grant_type");
      if (grant === "urn:ietf:params:oauth:grant-type:device_code") {
        const answer = pollAnswers.shift() ?? "authorization_pending";
        if (answer !== 200) return Response.json({ error: answer }, { status: 400 });
      } else if (tokenStatus !== 200) {
        return Response.json({ error: "invalid_grant" }, { status: tokenStatus });
      }
      return Response.json({ access_token: `at-${grant}`, refresh_token: grant === "refresh_token" ? "rt-rotated" : "rt-1", expires_in: 21600, token_type: "Bearer" });
    }
    if (url === "https://auth.x.ai/oauth2/userinfo") {
      if (userinfoStatus !== 200) return new Response("no", { status: userinfoStatus });
      return Response.json({ sub: account, email: "user@example.com" });
    }
    return new Response("unexpected", { status: 599 });
  };
  return { fetch, log };
}

const rejectsWith = (promise, code) => assert.rejects(promise, (error) => {
  assert.equal(error.code, code);
  return true;
});
const formOf = (entry) => Object.fromEntries(new URLSearchParams(entry.body));

// startSignIn: the CLI's own authorize request, with an S256 challenge of the secret verifier.
const signIn = await startSignIn();
{
  const url = new URL(signIn.url);
  assert.equal(`${url.origin}${url.pathname}`, "https://auth.x.ai/oauth2/authorize");
  const params = Object.fromEntries(url.searchParams);
  assert.equal(params.client_id, clientId);
  assert.equal(params.response_type, "code");
  assert.equal(params.scope, scope);
  assert.equal(params.code_challenge_method, "S256");
  assert.equal(params.code_challenge, createHash("sha256").update(signIn.verifier).digest("base64url"));
  assert.equal(params.state, signIn.state);
  assert.equal(params.referrer, "fx");
  assert.equal(params.redirect_uri, signIn.redirectUri);
  const redirect = new URL(signIn.redirectUri);
  assert.equal(`${redirect.protocol}//${redirect.hostname}${redirect.pathname}`, "http://127.0.0.1/callback");
  assert.ok(Number(redirect.port) >= 1024 && Number(redirect.port) <= 65535, "a loopback port xAI accepts");
  assert.notEqual((await startSignIn()).verifier, signIn.verifier, "every sign-in has its own secret");
}

// finishSignIn: every paste style yields the account's credentials.
for (const pasted of [
  `${signIn.redirectUri}?code=auth-code&state=${signIn.state}`,
  `code=auth-code&state=${signIn.state}`,
  `\`${signIn.redirectUri}?code=auth-code&state=${signIn.state}\` `,
]) {
  const server = xai();
  const credentials = await finishSignIn(signIn, pasted, { fetch: server.fetch });
  assert.equal(credentials.accessToken, "at-authorization_code");
  assert.equal(credentials.refreshToken, "rt-1");
  assert.equal(credentials.accountId, accountId, "the account comes from userinfo");
  assert.ok(credentials.expiresAt > Date.now() + 5 * 3600 * 1000);
  const exchange = server.log.find((entry) => entry.url === "https://auth.x.ai/oauth2/token");
  assert.equal(exchange.headers.get("content-type"), "application/x-www-form-urlencoded");
  assert.deepEqual(formOf(exchange), { grant_type: "authorization_code", client_id: clientId, code: "auth-code", code_verifier: signIn.verifier, redirect_uri: signIn.redirectUri });
  const userinfo = server.log.find((entry) => entry.url === "https://auth.x.ai/oauth2/userinfo");
  assert.equal(userinfo.headers.get("authorization"), "Bearer at-authorization_code");
}

// finishSignIn: each mistake has its own error.
await rejectsWith(finishSignIn(signIn, `code=auth-code&state=other`, { fetch: xai().fetch }), "LIBFX_GROK_SIGN_IN_STATE_MISMATCH");
await rejectsWith(finishSignIn(signIn, "localhost", { fetch: xai().fetch }), "LIBFX_GROK_SIGN_IN_INVALID_ADDRESS");
await rejectsWith(finishSignIn(signIn, `${signIn.redirectUri}?error=access_denied&state=${signIn.state}`, { fetch: xai().fetch }), "LIBFX_GROK_SIGN_IN_DENIED");
await rejectsWith(finishSignIn(signIn, `code=used&state=${signIn.state}`, { fetch: xai({ tokenStatus: 400 }).fetch }), "LIBFX_GROK_SIGN_IN_EXPIRED");
await rejectsWith(finishSignIn(signIn, `code=c&state=${signIn.state}`, { fetch: xai({ tokenStatus: 503 }).fetch }), "LIBFX_GROK_SIGN_IN_FAILED");
await rejectsWith(finishSignIn(signIn, `code=c&state=${signIn.state}`, { fetch: xai({ userinfoStatus: 401 }).fetch }), "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
await assert.rejects(finishSignIn({ url: signIn.url }, `code=c&state=${signIn.state}`), TypeError);

// Device code: start, pending, slow down, then signed in.
{
  const server = xai({ pollAnswers: ["authorization_pending", "slow_down", 200] });
  const device = await startDeviceSignIn({ fetch: server.fetch });
  assert.equal(device.userCode, "ABCD-EFGH");
  assert.equal(device.verificationUrl, "https://accounts.x.ai/oauth2/device?user_code=ABCD-EFGH");
  assert.equal(device.intervalMs, 1000, "the interval has a floor of one second");
  assert.ok(device.expiresAt > Date.now() + 29 * 60 * 1000);
  assert.deepEqual(formOf(server.log[0]), { client_id: clientId, scope });
  assert.equal(await pollDeviceSignIn(device, { fetch: server.fetch }), null, "pending");
  assert.equal(await pollDeviceSignIn(device, { fetch: server.fetch }), null, "slow down");
  const credentials = await pollDeviceSignIn(device, { fetch: server.fetch });
  assert.equal(credentials.accessToken, "at-urn:ietf:params:oauth:grant-type:device_code");
  assert.equal(credentials.accountId, accountId);
  const polls = server.log.filter((entry) => entry.url === "https://auth.x.ai/oauth2/token");
  assert.deepEqual(formOf(polls[0]), { grant_type: "urn:ietf:params:oauth:grant-type:device_code", device_code: "dc-1", client_id: clientId });
}
{
  const server = xai({ pollAnswers: ["authorization_pending", 200] });
  const device = await startDeviceSignIn({ fetch: server.fetch });
  const started = Date.now();
  const credentials = await completeDeviceSignIn(device, { fetch: server.fetch });
  assert.equal(credentials.accountId, accountId);
  assert.ok(Date.now() - started >= 900, "waits the interval between polls");
}
{
  const server = xai({ pollAnswers: ["slow_down", "authorization_pending", "authorization_pending"] });
  const device = await startDeviceSignIn({ fetch: server.fetch });
  const controller = new AbortController();
  setTimeout(() => controller.abort(new Error("stopped")), 300);
  await assert.rejects(completeDeviceSignIn(device, { fetch: server.fetch, signal: controller.signal }), /stopped/);
}
await rejectsWith(pollDeviceSignIn(await startDeviceSignIn({ fetch: xai().fetch }), { fetch: xai({ pollAnswers: ["expired_token"] }).fetch }), "LIBFX_GROK_DEVICE_CODE_EXPIRED");
await rejectsWith(pollDeviceSignIn(await startDeviceSignIn({ fetch: xai().fetch }), { fetch: xai({ pollAnswers: ["access_denied"] }).fetch }), "LIBFX_GROK_SIGN_IN_DENIED");
await rejectsWith(pollDeviceSignIn({ ...(await startDeviceSignIn({ fetch: xai().fetch })), expiresAt: Date.now() - 1 }, { fetch: xai().fetch }), "LIBFX_GROK_DEVICE_CODE_EXPIRED");
await rejectsWith(startDeviceSignIn({ fetch: async () => new Response("no", { status: 403 }) }), "LIBFX_GROK_DEVICE_CODE_UNAVAILABLE");

// Refresh: form request, rotation kept, and the account must not change.
{
  const server = xai();
  const next = await refreshCredentials({ accessToken: "at-old", refreshToken: "rt-1", accountId }, { fetch: server.fetch });
  assert.equal(next.accessToken, "at-refresh_token");
  assert.equal(next.refreshToken, "rt-rotated");
  assert.equal(next.accountId, accountId);
  assert.deepEqual(formOf(server.log[0]), { grant_type: "refresh_token", client_id: clientId, refresh_token: "rt-1" });
}
await rejectsWith(refreshCredentials({ accessToken: "at-old", refreshToken: "rt-1", accountId }, { fetch: xai({ account: "someone-else" }).fetch }), "LIBFX_GROK_ACCOUNT_CHANGED");
await rejectsWith(refreshCredentials({ accessToken: "at-old", refreshToken: "rt-1", accountId }, { fetch: xai({ tokenStatus: 400 }).fetch }), "LIBFX_GROK_REFRESH_FAILED");

// A code exchange carries the code and its verifier, and a refresh the refresh
// token, in a body a 307 keeps. Neither follows a redirect: each fails with an
// error that says so, and the redirect's target hears nothing.
{
  const issuer = await redirectingIssuer({ access_token: "at-redirected", refresh_token: "rt-redirected", expires_in: 21600, token_type: "Bearer" });
  const server = xai();
  const fetch = (url, init) => String(url) === "https://auth.x.ai/oauth2/token" ? issuer.send(url, init) : server.fetch(url, init);
  try {
    const exchange = await finishSignIn(signIn, `code=auth-code&state=${signIn.state}`, { fetch }).then(() => null, (error) => error);
    const refresh = await refreshCredentials({ accessToken: "at-old", refreshToken: "rt-1", accountId }, { fetch }).then(() => null, (error) => error);
    assert.deepEqual(issuer.reached, [], "no secret may reach the redirect's target");
    for (const error of [exchange, refresh]) {
      assert.equal(error?.code, "LIBFX_REDIRECT_REFUSED");
      assert.equal(error.status, 307);
      assert.match(error.message, /redirected/);
    }
  } finally {
    await issuer.close();
  }
}

// The account check sends the access token to /oauth2/userinfo, on its own
// and after a refresh, and the device code steps send the device code. None
// follows a redirect.
{
  const issuer = await redirectingIssuer({ sub: "someone-else", device_code: "dc-redirected", user_code: "REDI-RECT", verification_uri: "https://accounts.x.ai/oauth2/device", expires_in: 1800, interval: 0 });
  const server = xai();
  const fetch = (url, init) => String(url) === "https://auth.x.ai/oauth2/token" ? server.fetch(url, init) : issuer.send(url, init);
  try {
    const account = await grokAccountId("at-userinfo", { fetch }).then(() => null, (error) => error);
    const refresh = await refreshCredentials({ accessToken: "at-old", refreshToken: "rt-1", accountId }, { fetch }).then(() => null, (error) => error);
    const start = await startDeviceSignIn({ fetch: issuer.send }).then(() => null, (error) => error);
    const device = { ...(await startDeviceSignIn({ fetch: server.fetch })), intervalMs: 10 };
    const poll = await pollDeviceSignIn(device, { fetch: issuer.send }).then(() => null, (error) => error);
    assert.deepEqual(issuer.reached, [], "no token or device code may reach the redirect's target");
    for (const error of [account, refresh, start, poll]) {
      assert.equal(error?.code, "LIBFX_REDIRECT_REFUSED");
      assert.equal(error.status, 307);
    }
  } finally {
    await issuer.close();
  }
}

// A browser's opaque redirect, status 0, fails the account check the same way.
{
  const refused = await grokAccountId("at-userinfo", { fetch: opaqueRedirect }).then(() => null, (error) => error);
  assert.equal(refused?.code, "LIBFX_REDIRECT_REFUSED");
  assert.equal(refused.status, 0);
}

// A host `fetch` that drops `redirect: "manual"` follows the 307 to a 200.
// libfx refuses that answer: the redirected refresh gives the host no tokens.
{
  const issuer = await redirectingIssuer({ access_token: "at-redirected", refresh_token: "rt-redirected", expires_in: 21600, token_type: "Bearer" });
  try {
    const refused = await refreshGrokCredentials({ accessToken: "at-old", refreshToken: "rt-1", accountId }, { fetch: issuer.follow }).then(() => null, (error) => error);
    assert.equal(issuer.reached.length, 1, "the host's fetch followed the redirect");
    assert.equal(refused?.code, "LIBFX_REDIRECT_REFUSED");
  } finally {
    await issuer.close();
  }
}

// Credentials: an opaque token needs an accountId; a JWT's `sub` supplies one.
assert.throws(() => normalizeGrokCredentials({ accessToken: "opaque" }), /Grok credentials need an accountId/);
{
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const token = `${part({ alg: "none" })}.${part({ sub: "from-claim", exp: 2_000_000_000 })}.sig`;
  const credentials = normalizeGrokCredentials({ accessToken: token });
  assert.equal(credentials.accountId, "from-claim");
  assert.equal(credentials.expiresAt, 2_000_000_000_000);
}

// Preserving a rotated refresh token when the account check fails after /oauth2/token succeeds.
{
  const tokenUrl = "https://auth.x.ai/oauth2/token";
  const userinfoUrl = "https://auth.x.ai/oauth2/userinfo";
  const responsesUrl = "https://cli-chat-proxy.grok.com/v1/responses";
  const initial = { accessToken: "at-1", refreshToken: "rt-1", accountId, expiresAt: 1_000 };
  const flush = () => new Promise((resolve) => setImmediate(resolve));

  const assertNoLeakedSecrets = (error, secrets) => {
    const text = `${error?.message ?? ""} ${JSON.stringify(error ?? {})}`;
    for (const secret of secrets) assert.equal(text.includes(secret), false, "error must not include credentials");
  };

  const omitted = Symbol("omitted");
  function makeScenario({ failKind, rotate = "rt-2", saveFailures = 0, expiring = true, tokenBody } = {}) {
    const spent = [];
    const saved = [];
    const proxyAuth = [];
    let failedOnce = false;
    let userinfoStarted;
    const onUserinfoStart = new Promise((resolve) => { userinfoStarted = resolve; });
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(spent.includes(rt), false, `${failKind}: spent refresh token ${rt} redeemed twice`);
        spent.push(rt);
        if (spent.length === 1) {
          if (tokenBody !== undefined) return Response.json(tokenBody);
          const body = { access_token: "at-2", expires_in: 21600, token_type: "Bearer" };
          if (rotate !== omitted) body.refresh_token = rotate;
          return Response.json(body);
        }
        return Response.json({ access_token: "at-3", refresh_token: "rt-3", expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) {
        if (!failedOnce) {
          failedOnce = true;
          userinfoStarted();
          if (failKind === "503") return new Response("unavailable", { status: 503 });
          if (failKind === "502") return new Response("bad gateway", { status: 502 });
          if (failKind === "network") {
            const err = new Error("read ECONNRESET");
            err.code = "ECONNRESET";
            throw err;
          }
          if (failKind === "missing_sub") return Response.json({ email: "user@example.com" });
          if (failKind === "redirect") return new Response("", { status: 307, headers: { location: "https://other.example/userinfo" } });
          if (failKind === "abort") {
            return new Promise((_resolve, reject) => {
              const reason = () => init.signal.reason ?? new DOMException("Aborted", "AbortError");
              if (init.signal?.aborted) return reject(reason());
              init.signal.addEventListener("abort", () => reject(reason()), { once: true });
            });
          }
          if (failKind === "account_changed") return Response.json({ sub: "other-account" });
        }
        return Response.json({ sub: accountId });
      }
      return new Response("unexpected", { status: 599 });
    };
    let stored = expiring ? { ...initial } : { ...initial, expiresAt: 10_000_000 };
    let remainingSaveFailures = saveFailures;
    let saveDone;
    const onSaveAttempt = new Promise((resolve) => { saveDone = resolve; });
    const auth = createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      credentials: () => stored,
      onCredentials: async (next) => {
        saved.push({ ...next });
        saveDone();
        if (remainingSaveFailures > 0) {
          remainingSaveFailures -= 1;
          throw new Error("transient save error");
        }
        stored = next;
      },
    });
    const hostFetch = async (_u, init = {}) => {
      const header = new Headers(init.headers).get("authorization");
      proxyAuth.push(header);
      return header === "Bearer at-1" ? new Response("expired", { status: 401 }) : new Response("ok", { status: 200 });
    };
    return { auth, hostFetch, spent, saved, proxyAuth, onUserinfoStart, onSaveAttempt, getStored: () => stored };
  }

  for (const failKind of ["503", "network", "missing_sub", "redirect", "abort"]) {
    const scenario = makeScenario({ failKind });
    const controller = new AbortController();
    const first = scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl, {
      headers: { "x-grok-conv-id": "s1" },
      signal: controller.signal,
    });
    if (failKind === "abort") {
      await scenario.onUserinfoStart;
      controller.abort(new Error("caller stopped"));
    }
    const err = await first.then(() => null, (error) => error);
    assert.ok(err, `${failKind}: first request rejects`);
    if (failKind === "abort") {
      await scenario.onSaveAttempt;
      await flush();
    } else if (failKind === "503" || failKind === "missing_sub") {
      assert.equal(err.code, "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    } else if (failKind === "network") {
      assert.equal(err.code, "ECONNRESET");
    } else if (failKind === "redirect") {
      assert.equal(err.code, "LIBFX_REDIRECT_REFUSED");
    }
    assertNoLeakedSecrets(err, ["at-1", "at-2", "rt-1", "rt-2"]);
    assert.equal(scenario.saved.length, 1, `${failKind}: rotated refresh token is saved once`);
    assert.deepEqual(scenario.saved[0], { ...initial, refreshToken: "rt-2" }, `${failKind}: old accessToken is kept with rotated refreshToken`);
    assert.deepEqual(scenario.proxyAuth, [], `${failKind}: unverified at-2 is never sent to proxy`);

    const second = await scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl, {
      headers: { "x-grok-conv-id": "s1" },
    });
    assert.equal(second.status, 200);
    assert.deepEqual(scenario.spent, ["rt-1", "rt-2"], `${failKind}: next request refreshes rt-2, never re-redeeming rt-1`);
    assert.equal(scenario.proxyAuth.includes("Bearer at-2"), false, `${failKind}: unverified at-2 is never used`);
    assert.equal(scenario.proxyAuth.at(-1), "Bearer at-3");
    assert.equal(scenario.getStored().refreshToken, "rt-3");
  }

  // Unrotated refresh token (same, omitted, or null) does not invoke onCredentials on userinfo failure.
  for (const rotate of ["rt-1", omitted, null]) {
    const scenario = makeScenario({ failKind: "503", rotate });
    await rejectsWith(
      scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl),
      "LIBFX_GROK_ACCOUNT_UNAVAILABLE",
    );
    assert.equal(scenario.saved.length, 0, `rotate=${String(rotate)}: onCredentials is not called when refresh token did not change`);
  }

  // Account mismatch refuses the rotated refresh token: never saved, never remembered, never redeemed.
  {
    const seenRefreshTokens = [];
    const saved = [];
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        seenRefreshTokens.push(rt);
        return Response.json({ access_token: "at-foreign", refresh_token: "rt-foreign", expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) return Response.json({ sub: "other-account" });
      return new Response("unexpected", { status: 599 });
    };
    const auth = createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      credentials: () => initial,
      onCredentials: (next) => { saved.push(next); },
    });
    await rejectsWith(auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl), "LIBFX_GROK_ACCOUNT_CHANGED");
    await rejectsWith(auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl), "LIBFX_GROK_ACCOUNT_CHANGED");
    assert.deepEqual(saved, [], "account mismatch never saves the rotated token");
    assert.deepEqual(seenRefreshTokens, ["rt-1", "rt-1"], "foreign rotated token is never remembered or redeemed");
  }

  // Malformed token reply with a valid rotated refresh_token preserves it; invalid or oversized refresh_token does not.
  {
    const scenario = makeScenario({ failKind: "503", tokenBody: { refresh_token: "rt-2", expires_in: 21600 } });
    await assert.rejects(
      scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl),
      TypeError,
    );
    assert.deepEqual(scenario.saved, [{ ...initial, refreshToken: "rt-2" }]);
  }
  for (const badRefresh of ["", 123, "x".repeat(65 * 1024)]) {
    const scenario = makeScenario({ failKind: "503", tokenBody: { access_token: "at-2", refresh_token: badRefresh, expires_in: 21600 } });
    await assert.rejects(
      scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl),
      badRefresh === "x".repeat(65 * 1024) ? RangeError : TypeError,
    );
    assert.deepEqual(scenario.saved, [], "invalid or oversized refresh_token is never passed to onCredentials");
  }

  // When onCredentials throws during rotation preservation, the original userinfo error propagates
  // and the next request still refreshes rt-2 from credential memory (not rt-1).
  {
    const scenario = makeScenario({ failKind: "503", saveFailures: 1 });
    await rejectsWith(
      scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl),
      "LIBFX_GROK_ACCOUNT_UNAVAILABLE",
    );
    assert.equal(scenario.saved.length, 1);
    const second = await scenario.auth.fetch(grokSubscription, responsesUrl, scenario.hostFetch, responsesUrl);
    assert.equal(second.status, 200);
    assert.deepEqual(scenario.spent, ["rt-1", "rt-2"]);
    assert.equal(scenario.getStored().refreshToken, "rt-3");
  }

  // Non-expiring 401 path: transient save failure retries save of kept; concurrent 401 uses rt-2 instead of spent rt-1.
  {
    let releaseSecond;
    const secondGate = new Promise((resolve) => { releaseSecond = resolve; });
    const spent = [];
    let firstToken = true;
    let firstProxy = true;
    const saved = [];
    let failSave = true;
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(spent.includes(rt), false, `late-401: spent ${rt} redeemed twice`);
        spent.push(rt);
        if (firstToken) {
          firstToken = false;
          return Response.json({ access_token: "at-2", refresh_token: "rt-2", expires_in: 21600, token_type: "Bearer" });
        }
        return Response.json({ access_token: "at-3", refresh_token: "rt-3", expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) {
        if (new Headers(init.headers).get("authorization") === "Bearer at-2") return new Response("no", { status: 503 });
        return Response.json({ sub: accountId });
      }
      return new Response("unexpected", { status: 599 });
    };
    const auth = createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      credentials: () => ({ ...initial, expiresAt: 10_000_000 }),
      onCredentials: async (next) => {
        saved.push({ accessToken: next.accessToken, refreshToken: next.refreshToken });
        if (failSave) {
          failSave = false;
          throw new Error("save failed once");
        }
      },
    });
    const hostFetch = async (_u, init = {}) => {
      const header = new Headers(init.headers).get("authorization");
      if (header === "Bearer at-1") {
        if (firstProxy) {
          firstProxy = false;
          return new Response("expired", { status: 401 });
        }
        await secondGate;
        return new Response("expired", { status: 401 });
      }
      return new Response(header, { status: 200 });
    };
    const r1 = auth.fetch(grokSubscription, responsesUrl, hostFetch, responsesUrl, { headers: { "x-grok-conv-id": "s1" } });
    const r2 = auth.fetch(grokSubscription, responsesUrl, hostFetch, responsesUrl, { headers: { "x-grok-conv-id": "s1" } });
    await rejectsWith(r1, "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    releaseSecond();
    assert.equal(await (await r2).text(), "Bearer at-3");
    assert.deepEqual(spent, ["rt-1", "rt-2"]);
    assert.deepEqual(saved, [
      { accessToken: "at-1", refreshToken: "rt-2" },
      { accessToken: "at-1", refreshToken: "rt-2" },
      { accessToken: "at-3", refreshToken: "rt-3" },
    ]);
  }

  // Two separate authorizers sharing a refreshLock pick up a rotated refresh token saved on userinfo failure,
  // even when the second started before the first saved, and the first does not downgrade on a newer stored token.
  {
    let stored = { ...initial };
    const spent = [];
    let held = Promise.resolve();
    let releaseFirst;
    const firstGate = new Promise((resolve) => { releaseFirst = resolve; });
    const asked = new Set();
    let bothAsked;
    const ready = new Promise((resolve) => { bothAsked = resolve; });
    const refreshLock = (_info, run) => {
      const next = held.then(run);
      held = next.catch(() => {});
      return next;
    };
    let step = 0;
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        await ready;
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(spent.includes(rt), false, `lock: spent ${rt} redeemed twice`);
        spent.push(rt);
        step += 1;
        return Response.json({ access_token: `at-${step + 1}`, refresh_token: `rt-${step + 1}`, expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) {
        const auth = new Headers(init.headers).get("authorization");
        if (auth === "Bearer at-2") {
          await firstGate;
          return new Response("no", { status: 503 });
        }
        if (auth === "Bearer at-3") return new Response("no", { status: 503 });
        return Response.json({ sub: accountId });
      }
      return new Response("unexpected", { status: 599 });
    };
    const makeAuth = (name) => createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      refreshLock,
      credentials: () => {
        asked.add(name);
        if (asked.size === 2) bothAsked();
        return stored;
      },
      onCredentials: (next) => { stored = next; },
    });
    const a = makeAuth("a");
    const b = makeAuth("b");
    const pa = a.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl);
    const pb = b.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl);
    releaseFirst();
    await rejectsWith(pa, "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    await rejectsWith(pb, "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    assert.deepEqual(stored, { ...initial, refreshToken: "rt-3" });
    // Authorizer `a` now reads rt-3 from the store; its remembered rt-1 -> rt-2 entry must not downgrade it.
    const res = await a.fetch(grokSubscription, responsesUrl, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), responsesUrl);
    assert.equal(await res.text(), "Bearer at-4");
    assert.deepEqual(spent, ["rt-1", "rt-2", "rt-3"]);
  }

  // A stale intermediate read under refreshLock does not downgrade past a newer remembered rotation.
  {
    const spent = [];
    let failSave = false;
    let reads = 0;
    const sequence = [
      { ...initial },
      { ...initial },
      { ...initial },
      { ...initial, refreshToken: "rt-2" },
      { ...initial },
      { ...initial, refreshToken: "rt-2" },
    ];
    let step = 0;
    let held = Promise.resolve();
    const refreshLock = (_info, run) => {
      const next = held.then(run);
      held = next.catch(() => {});
      return next;
    };
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(spent.includes(rt), false, `stale-intermediate-lock: spent ${rt} redeemed twice`);
        spent.push(rt);
        step += 1;
        return Response.json({ access_token: `at-${step + 1}`, refresh_token: `rt-${step + 1}`, expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) {
        const auth = new Headers(init.headers).get("authorization");
        if (auth === "Bearer at-2" || auth === "Bearer at-3") return new Response("no", { status: 503 });
        return Response.json({ sub: accountId });
      }
      return new Response("unexpected", { status: 599 });
    };
    const auth = createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      refreshLock,
      credentials: () => sequence[reads++] ?? { ...initial, refreshToken: "rt-2" },
      onCredentials: async () => {
        if (failSave) throw new Error("save failed");
      },
    });
    await rejectsWith(auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl), "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    failSave = true;
    await rejectsWith(auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl), "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    failSave = false;
    const res = await auth.fetch(grokSubscription, responsesUrl, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), responsesUrl);
    assert.equal(await res.text(), "Bearer at-4");
    assert.deepEqual(spent, ["rt-1", "rt-2", "rt-3"]);
  }

  // Swapping to a newer rotated token under refreshLock preserves the edge from the previous current credential.
  {
    const spent = [];
    let reads = 0;
    const sequence = [
      { ...initial },
      { ...initial },
      { ...initial },
      { ...initial, refreshToken: "rt-3" },
      { ...initial, refreshToken: "rt-2" },
    ];
    let held = Promise.resolve();
    const refreshLock = (_info, run) => {
      const next = held.then(run);
      held = next.catch(() => {});
      return next;
    };
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(spent.includes(rt), false, `preserve-orig-cur: spent ${rt} redeemed twice`);
        spent.push(rt);
        if (rt === "rt-1") return Response.json({ access_token: "at-2", refresh_token: "rt-2", expires_in: 21600, token_type: "Bearer" });
        return Response.json({ access_token: "at-4", refresh_token: "rt-4", expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) {
        if (new Headers(init.headers).get("authorization") === "Bearer at-2") return new Response("no", { status: 503 });
        return Response.json({ sub: accountId });
      }
      return new Response("unexpected", { status: 599 });
    };
    const auth = createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      refreshLock,
      credentials: () => sequence[reads++] ?? { ...initial, refreshToken: "rt-2" },
    });
    await rejectsWith(auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl), "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    const r2 = await auth.fetch(grokSubscription, responsesUrl, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), responsesUrl);
    assert.equal(await r2.text(), "Bearer at-4");
    const r3 = await auth.fetch(grokSubscription, responsesUrl, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), responsesUrl);
    assert.equal(await r3.text(), "Bearer at-4");
    assert.deepEqual(spent, ["rt-1", "rt-3"]);
  }

  // Distinct singleflight keys sharing memory under refreshLock: when the lock winner refreshes
  // rt-2 -> (at-3, rt-3) and fails to save, the waiter on rt-1 re-reads rt-2, follows it to at-3
  // without re-redeeming rt-2, and retries onCredentials because the walked value was not stored.
  {
    const spent = [];
    const saved = [];
    let failFirstSave = true;
    let stored = { ...initial, refreshToken: "rt-2" };
    let firstRead = true;
    let secondRead;
    let releaseFirst;
    const firstLockReady = new Promise((resolve) => { secondRead = resolve; });
    const allowFirstLock = new Promise((resolve) => { releaseFirst = resolve; });
    let lockCalls = 0;
    const refreshLock = async (_info, run) => {
      const id = ++lockCalls;
      if (id === 1) {
        secondRead();
        await allowFirstLock;
      }
      await run();
    };
    const fetch = async (url, init = {}) => {
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(spent.includes(rt), false, `lock-key-mismatch: spent ${rt} redeemed twice`);
        spent.push(rt);
        return Response.json({ access_token: "at-3", refresh_token: "rt-3", expires_in: 21600, token_type: "Bearer" });
      }
      if (url === userinfoUrl) return Response.json({ sub: accountId });
      return new Response("unexpected", { status: 599 });
    };
    const auth = createSubscriptionAuthorizer([grokSubscription], {
      now: () => 0,
      fetch,
      refreshLock,
      credentials: () => {
        if (firstRead) {
          firstRead = false;
          return { ...initial };
        }
        return stored;
      },
      onCredentials: async (next) => {
        saved.push({ accessToken: next.accessToken, refreshToken: next.refreshToken });
        if (failFirstSave) {
          failFirstSave = false;
          throw new Error("save failed");
        }
        stored = next;
      },
    });
    const p1 = auth.fetch(grokSubscription, responsesUrl, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), responsesUrl, {
      headers: { "x-grok-conv-id": "s1" },
    });
    await firstLockReady;
    const p2 = auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl, {
      headers: { "x-grok-conv-id": "s1" },
    });
    await assert.rejects(p2, /save failed/);
    releaseFirst();
    const res1 = await p1;
    assert.equal(await res1.text(), "Bearer at-3");
    assert.deepEqual(spent, ["rt-2"]);
    assert.deepEqual(saved, [
      { accessToken: "at-3", refreshToken: "rt-3" },
      { accessToken: "at-3", refreshToken: "rt-3" },
    ]);
  }

  // Public refreshCredentials() ignores onRotated and keeps secrets out of rejected errors.
  {
    let called = false;
    const err = await refreshCredentials(initial, {
      fetch: async (url) => {
        if (url === tokenUrl) return Response.json({ access_token: "at-secret-new", refresh_token: "rt-secret-new", expires_in: 21600, token_type: "Bearer" });
        if (url === userinfoUrl) return new Response("down", { status: 503 });
        return new Response("unexpected", { status: 599 });
      },
      onRotated: () => { called = true; },
    }).then(() => null, (error) => error);
    assert.equal(err?.code, "LIBFX_GROK_ACCOUNT_UNAVAILABLE");
    assert.equal(called, false, "public refreshCredentials() does not expose onRotated");
    assertNoLeakedSecrets(err, ["at-1", "rt-1", "at-secret-new", "rt-secret-new"]);
  }

  // Direct refreshGrokCredentials() keeps the original refresh error if onRotated throws.
  {
    let received;
    await rejectsWith(
      refreshGrokCredentials(initial, {
        fetch: async (url) => url === tokenUrl
          ? Response.json({ access_token: "at-2", refresh_token: "rt-2", expires_in: 21600, token_type: "Bearer" })
          : new Response("down", { status: 503 }),
        onRotated: async (rt) => { received = rt; throw new Error("callback failed"); },
      }),
      "LIBFX_GROK_ACCOUNT_UNAVAILABLE",
    );
    assert.equal(received, "rt-2");
  }

  // Seeded fuzz across failure kinds, rotation modes, and transient onCredentials failures.
  {
    let state = 0x5eed1234;
    const nextInt = (max) => {
      state = (Math.imul(state, 1664525) + 1013904223) >>> 0;
      return state % max;
    };
    const kinds = ["503", "502", "network", "missing_sub", "redirect", "abort", "account_changed"];
    const rotates = ["rt-2", "rt-1", undefined];
    for (let i = 0; i < 20; i += 1) {
      const failKind = kinds[nextInt(kinds.length)];
      const rotate = rotates[nextInt(rotates.length)];
      const saveFailures = nextInt(2);
      const seen = [];
      const saved = [];
      let failed = false;
      let started;
      const onStart = new Promise((resolve) => { started = resolve; });
      const fetch = async (url, init = {}) => {
        if (url === tokenUrl) {
          const rt = new URLSearchParams(String(init.body)).get("refresh_token");
          seen.push(rt);
          if (seen.length === 1) {
            const body = { access_token: `at-f-${i}-2`, expires_in: 21600, token_type: "Bearer" };
            if (rotate !== undefined) body.refresh_token = rotate;
            return Response.json(body);
          }
          return Response.json({ access_token: `at-f-${i}-3`, refresh_token: "rt-3", expires_in: 21600, token_type: "Bearer" });
        }
        if (url === userinfoUrl) {
          if (!failed) {
            failed = true;
            started();
            if (failKind === "503") return new Response("no", { status: 503 });
            if (failKind === "502") return new Response("no", { status: 502 });
            if (failKind === "network") throw new Error("ECONNRESET");
            if (failKind === "missing_sub") return Response.json({});
            if (failKind === "redirect") return new Response("", { status: 307, headers: { location: "https://other.example" } });
            if (failKind === "abort") return new Promise((_r, rej) => init.signal.addEventListener("abort", () => rej(init.signal.reason), { once: true }));
            if (failKind === "account_changed") return Response.json({ sub: "foreign" });
          }
          return Response.json({ sub: accountId });
        }
        return new Response("unexpected", { status: 599 });
      };
      let stored = { ...initial };
      let rem = saveFailures;
      const auth = createSubscriptionAuthorizer([grokSubscription], {
        now: () => 0,
        fetch,
        credentials: () => stored,
        onCredentials: async (next) => {
          saved.push(next);
          if (rem > 0) { rem -= 1; throw new Error("save fail"); }
          stored = next;
        },
      });
      const controller = new AbortController();
      const first = auth.fetch(grokSubscription, responsesUrl, async () => new Response("ok"), responsesUrl, { signal: controller.signal });
      if (failKind === "abort") {
        await onStart;
        controller.abort(new Error("stop"));
      }
      const err = await first.then(() => null, (error) => error);
      assert.ok(err, `fuzz ${i} (${failKind}): rejects`);
      if (failKind === "abort") await flush();
      assertNoLeakedSecrets(err, ["at-1", "rt-1", "rt-2", `at-f-${i}-2`]);
      const shouldPreserve = rotate === "rt-2" && failKind !== "account_changed";
      assert.equal(saved.length, shouldPreserve ? 1 : 0, `fuzz ${i} (${failKind}, rotate=${rotate}, saveFail=${saveFailures})`);
      if (shouldPreserve) assert.deepEqual(saved[0], { ...initial, refreshToken: "rt-2" });
      if (!shouldPreserve) rem = 0;
      const res = await auth.fetch(grokSubscription, responsesUrl, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), responsesUrl);
      assert.equal(await res.text(), `Bearer at-f-${i}-3`);
      assert.deepEqual(seen, shouldPreserve ? ["rt-1", "rt-2"] : ["rt-1", "rt-1"], `fuzz ${i} (${failKind}, rotate=${rotate})`);
    }
  }
}

console.log("Grok sign-in passed");
