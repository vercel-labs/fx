#!/usr/bin/env node
// Regression and seeded interleaving tests for subscription credential refresh
// durability: retrying failed saves while deduplicating in-flight ones,
// following multi-hop descendant chains and current-to-next edges, and
// isolating per-caller AbortSignals on shared refreshes. No network.
import { strict as assert } from "node:assert";
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxAgent, memory as durableMemory, supportsJspi } from "../node.js";
import { createCredentialMemory, createSubscriptionAuthorizer } from "../subscription.js";

const backend = process.argv[2] || "native";
if (!new Set(["native", "wasm"]).has(backend)) throw new Error("usage: test-subscription-refresh.mjs [native|wasm]");
if (backend === "wasm" && !supportsJspi()) {
  console.error("Node JSPI is disabled. Run with --experimental-wasm-jspi");
  process.exit(2);
}

const unhandled = [];
process.on("unhandledRejection", (reason) => { unhandled.push(reason); });

const endpoint = "https://provider.example/v1/responses";
const flush = () => new Promise((r) => setTimeout(r, 0));

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function cred(n, { expiring = false, accessToken = `at-${n}`, refreshToken = `rt-${n}` } = {}) {
  return { accessToken, refreshToken, accountId: "acct-1", expiresAt: expiring ? 1_000 : 10_000_000 };
}

function makeSpec(refresh) {
  return {
    provider: "codex",
    matches: (url) => url === endpoint,
    sessionId: (headers) => headers.get("session-id"),
    normalize: (value) => ({ ...value }),
    refresh,
    authorize(headers, _url, credentials) {
      headers.set("authorization", `Bearer ${credentials.accessToken}`);
    },
  };
}

function trackSignal(controller = new AbortController()) {
  const signal = controller.signal;
  let added = 0;
  let removed = 0;
  const origAdd = signal.addEventListener.bind(signal);
  const origRemove = signal.removeEventListener.bind(signal);
  signal.addEventListener = (type, listener, options) => {
    if (type === "abort") added += 1;
    return origAdd(type, listener, options);
  };
  signal.removeEventListener = (type, listener, options) => {
    if (type === "abort") removed += 1;
    return origRemove(type, listener, options);
  };
  return { controller, signal, activeListeners: () => added - removed };
}

// 1. save() retries after async rejection and synchronous throw, then skips on success.
for (const syncThrow of [false, true]) {
  let refreshes = 0;
  let saveCalls = 0;
  let failNext = true;
  const spec = makeSpec(async () => {
    refreshes += 1;
    return cred(2);
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
    onCredentials: syncThrow
      ? () => {
          saveCalls += 1;
          if (failNext) {
            failNext = false;
            throw new Error("disk full sync");
          }
        }
      : async () => {
          saveCalls += 1;
          if (failNext) {
            failNext = false;
            throw new Error("disk full async");
          }
        },
  });
  const send = () => auth.fetch(spec, endpoint, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), endpoint, {
    headers: { "session-id": "s1" },
  });
  await assert.rejects(send(), /disk full/);
  assert.equal(refreshes, 1, "first call spent rt-1 once");
  assert.equal(saveCalls, 1, "first call attempted save");

  const second = await send();
  assert.equal(await second.text(), "Bearer at-2");
  assert.equal(refreshes, 1, "retry uses remembered credentials without re-spending rt-1");
  assert.equal(saveCalls, 2, "second call retried onCredentials after failure");

  const third = await send();
  assert.equal(await third.text(), "Bearer at-2");
  assert.equal(refreshes, 1);
  assert.equal(saveCalls, 2, "third call does not re-call onCredentials after success");
}

// 2. Concurrent callers for the same sessionId await the same in-flight onCredentials.
{
  const saveGate = deferred();
  let saveCalls = 0;
  let refreshes = 0;
  const spec = makeSpec(async () => {
    refreshes += 1;
    return cred(2);
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
    onCredentials: async () => {
      saveCalls += 1;
      await saveGate.promise;
    },
  });
  const settled = [];
  const call = (label) => auth.fetch(spec, endpoint, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), endpoint, {
    headers: { "session-id": "s1" },
  }).then(async (res) => {
    settled.push(label);
    return res.text();
  });

  // first enters redeem -> remember -> save (blocked); second joins current() -> descendants hit -> awaits same save.
  const first = call("first");
  await flush();
  assert.equal(saveCalls, 1);
  const second = call("second");
  await flush();
  assert.equal(saveCalls, 1, "concurrent caller deduplicates in-flight save");
  assert.deepEqual(settled, [], "neither caller completes before onCredentials resolves");

  saveGate.resolve();
  assert.deepEqual(await Promise.all([first, second]), ["Bearer at-2", "Bearer at-2"]);
  assert.equal(refreshes, 1);
  assert.equal(saveCalls, 1);
}

// 3. Concurrent callers sharing a failing in-flight save both fail; a later call retries.
{
  const saveGate = deferred();
  let saveCalls = 0;
  let fail = true;
  const spec = makeSpec(async () => cred(2));
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
    onCredentials: async () => {
      saveCalls += 1;
      if (fail) {
        await saveGate.promise;
        throw new Error("save timeout");
      }
    },
  });
  const send = () => auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, { headers: { "session-id": "s1" } });
  const first = send();
  await flush();
  const second = send();
  await flush();
  assert.equal(saveCalls, 1);
  saveGate.resolve();
  await assert.rejects(first, /save timeout/);
  await assert.rejects(second, /save timeout/);

  fail = false;
  assert.equal((await send()).status, 200);
  assert.equal(saveCalls, 2);
}

// 4. sessionId === undefined retries after failure, deduplicates concurrently, and does not re-save once a real session saved.
{
  let saveCalls = 0;
  const savedInfos = [];
  let mode = "fail";
  const retryGate = deferred();
  const spec = makeSpec(async () => cred(2));
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
    onCredentials: async (_next, info) => {
      saveCalls += 1;
      savedInfos.push(info.sessionId);
      if (mode === "fail") throw new Error("transient");
      if (mode === "gate") await retryGate.promise;
    },
  });
  const send = (sessionId) => auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, {
    headers: sessionId ? { "session-id": sessionId } : {},
  });
  await assert.rejects(send(undefined), /transient/);
  assert.equal(saveCalls, 1);

  mode = "gate";
  const done = [];
  const a = send(undefined).then(() => done.push("a"));
  const b = send(undefined).then(() => done.push("b"));
  await flush();
  assert.equal(saveCalls, 2, "concurrent session-less retries share one in-flight save");
  assert.deepEqual(done, [], "neither session-less caller finishes before save resolves");
  retryGate.resolve();
  await Promise.all([a, b]);
  await send(undefined);
  assert.equal(saveCalls, 2, "session-less save is not repeated once it succeeded");
  assert.deepEqual(savedInfos, [undefined, undefined]);
}
{
  const savedSessions = [];
  const spec = makeSpec(async () => cred(2));
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
    onCredentials: (_next, info) => { savedSessions.push(info.sessionId); },
  });
  const send = (sessionId) => auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, {
    headers: sessionId ? { "session-id": sessionId } : {},
  });
  await send("s1");
  await send(undefined);
  assert.deepEqual(savedSessions, ["s1"], "session-less call does not duplicate a save a real session completed");
}
// Session-less caller arriving while a named-session save is in flight waits for it:
// when s1 succeeds, no extra onCredentials call runs; when s1 fails, the session-less caller retries once.
for (const s1Fails of [false, true]) {
  const s1Gate = deferred();
  const retryGate = deferred();
  const calls = [];
  const saved = [];
  const spec = makeSpec(async () => cred(2));
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
    onCredentials: async (next, info) => {
      calls.push(info.sessionId);
      if (info.sessionId === "s1") {
        await s1Gate.promise;
        if (s1Fails) throw new Error("s1 save failed");
      } else {
        await retryGate.promise;
      }
      saved.push({ sessionId: info.sessionId, at: next.accessToken });
    },
  });
  const settled = [];
  const send = (label, sessionId) => auth.fetch(
    spec,
    endpoint,
    async (_u, init) => new Response(new Headers(init.headers).get("authorization")),
    endpoint,
    { headers: sessionId ? { "session-id": sessionId } : {} },
  ).then(async (res) => {
    settled.push(label);
    return res.text();
  });

  const pS1 = send("s1", "s1");
  await flush();
  assert.deepEqual(calls, ["s1"]);

  const pU1 = send("u1", undefined);
  const pU2 = send("u2", undefined);
  await flush();
  assert.deepEqual(calls, ["s1"], "session-less callers wait instead of starting a save while s1 is in flight");
  assert.deepEqual(settled, [], "session-less callers do not resolve before s1's in-flight save settles");

  s1Gate.resolve();
  if (!s1Fails) {
    assert.deepEqual(await Promise.all([pS1, pU1, pU2]), ["Bearer at-2", "Bearer at-2", "Bearer at-2"]);
    assert.deepEqual(calls, ["s1"], "no extra onCredentials call when s1's in-flight save succeeds");
    assert.deepEqual(saved, [{ sessionId: "s1", at: "at-2" }]);
  } else {
    await assert.rejects(pS1, /s1 save failed/);
    await flush();
    assert.deepEqual(calls, ["s1", undefined], "when s1 fails, waiting session-less callers share one fallback save");
    assert.deepEqual(settled, [], "session-less callers wait for their fallback save to finish");
    retryGate.resolve();
    assert.deepEqual(await Promise.all([pU1, pU2]), ["Bearer at-2", "Bearer at-2"]);
    assert.deepEqual(saved, [{ sessionId: undefined, at: "at-2" }]);
  }
}

// 5. Descendants Case 1: A -> B, stale host supplies A while B gets 401 -> B -> C; later caller supplies B -> gets C.
{
  let issued = 1;
  const spent = [];
  const spec = makeSpec(async (current) => {
    spent.push(current.refreshToken);
    issued += 1;
    return cred(issued);
  });
  let supplied = cred(1, { expiring: true });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => supplied,
  });
  const hostFetch = async (_u, init) => {
    const token = new Headers(init.headers).get("authorization");
    if (token === "Bearer at-2" || token === "Bearer at-1") return new Response("expired", { status: 401 });
    return new Response(token, { status: 200 });
  };
  // supplied stays A (at-1); refreshes A -> B (at-2), then 401 refreshes B -> C (at-3) with supplied=A, current=B.
  const r1 = await auth.fetch(spec, endpoint, hostFetch, endpoint);
  assert.equal(await r1.text(), "Bearer at-3");
  assert.deepEqual(spent, ["rt-1", "rt-2"]);

  // Later caller supplies B (at-2): must follow B -> C without spending rt-2 again.
  supplied = cred(2);
  const r2 = await auth.fetch(spec, endpoint, hostFetch, endpoint);
  assert.equal(await r2.text(), "Bearer at-3");
  assert.deepEqual(spent, ["rt-1", "rt-2"], "supplying B must not re-redeem rt-2");
}

// 6. Descendants Case 2: A -> B, host supplies B -> B -> C, host supplies C -> C -> D; stale caller supplies A -> gets D.
{
  let issued = 1;
  const spent = [];
  let host = cred(1, { expiring: true });
  const spec = makeSpec(async (current) => {
    spent.push(current.refreshToken);
    issued += 1;
    return cred(issued);
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => host,
    onCredentials: (next) => { host = next; },
  });
  let minAccepted = 2;
  const hostFetch = async (_u, init) => {
    const token = new Headers(init.headers).get("authorization");
    const n = Number(token.replace("Bearer at-", ""));
    return n < minAccepted ? new Response("expired", { status: 401 }) : new Response(token, { status: 200 });
  };
  assert.equal(await (await auth.fetch(spec, endpoint, hostFetch, endpoint)).text(), "Bearer at-2");
  minAccepted = 3;
  assert.equal(await (await auth.fetch(spec, endpoint, hostFetch, endpoint)).text(), "Bearer at-3");
  minAccepted = 4;
  assert.equal(await (await auth.fetch(spec, endpoint, hostFetch, endpoint)).text(), "Bearer at-4");
  assert.deepEqual(spent, ["rt-1", "rt-2", "rt-3"]);

  // Stale host returns A (at-1) again: must walk A -> B -> C -> D.
  host = cred(1, { expiring: true });
  assert.equal(await (await auth.fetch(spec, endpoint, hostFetch, endpoint)).text(), "Bearer at-4");
  assert.deepEqual(spent, ["rt-1", "rt-2", "rt-3"], "stale A must reach D without extra refreshes");
}

// 7. Cycle guard (A -> B -> A) and self-edge (A -> A) do not loop forever.
{
  const mem = createCredentialMemory();
  let step = 0;
  const spec = makeSpec(async () => {
    step += 1;
    if (step === 1) return cred(2, { accessToken: "at-B", refreshToken: "rt-2" });
    return cred(3, { accessToken: "at-A", refreshToken: "rt-3" });
  });
  let host = cred(1, { expiring: true, accessToken: "at-A", refreshToken: "rt-1" });
  const auth = createSubscriptionAuthorizer([spec], { now: () => 0, credentials: () => host, memory: mem });
  const seen = [];
  const res = await auth.fetch(spec, endpoint, async (_u, init) => {
    const authHeader = new Headers(init.headers).get("authorization");
    seen.push(authHeader);
    return seen.length === 1 ? new Response("401", { status: 401 }) : new Response(authHeader, { status: 200 });
  }, endpoint);
  assert.equal(await res.text(), "Bearer at-A");
  // Next call supplies at-A when descendants has at-A -> at-B -> at-A: must terminate.
  const res2 = await auth.fetch(spec, endpoint, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), endpoint);
  assert.equal(res2.status, 200);
}
{
  const mem = createCredentialMemory();
  const spec = makeSpec(async () => cred(1, { accessToken: "at-same", refreshToken: "rt-1" }));
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true, accessToken: "at-same", refreshToken: "rt-1" }),
    memory: mem,
  });
  await auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint);
  assert.equal(mem.descendants.size, 0, "self-edge is not inserted into descendants");
}
{
  const mem = createCredentialMemory();
  let refreshes = 0;
  const spec = makeSpec(async () => {
    refreshes += 1;
    return cred(1, { accessToken: "at-same", refreshToken: "rt-2" });
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true, accessToken: "at-same", refreshToken: "rt-1" }),
    memory: mem,
  });
  await auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint);
  assert.equal(mem.descendants.size, 1, "same accessToken with rotated refreshToken is remembered");
  await auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint);
  assert.equal(refreshes, 1, "subsequent call follows same-accessToken rotated edge without looping");
}

// 8. refreshLock fast path records current -> latest when supplied is stale, and LRU eviction stays bounded.
{
  const mem = createCredentialMemory();
  let refreshes = 0;
  const saved = [];
  let inLock = false;
  let supplied = cred(1, { expiring: true });
  const spec = makeSpec(async () => {
    refreshes += 1;
    return cred(2);
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    memory: mem,
    credentials: () => (inLock ? cred(3) : supplied),
    onCredentials: (next, info) => { saved.push({ at: next.accessToken, sessionId: info.sessionId }); },
    refreshLock: async (_info, fn) => {
      if (refreshes === 1) inLock = true;
      try { await fn(); } finally { inLock = false; }
    },
  });
  const hostFetch = async (_u, init) => {
    const token = new Headers(init.headers).get("authorization");
    return token === "Bearer at-2" ? new Response("401", { status: 401 }) : new Response(token, { status: 200 });
  };
  const r1 = await auth.fetch(spec, endpoint, hostFetch, endpoint, { headers: { "session-id": "s1" } });
  assert.equal(await r1.text(), "Bearer at-3");
  assert.equal(refreshes, 1, "lock fast path reused C from another server");
  assert.deepEqual(saved, [{ at: "at-2", sessionId: "s1" }], "s1 does not re-save C already read under lock");

  // Later caller supplying B (at-2) must reach C (at-3) without refreshing.
  supplied = cred(2);
  const r2 = await auth.fetch(spec, endpoint, hostFetch, endpoint, { headers: { "session-id": "s2" } });
  assert.equal(await r2.text(), "Bearer at-3");
  assert.equal(refreshes, 1);
}
{
  const mem = createCredentialMemory();
  let n = 0;
  const spec = makeSpec(async () => {
    n += 1;
    return cred(n + 1000);
  });
  let currentId = 0;
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    memory: mem,
    credentials: () => cred(currentId, { expiring: true }),
  });
  for (let i = 1; i <= 270; i += 1) {
    currentId = i;
    await auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint);
  }
  assert.equal(mem.descendants.size, 256, "descendants stays bounded at 256 entries");
  assert.equal(mem.descendants.has("codex\u0000at-1\u0000rt-1"), false, "oldest entry evicted");
  assert.equal(mem.descendants.has("codex\u0000at-270\u0000rt-270"), true, "newest entry retained");
  currentId = 270;
  const res = await auth.fetch(spec, endpoint, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), endpoint);
  assert.equal(await res.text(), "Bearer at-1270", "newest entry resolves without re-refreshing");
  assert.equal(n, 270);
}

// 9. Singleflight abort isolation: caller 1 aborts while caller 2 waits; caller 2 aborts while caller 1 waits; both abort; no-signal waiter.
for (const scenario of ["first-aborts", "second-aborts", "both-abort", "no-signal-peer"]) {
  const gate = deferred();
  let refreshCalls = 0;
  let sharedSignal;
  const spec = makeSpec(async (_cur, { signal }) => {
    refreshCalls += 1;
    sharedSignal = signal;
    return new Promise((resolve, reject) => {
      if (signal.aborted) return reject(signal.reason);
      signal.addEventListener("abort", () => reject(signal.reason), { once: true });
      gate.promise.then(resolve, reject);
    });
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
  });
  const s1 = trackSignal();
  const s2 = scenario === "no-signal-peer" ? null : trackSignal();
  const send = (signal) => auth.fetch(spec, endpoint, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), endpoint, { signal });
  const p1 = send(s1.signal);
  const p2 = send(s2?.signal);
  await flush();
  assert.equal(refreshCalls, 1, `${scenario}: concurrent callers share one refresh`);
  assert.equal(sharedSignal.aborted, false);

  const reason1 = new Error("caller-1-cancelled");
  const reason2 = new Error("caller-2-cancelled");

  if (scenario === "first-aborts" || scenario === "no-signal-peer") {
    s1.controller.abort(reason1);
    assert.equal(sharedSignal.aborted, false, `${scenario}: shared refresh stays alive for remaining waiter`);
    await assert.rejects(p1, (err) => err === reason1);
    assert.equal(s1.activeListeners(), 0, `${scenario}: aborted caller listener removed`);
    gate.resolve(cred(2));
    assert.equal(await (await p2).text(), "Bearer at-2");
    if (s2) assert.equal(s2.activeListeners(), 0, `${scenario}: surviving caller listener removed`);
    assert.equal(sharedSignal.aborted, false);
  } else if (scenario === "second-aborts") {
    let p2Rejected = false;
    p2.catch(() => { p2Rejected = true; });
    s2.controller.abort(reason2);
    assert.equal(sharedSignal.aborted, false, "aborting caller 2 does not abort shared refresh");
    await assert.rejects(p2, (err) => err === reason2);
    assert.equal(p2Rejected, true, "caller 2 rejects immediately without waiting on caller 1");
    assert.equal(s2.activeListeners(), 0);
    gate.resolve(cred(2));
    assert.equal(await (await p1).text(), "Bearer at-2");
    assert.equal(s1.activeListeners(), 0);
  } else {
    s1.controller.abort(reason1);
    assert.equal(sharedSignal.aborted, false, "still one waiter left");
    s2.controller.abort(reason2);
    assert.equal(sharedSignal.aborted, true, "shared refresh aborts synchronously when last waiter aborts");
    assert.equal(sharedSignal.reason, reason2, "shared refresh receives the last waiter's abort reason");
    await assert.rejects(p1, (err) => err === reason1);
    await assert.rejects(p2, (err) => err === reason2);
    assert.equal(s1.activeListeners(), 0);
    assert.equal(s2.activeListeners(), 0);
  }
  assert.equal(refreshCalls, 1);
  await flush();
}

// 10. Pre-aborted signal rejects without starting a refresh or affecting an active waiter; new caller after abort gets a fresh refresh; undefined reason falls back to AbortError.
{
  let refreshCalls = 0;
  let sharedSignal;
  const gate = deferred();
  const spec = makeSpec(async (_cur, { signal }) => {
    refreshCalls += 1;
    sharedSignal = signal;
    if (refreshCalls === 1) {
      return new Promise((resolve, reject) => {
        signal.addEventListener("abort", () => reject(signal.reason), { once: true });
        gate.promise.then(resolve, reject);
      });
    }
    return cred(2);
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
  });

  const pre = new AbortController();
  const preReason = new Error("already-aborted");
  pre.abort(preReason);
  await assert.rejects(
    auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, { signal: pre.signal }),
    (err) => err === preReason,
  );
  assert.equal(refreshCalls, 0, "pre-aborted caller does not start a refresh");

  // Fallback AbortError when signal.reason is undefined.
  await assert.rejects(
    auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, { signal: { aborted: true, reason: undefined } }),
    (err) => err?.name === "AbortError",
  );
  assert.equal(refreshCalls, 0);

  // Active waiter + pre-aborted joiner: active waiter stays unaffected.
  const active = trackSignal();
  const pending = auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, { signal: active.signal });
  await flush();
  assert.equal(refreshCalls, 1);
  await assert.rejects(
    auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, { signal: pre.signal }),
    (err) => err === preReason,
  );
  assert.equal(sharedSignal.aborted, false, "pre-aborted joiner must not abort active refresh");

  // Abort sole active waiter, then immediately start a new caller without abort signal.
  active.controller.abort(new Error("stop"));
  assert.equal(sharedSignal.aborted, true);
  await assert.rejects(pending, /stop/);
  const fresh = await auth.fetch(spec, endpoint, async (_u, init) => new Response(new Headers(init.headers).get("authorization")), endpoint);
  assert.equal(await fresh.text(), "Bearer at-2");
  assert.equal(refreshCalls, 2);
  await flush();
}

// 11. Listener cleanup after normal completion and after refresh failure.
for (const shouldFail of [false, true]) {
  const spec = makeSpec(async () => {
    if (shouldFail) throw new Error("issuer down");
    return cred(2);
  });
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    credentials: () => cred(1, { expiring: true }),
  });
  const tracked = trackSignal();
  const run = auth.fetch(spec, endpoint, async () => new Response("ok"), endpoint, { signal: tracked.signal });
  if (shouldFail) await assert.rejects(run, /issuer down/);
  else await run;
  assert.equal(tracked.activeListeners(), 0, `listener removed after ${shouldFail ? "failure" : "success"}`);
}

// 12. Seeded fuzz: 24 random interleavings of concurrent refreshes, aborts,
// failing saves, and multi-hop stale host supplies.
function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

for (let seed = 1; seed <= 24; seed += 1) {
  const rand = mulberry32(seed);
  const useLock = seed % 2 === 0;
  const mem = createCredentialMemory();
  const spent = new Set();
  const allIssued = [cred(1, { expiring: true })];
  const savedSet = new Map([["s1", new Set()], ["s2", new Set()], ["s3", new Set()]]);
  const sessionKnown = new Map([
    [undefined, [allIssued[0]]],
    ["s1", [allIssued[0]]],
    ["s2", [allIssued[0]]],
    ["s3", [allIssued[0]]],
  ]);
  let latest = 1;
  let minAccepted = 2;
  let saveFailing = true;
  let lockTail = Promise.resolve();
  let lockDepth = 0;
  let lockedHost = allIssued[0];
  const pendingRefreshes = [];
  const pendingSaves = [];
  const trackers = [];

  const spec = makeSpec(async (current, { signal }) => {
    if (signal?.aborted) throw signal.reason;
    return new Promise((resolve, reject) => {
      const entry = { current, signal, resolve, reject, done: false };
      const onAbort = () => {
        if (entry.done) return;
        entry.done = true;
        reject(signal.reason);
      };
      signal?.addEventListener("abort", onAbort, { once: true });
      entry.complete = () => {
        if (entry.done) return;
        entry.done = true;
        signal?.removeEventListener("abort", onAbort);
        assert.equal(spent.has(current.refreshToken), false, `seed ${seed}: spent refresh token ${current.refreshToken} redeemed twice`);
        spent.add(current.refreshToken);
        latest += 1;
        const next = cred(latest);
        allIssued.push(next);
        resolve(next);
      };
      pendingRefreshes.push(entry);
    });
  });

  const sessionPool = [undefined, "s1", "s2", "s3"];
  const auth = createSubscriptionAuthorizer([spec], {
    now: () => 0,
    memory: mem,
    credentials: async ({ sessionId }) => {
      if (lockDepth > 0) return lockedHost;
      // Return a randomly stale credential this session's store has seen.
      const known = sessionKnown.get(sessionId);
      return known[Math.floor(rand() * known.length)];
    },
    onCredentials: async (next, { sessionId }) => {
      if (saveFailing && rand() < 0.7) {
        const d = deferred();
        pendingSaves.push(() => d.reject(new Error("flaky-save")));
        return d.promise;
      }
      const d = deferred();
      pendingSaves.push(() => {
        savedSet.get(sessionId)?.add(next.accessToken);
        const known = sessionKnown.get(sessionId);
        if (!known.some((c) => c.accessToken === next.accessToken)) known.push(next);
        const n = Number(next.accessToken.slice(3));
        const cur = Number(lockedHost.accessToken.slice(3));
        if (n > cur) lockedHost = next;
        d.resolve();
      });
      return d.promise;
    },
    ...(useLock
      ? {
          refreshLock: (_info, fn) => {
            const run = lockTail.then(async () => {
              lockDepth += 1;
              try { return await fn(); } finally { lockDepth -= 1; }
            });
            lockTail = run.catch(() => {});
            return run;
          },
        }
      : {}),
  });

  const hostFetch = async (_u, init) => {
    const token = new Headers(init.headers).get("authorization");
    const n = Number(token.replace("Bearer at-", ""));
    if (n < minAccepted) return new Response("401", { status: 401 });
    return new Response(token, { status: 200 });
  };

  const inFlight = [];
  const abortedSet = new Set();
  for (let step = 0; step < 30; step += 1) {
    const action = rand();
    if (action < 0.4) {
      const sessionId = sessionPool[Math.floor(rand() * sessionPool.length)];
      const tracker = rand() < 0.8 ? trackSignal() : null;
      if (tracker) trackers.push(tracker);
      if (tracker && rand() < 0.1) tracker.controller.abort(new Error("pre"));
      const id = inFlight.length;
      if (tracker?.signal.aborted) abortedSet.add(id);
      const promise = auth.fetch(spec, endpoint, hostFetch, endpoint, {
        headers: sessionId ? { "session-id": sessionId } : {},
        signal: tracker?.signal,
      }).then(
        async (res) => ({ ok: true, token: await res.text() }),
        (err) => ({ ok: false, err }),
      );
      inFlight.push({ id, sessionId, tracker, promise });
    } else if (action < 0.6 && pendingRefreshes.length > 0) {
      const idx = Math.floor(rand() * pendingRefreshes.length);
      pendingRefreshes.splice(idx, 1)[0].complete();
    } else if (action < 0.8 && pendingSaves.length > 0) {
      const idx = Math.floor(rand() * pendingSaves.length);
      pendingSaves.splice(idx, 1)[0]();
    } else if (inFlight.length > 0) {
      const pick = inFlight[Math.floor(rand() * inFlight.length)];
      if (pick.tracker && !pick.tracker.signal.aborted && rand() < 0.5) {
        abortedSet.add(pick.id);
        pick.tracker.controller.abort(new Error(`cancel-${pick.id}`));
      } else if (minAccepted < latest + 1 && minAccepted < 4 && rand() < 0.3) {
        minAccepted = latest + 1;
      }
    }
    await flush();
  }

  // Drain remaining pending refreshes/saves cleanly, then heal onCredentials.
  for (let round = 0; round < 20; round += 1) {
    while (pendingRefreshes.length > 0) pendingRefreshes.shift().complete();
    while (pendingSaves.length > 0) pendingSaves.shift()();
    await flush();
  }
  const outcomes = await Promise.all(inFlight.map((item) => item.promise));
  for (let i = 0; i < outcomes.length; i += 1) {
    if (!abortedSet.has(i) && !outcomes[i].ok) {
      assert.equal(outcomes[i].err?.message, "flaky-save", `seed ${seed}: non-aborted caller ${i} failed unexpectedly: ${outcomes[i].err}`);
    }
  }

  saveFailing = false;
  // Every named session sends a follow-up request with stale supply and must receive and persist the latest token.
  const followUps = ["s1", "s2", "s3"].map((sessionId) =>
    auth.fetch(spec, endpoint, hostFetch, endpoint, { headers: { "session-id": sessionId } }).then((res) => res.text()),
  );
  for (let round = 0; round < 20; round += 1) {
    while (pendingRefreshes.length > 0) pendingRefreshes.shift().complete();
    while (pendingSaves.length > 0) pendingSaves.shift()();
    await flush();
  }
  const tokens = await Promise.all(followUps);
  const expected = `Bearer at-${latest}`;
  for (const token of tokens) assert.equal(token, expected, `seed ${seed}: non-aborted caller must get latest token ${expected}`);
  for (const sessionId of ["s1", "s2", "s3"]) {
    assert.equal(savedSet.get(sessionId).has(`at-${latest}`), true, `seed ${seed}: session ${sessionId} must persist latest token`);
  }
  for (const tracker of trackers) {
    assert.equal(tracker.activeListeners(), 0, `seed ${seed}: no leaked abort listeners`);
  }
}

// 13. Outside test with the real libfx agent: failing onCredentials once per
// sessionId (both the session-less models request and the named session turn)
// causes transport retries to persist the rotated token for each without
// redeeming the spent refresh token again.
{
  const scriptDir = fileURLToPath(new URL(".", import.meta.url));
  const backendOptions = {
    backend,
    nativeAddon: resolve(scriptDir, "../../zig-out/lib/libfx.node"),
    ...(backend === "wasm" ? { wasm: await readFile(resolve(scriptDir, "../../zig-out/bin/fx-core.wasm")) } : {}),
  };
  const replySse =
    'data: {"type":"response.output_item.added","output_index":0,"item":{"type":"message"}}\n\n' +
    'data: {"type":"response.output_text.delta","output_index":0,"delta":"ok"}\n\n' +
    'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":5,"output_tokens":2}}}\n\n';
  const models = {
    data: [
      { id: "grok-4.5", model: "grok-4.5", api_backend: "responses", context_window: 500000, supports_reasoning_effort: true, reasoning_efforts: [{ value: "low" }, { value: "high" }] },
    ],
  };
  const languageModels = { models: [{ id: "grok-4.5", input_modalities: ["text", "image"], output_modalities: ["text"] }] };
  const tokenUrl = "https://auth.x.ai/oauth2/token";
  const userinfoUrl = "https://auth.x.ai/oauth2/userinfo";
  const modelsUrl = "https://cli-chat-proxy.grok.com/v1/models";
  const languageModelsUrl = "https://api.x.ai/v1/language-models";
  const responsesUrl = "https://cli-chat-proxy.grok.com/v1/responses";
  let refreshes = 0;
  const failed = new Set();
  const attempts = new Map();
  const savedBySession = new Map();
  const spent = new Set();
  const fetch = async (input, init = {}) => {
    const url = String(input?.url ?? input);
    if (url === modelsUrl) return Response.json(models);
    if (url === languageModelsUrl) return Response.json(languageModels);
    if (url === tokenUrl) {
      const rt = new URLSearchParams(String(init.body)).get("refresh_token");
      assert.equal(spent.has(rt), false, `spent refresh token ${rt} redeemed twice`);
      spent.add(rt);
      refreshes += 1;
      return Response.json({ access_token: `at-${refreshes + 1}`, refresh_token: `rt-${refreshes + 1}`, expires_in: 864000, token_type: "Bearer" });
    }
    if (url === userinfoUrl) return Response.json({ sub: "acct-1", email: "user@example.com" });
    if (url === responsesUrl) return new Response(replySse, { status: 200, headers: { "content-type": "text/event-stream" } });
    return new Response(`unexpected ${url}`, { status: 599 });
  };
  const agent = createFxAgent({
    ...backendOptions,
    durability: durableMemory(),
    provider: "grok",
    model: "grok-4.5",
    fetch,
    credentials: () => ({ accessToken: "at-1", refreshToken: "rt-1", accountId: "acct-1", expiresAt: Date.now() + 60_000 }),
    onCredentials: (next, { sessionId }) => {
      attempts.set(sessionId, (attempts.get(sessionId) ?? 0) + 1);
      if (!failed.has(sessionId)) {
        failed.add(sessionId);
        throw new Error("transient save failure");
      }
      savedBySession.set(sessionId, next.accessToken);
    },
  });
  try {
    const session = agent.session();
    const first = session.prompt("say ok");
    const { sessionId } = await first.accepted;
    assert.ok(sessionId, "outside: accepted turn has a sessionId");
    let text = "";
    for await (const event of first) if (event.type === "text_delta") text += event.delta;
    assert.equal((await first.result).stopReason, "end_turn");
    assert.equal(text, "ok");
    assert.equal(refreshes, 1, "outside: one refresh even when onCredentials fails once per sessionId");
    assert.equal(savedBySession.get(undefined), "at-2", "outside: session-less save retried and persisted at-2");
    assert.equal(savedBySession.get(sessionId), "at-2", "outside: named session save retried and persisted at-2");
    assert.equal(attempts.get(undefined), 2, "outside: session-less onCredentials called twice (fail then succeed)");
    assert.equal(attempts.get(sessionId), 2, "outside: named session onCredentials called twice (fail then succeed)");
  } finally {
    await agent.close();
  }

  // 14. Outside fuzz: 20 deterministic iterations on the real libfx agent mixing
  // first-attempt onCredentials failures (none, session-less, named, or both),
  // stale vs updated host credentials() supplies, and cancelling either the
  // refresh initiator or a concurrent joining chat mid-refresh.
  const seed = 0x80312026;
  let lcg = seed >>> 0;
  const nextInt = (limit) => {
    lcg = (Math.imul(lcg, 1664525) + 1013904223) >>> 0;
    return (lcg >>> 16) % limit;
  };
  const failModes = ["none", "sessionless", "named", "both"];
  const cancelModes = ["none", "cancel-first", "cancel-second", "single"];
  for (let i = 0; i < 20; i += 1) {
    const failMode = failModes[nextInt(failModes.length)];
    const staleHost = nextInt(2) === 1;
    const cancelMode = cancelModes[nextInt(cancelModes.length)];
    const label = `outside fuzz seed 0x${seed.toString(16)} iter ${i} (${failMode}, stale=${staleHost}, ${cancelMode})`;
    const initial = { accessToken: "at-1", refreshToken: "rt-1", accountId: "acct-1", expiresAt: Date.now() + 60_000 };
    const tokenStarted = deferred();
    const tokenGate = deferred();
    const secondWaiting = deferred();
    const seedSpent = new Set();
    const seedFailed = new Set();
    const seedAttempts = new Map();
    const savedCreds = new Map();
    let seedRefreshes = 0;
    let credCalls = 0;
    let tokenAborted = false;
    const shouldFailOnce = (sessionId) =>
      failMode === "both" ||
      (failMode === "sessionless" && sessionId === undefined) ||
      (failMode === "named" && sessionId !== undefined);
    const seedFetch = async (input, init = {}) => {
      const url = String(input?.url ?? input);
      if (url === modelsUrl) return Response.json(models);
      if (url === languageModelsUrl) return Response.json(languageModels);
      if (url === tokenUrl) {
        const rt = new URLSearchParams(String(init.body)).get("refresh_token");
        assert.equal(seedSpent.has(rt), false, `${label}: spent refresh token ${rt} redeemed twice`);
        seedSpent.add(rt);
        seedRefreshes += 1;
        tokenStarted.resolve();
        await new Promise((resolveWait, rejectWait) => {
          const onAbort = () => {
            tokenAborted = true;
            rejectWait(init.signal?.reason ?? new DOMException("Aborted", "AbortError"));
          };
          if (init.signal?.aborted) return onAbort();
          init.signal?.addEventListener("abort", onAbort, { once: true });
          tokenGate.promise.then(() => {
            init.signal?.removeEventListener("abort", onAbort);
            resolveWait();
          });
        });
        return Response.json({ access_token: `at-${seedRefreshes + 1}`, refresh_token: `rt-${seedRefreshes + 1}`, expires_in: 864000, token_type: "Bearer" });
      }
      if (url === userinfoUrl) return Response.json({ sub: "acct-1", email: "user@example.com" });
      if (url === responsesUrl) {
        assert.equal(new Headers(init.headers).get("authorization"), "Bearer at-2", `${label}: responses carried rotated token`);
        return new Response(replySse, { status: 200, headers: { "content-type": "text/event-stream" } });
      }
      return new Response(`unexpected ${url}`, { status: 599 });
    };
    const seedAgent = createFxAgent({
      ...backendOptions,
      durability: durableMemory(),
      provider: "grok",
      model: "grok-4.5",
      fetch: seedFetch,
      credentials: ({ sessionId }) => {
        credCalls += 1;
        if (credCalls === 2) secondWaiting.resolve();
        return staleHost ? { ...initial } : (savedCreds.get(sessionId) ?? { ...initial });
      },
      onCredentials: (next, { sessionId }) => {
        seedAttempts.set(sessionId, (seedAttempts.get(sessionId) ?? 0) + 1);
        if (shouldFailOnce(sessionId) && !seedFailed.has(sessionId)) {
          seedFailed.add(sessionId);
          throw new Error("transient save failure");
        }
        savedCreds.set(sessionId, next);
      },
    });
    try {
      const s1 = seedAgent.session();
      const t1 = s1.prompt("one");
      const { sessionId: id1 } = await t1.accepted;
      await tokenStarted.promise;
      const survivors = [];
      let cancelled = null;
      if (cancelMode === "single") {
        tokenGate.resolve();
        survivors.push([id1, t1]);
      } else {
        assert.equal(credCalls, 1, `${label}: only initiator read credentials before peer started`);
        const s2 = seedAgent.session();
        const t2 = s2.prompt("two");
        const { sessionId: id2 } = await t2.accepted;
        await secondWaiting.promise;
        await flush();
        if (cancelMode === "cancel-first") {
          await s1.cancel();
          cancelled = t1;
          survivors.push([id2, t2]);
        } else if (cancelMode === "cancel-second") {
          await s2.cancel();
          cancelled = t2;
          survivors.push([id1, t1]);
        } else {
          survivors.push([id1, t1], [id2, t2]);
        }
        if (cancelled) {
          assert.equal((await cancelled.result).stopReason, "cancelled", `${label}: cancelled turn stopReason`);
        }
        tokenGate.resolve();
      }
      for (const [sid, turn] of survivors) {
        let reply = "";
        for await (const event of turn) if (event.type === "text_delta") reply += event.delta;
        assert.equal((await turn.result).stopReason, "end_turn", `${label}: survivor ${sid} stopReason`);
        assert.equal(reply, "ok", `${label}: survivor ${sid} reply`);
      }
      assert.equal(tokenAborted, false, `${label}: shared refresh aborted while a survivor waited`);
      assert.equal(seedRefreshes, 1, `${label}: refresh token redeemed once while a survivor stays alive`);
      for (const sid of [undefined, ...survivors.map(([id]) => id)]) {
        assert.equal(seedFailed.has(sid), shouldFailOnce(sid), `${label}: expected failure injection for ${sid}`);
        assert.equal(savedCreds.get(sid)?.accessToken, "at-2", `${label}: session ${sid} persisted at-2`);
        assert.equal(seedAttempts.get(sid), shouldFailOnce(sid) ? 2 : 1, `${label}: session ${sid} save attempts`);
      }
      for (const sid of seedFailed) {
        assert.equal(savedCreds.get(sid)?.accessToken, "at-2", `${label}: failed session ${sid} retried and persisted at-2`);
      }
    } finally {
      tokenGate.resolve();
      await seedAgent.close();
    }
  }
}

await flush();
assert.deepEqual(unhandled, [], `unexpected unhandled rejections: ${unhandled}`);
console.log(`${process.versions.bun ? "Bun" : "Node"} ${backend} subscription refresh tests passed`);
