#!/usr/bin/env node
// Subscription error-body masking: prior rotated and proactively refreshed
// credentials, overlapping tokens, and plain-text or double-escaped \u00XX
// printable-ASCII forms. No network.
import { strict as assert } from "node:assert";
import { createCredentialMemory, createSubscriptionAuthorizer } from "../subscription.js";

const endpoint = "https://provider.example/v1/responses";
const accountId = "acct-fixture";

function makeSpec(onRefresh) {
  return {
    provider: "fixture",
    matches: (url) => url === endpoint,
    sessionId: (headers) => headers.get("session-id"),
    normalize: (value) => ({
      accessToken: value.accessToken,
      ...(value.refreshToken === undefined ? {} : { refreshToken: value.refreshToken }),
      accountId: value.accountId ?? accountId,
      ...(value.expiresAt === undefined ? {} : { expiresAt: value.expiresAt }),
    }),
    refresh: onRefresh,
    authorize(headers, _url, creds) {
      headers.set("authorization", `Bearer ${creds.accessToken}`);
    },
  };
}

function decodePrintableUnicode(text, isJson) {
  const re = isJson ? /\\\\u00([2-6][0-9a-fA-F]|7[0-9a-eA-E])/g : /\\u00([2-6][0-9a-fA-F]|7[0-9a-eA-E])/g;
  return text.replace(re, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
}

function assertMasked(text, secrets, { isJson = false, label }) {
  const strings = [];
  if (isJson) {
    let parsed;
    assert.doesNotThrow(() => { parsed = JSON.parse(text); }, `${label}: JSON must stay parseable: ${text}`);
    for (const stack = [parsed]; stack.length; ) {
      const node = stack.pop();
      if (typeof node === "string") strings.push(node);
      else if (Array.isArray(node)) for (const item of node) stack.push(item);
      else if (node && typeof node === "object") {
        for (const key of Object.keys(node)) { strings.push(key); stack.push(node[key]); }
      }
    }
  } else {
    strings.push(text);
  }
  for (const str of strings) {
    const decoded = decodePrintableUnicode(str, false);
    for (const secret of secrets) {
      assert.equal(str.includes(secret), false, `${label}: raw secret survived (${secret}) in ${str}`);
      assert.equal(decoded.includes(secret), false, `${label}: escaped secret survived (${secret}) in ${str}`);
    }
  }
}

async function runFetch(auth, responder) {
  const spec = auth.specFor(endpoint);
  assert.ok(spec);
  return auth.fetch(spec, endpoint, responder, endpoint, { method: "POST" });
}

const failures = [];
async function check(name, fn) {
  try {
    await fn();
  } catch (error) {
    failures.push({ name, error });
  }
}

// 1. 401 refresh: retry error body echoing prior and next credentials is masked.
for (const status of [400, 403, 500]) {
  for (const isJson of [false, true]) {
    await check(`401 refresh status=${status} json=${isJson}`, async () => {
      const prior = { accessToken: "at-prior-alpha-1", refreshToken: "rt-prior-alpha-1", expiresAt: Date.now() + 3_600_000 };
      const next = { accessToken: "at-next-beta-2", refreshToken: "rt-next-beta-2", expiresAt: Date.now() + 3_600_000 };
      const auth = createSubscriptionAuthorizer([makeSpec(async () => next)], { credentials: () => prior });
      let calls = 0;
      const res = await runFetch(auth, async () => {
        calls += 1;
        if (calls === 1) return new Response("unauthorized", { status: 401 });
        const payload = isJson
          ? JSON.stringify({ error: `old=${prior.accessToken} oldrt=${prior.refreshToken} new=${next.accessToken} newrt=${next.refreshToken}` })
          : `old=${prior.accessToken} oldrt=${prior.refreshToken} new=${next.accessToken} newrt=${next.refreshToken}`;
        return new Response(payload, {
          status,
          headers: { "content-type": isJson ? "application/json" : "text/plain", "content-length": String(payload.length), "content-encoding": "identity" },
        });
      });
      assert.equal(calls, 2);
      assert.equal(res.status, status);
      assert.equal(res.headers.has("content-length"), false);
      assert.equal(res.headers.has("content-encoding"), false);
      const body = await res.text();
      assertMasked(body, [prior.accessToken, prior.refreshToken, next.accessToken, next.refreshToken], { isJson, label: `401 ${status} json=${isJson}` });
    });
  }
}

// 2. Proactive refresh: first error response echoing supplied and used credentials is masked.
for (const isJson of [false, true]) {
  await check(`proactive refresh json=${isJson}`, async () => {
    const nowMs = 1_700_000_000_000;
    const supplied = { accessToken: "at-supplied-expiring-1", refreshToken: "rt-supplied-expiring-1", expiresAt: nowMs + 60_000 };
    const used = { accessToken: "at-used-fresh-2", refreshToken: "rt-used-fresh-2", expiresAt: nowMs + 3_600_000 };
    let refreshed = 0;
    const auth = createSubscriptionAuthorizer([makeSpec(async () => { refreshed += 1; return used; })], {
      credentials: () => supplied,
      now: () => nowMs,
    });
    const res = await runFetch(auth, async () => {
      const payload = isJson
        ? JSON.stringify({ detail: `${supplied.accessToken} ${supplied.refreshToken} ${used.accessToken}` })
        : `${supplied.accessToken} ${supplied.refreshToken} ${used.accessToken}`;
      return new Response(payload, { status: 403 });
    });
    assert.equal(refreshed, 1);
    const body = await res.text();
    assertMasked(body, [supplied.accessToken, supplied.refreshToken, used.accessToken], { isJson, label: `proactive json=${isJson}` });
  });
}

// 3. Cached descendant in memory: host still supplies stale token; refusal echoes both.
await check("cached descendant supplied token masked", async () => {
  const nowMs = 1_700_000_000_000;
  const supplied = { accessToken: "at-stale-host-1", refreshToken: "rt-stale-host-1", expiresAt: nowMs + 60_000 };
  const used = { accessToken: "at-cached-desc-2", refreshToken: "rt-cached-desc-2", expiresAt: nowMs + 3_600_000 };
  const memory = createCredentialMemory();
  const auth = createSubscriptionAuthorizer([makeSpec(async () => used)], {
    credentials: () => supplied,
    now: () => nowMs,
    memory,
  });
  const ok = await runFetch(auth, async () => new Response("ok", { status: 200 }));
  assert.equal(ok.status, 200);
  const res = await runFetch(auth, async () => new Response(`stale=${supplied.accessToken} rt=${supplied.refreshToken} cur=${used.accessToken}`, { status: 500 }));
  const body = await res.text();
  assertMasked(body, [supplied.accessToken, supplied.refreshToken, used.accessToken], { label: "cached descendant" });
});

// 4. Concurrent refresh: retry after 401 sees newer credentials from host; masks all.
await check("concurrent refresh masks used and latest.supplied", async () => {
  const nowMs = 1_700_000_000_000;
  const initialSupplied = { accessToken: "at-init-sup-0", refreshToken: "rt-init-sup-0", expiresAt: nowMs + 60_000 };
  const initialUsed = { accessToken: "at-init-used-1", refreshToken: "rt-init-used-1", expiresAt: nowMs + 3_600_000 };
  const latestSupplied = { accessToken: "at-latest-sup-2", refreshToken: "rt-latest-sup-2", expiresAt: nowMs + 60_000 };
  const latestUsed = { accessToken: "at-latest-used-3", refreshToken: "rt-latest-used-3", expiresAt: nowMs + 3_600_000 };
  let step = 0;
  let refreshCalls = 0;
  const auth = createSubscriptionAuthorizer([
    makeSpec(async (creds) => {
      refreshCalls += 1;
      if (creds.accessToken === initialSupplied.accessToken) return initialUsed;
      if (creds.accessToken === latestSupplied.accessToken) return latestUsed;
      throw new Error(`unexpected refresh for ${creds.accessToken}`);
    }),
  ], {
    credentials: () => (step === 0 ? initialSupplied : latestSupplied),
    now: () => nowMs,
  });
  let fetches = 0;
  const res = await runFetch(auth, async () => {
    fetches += 1;
    if (fetches === 1) {
      step = 1;
      return new Response("expired", { status: 401 });
    }
    return new Response(
      JSON.stringify({
        error: [
          initialSupplied.accessToken,
          initialSupplied.refreshToken,
          initialUsed.accessToken,
          initialUsed.refreshToken,
          latestSupplied.accessToken,
          latestSupplied.refreshToken,
          latestUsed.accessToken,
        ].join(" "),
      }),
      { status: 400 },
    );
  });
  assert.equal(fetches, 2);
  assert.equal(refreshCalls, 2);
  const body = await res.text();
  assertMasked(body, [
    initialSupplied.accessToken,
    initialSupplied.refreshToken,
    initialUsed.accessToken,
    initialUsed.refreshToken,
    latestSupplied.accessToken,
    latestSupplied.refreshToken,
    latestUsed.accessToken,
  ], { isJson: true, label: "concurrent refresh" });
});

// 4b. 401 refresh where latest.used keeps used's accessToken while latest.supplied carries a newer refreshToken.
await check("401 refresh masks distinct latest.supplied and latest.used refreshToken alongside next", async () => {
  const nowMs = 1_700_000_000_000;
  const supplied = { accessToken: "at-same-sup-0", refreshToken: "rt-same-sup-0", expiresAt: nowMs + 60_000 };
  const used = { accessToken: "at-same-used-1", refreshToken: "rt-same-used-1", expiresAt: nowMs + 3_600_000 };
  const latestSupplied = { accessToken: "at-same-used-1", refreshToken: "rt-same-latest-sup-2", expiresAt: nowMs + 3_600_000 };
  const next = { accessToken: "at-same-next-3", refreshToken: "rt-same-next-3", expiresAt: nowMs + 3_600_000 };
  let step = 0;
  const auth = createSubscriptionAuthorizer([
    makeSpec(async (creds) => (creds.accessToken === supplied.accessToken ? used : next)),
  ], { credentials: () => (step === 0 ? supplied : latestSupplied), now: () => nowMs });
  let fetches = 0;
  const res = await runFetch(auth, async () => {
    fetches += 1;
    if (fetches === 1) {
      step = 1;
      return new Response("expired", { status: 401 });
    }
    return new Response([supplied.refreshToken, used.refreshToken, latestSupplied.refreshToken, next.refreshToken, next.accessToken].join(" "), { status: 500 });
  });
  assert.equal(fetches, 2);
  const body = await res.text();
  assertMasked(body, [supplied.refreshToken, used.refreshToken, latestSupplied.refreshToken, next.refreshToken, next.accessToken], { label: "same access latest.supplied" });
});

// 5. Plain-text \u00XX escapes (lowercase, uppercase, boundary 0x20/0x7e, access & refresh).
await check("plain-text unicode escapes masked", async () => {
  const creds = { accessToken: "tok_opaque~a b", refreshToken: "rt_opaque_Z9" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const wire = "refused tok\\u005fopaque\\u007ea\\u0020b and rt\\u005Fopaque\\u005FZ9 and \\u0074\\u006f\\u006b_opaque~a b";
  const res = await runFetch(auth, async () => new Response(wire, { status: 403 }));
  const body = await res.text();
  assertMasked(body, [creds.accessToken, creds.refreshToken], { label: "plain-text unicode" });
});

// 6. Double-escaped JSON \u00XX escapes (object, array, string, quote, backslash, mixed).
await check("double-escaped JSON unicode escapes masked and stay valid JSON", async () => {
  const creds = { accessToken: "tok_a", refreshToken: "rt_b" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const cases = [
    '{"error":"refused tok\\\\u005fa"}',
    '{"error":"refused tok\\\\u005Fa and rt\\\\u005fb"}',
    '["tok\\\\u005fa","ok"]',
    '"tok\\\\u005fa"',
    '{"error":"refused \\\\u0074\\\\u006f\\\\u006b\\\\u005f\\\\u0061"}',
    '{"error":"refused x\\\\\\\\u005fa tok\\\\u005fa"}',
  ];
  for (const wire of cases) {
    const res = await runFetch(auth, async () => new Response(wire, { status: 400 }));
    const body = await res.text();
    assertMasked(body, [creds.accessToken, creds.refreshToken], { isJson: true, label: `double-escaped ${wire}` });
  }
});

// 6b. Double-escaped JSON with quote and backslash inside the secret.
await check("double-escaped JSON with quote and backslash in secret", async () => {
  const quoteCreds = { accessToken: 'tok"a', refreshToken: "tok\\b" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => quoteCreds)], { credentials: () => quoteCreds });
  const wire = '{"error":"refused tok\\\\u0022a and tok\\\\u005cb"}';
  const res = await runFetch(auth, async () => new Response(wire, { status: 400 }));
  const body = await res.text();
  assertMasked(body, [quoteCreds.accessToken, quoteCreds.refreshToken], { isJson: true, label: "double-escaped quote/backslash" });

  // Mixed JSON-escaped quote and double-escaped unicode underscore.
  const mixedCreds = { accessToken: 'tok"_a' };
  const mixedAuth = createSubscriptionAuthorizer([makeSpec(async () => mixedCreds)], { credentials: () => mixedCreds });
  const mixedWire = '{"error":"refused tok\\"\\\\u005fa"}';
  const mixedRes = await runFetch(mixedAuth, async () => new Response(mixedWire, { status: 400 }));
  const mixedBody = await mixedRes.text();
  assert.doesNotThrow(() => JSON.parse(mixedBody));
  assert.equal(mixedBody.includes("tok"), false, `mixed escape survived: ${mixedBody}`);

  // Plain JSON-escaped secret remains valid JSON.
  const escWire = '{"error":"refused tok\\"a and tok\\\\b"}';
  const escRes = await runFetch(auth, async () => new Response(escWire, { status: 400 }));
  const escBody = await escRes.text();
  assert.doesNotThrow(() => JSON.parse(escBody));
  assert.equal(escBody.includes("tok"), false, `json-escaped secret survived: ${escBody}`);
});

// 7. Single-escaped JSON \u00XX escapes stay masked.
await check("single-escaped JSON unicode escapes still masked", async () => {
  const creds = { accessToken: "tok_a" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const wire = '{"error":"refused tok\\u005fa"}';
  const res = await runFetch(auth, async () => new Response(wire, { status: 400 }));
  const body = await res.text();
  assertMasked(body, [creds.accessToken], { isJson: true, label: "single-escaped JSON" });
});

// 8. Overlapping, substring, and self-overlapping secrets mask the whole union.
await check("overlapping secrets mask whole union", async () => {
  const creds = { accessToken: "tok_abc_1", refreshToken: "abc_1_def" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const plain = await (await runFetch(auth, async () => new Response("tok_abc_1_def", { status: 400 }))).text();
  assert.equal(plain, "*".repeat("tok_abc_1_def".length));
  const escaped = await (await runFetch(auth, async () => new Response("tok\\u005fabc\\u005f1\\u005fdef", { status: 400 }))).text();
  assert.equal(escaped, "*".repeat("tok\\u005fabc\\u005f1\\u005fdef".length));
  const json = await (await runFetch(auth, async () => new Response('{"e":"tok\\\\u005fabc\\\\u005f1\\\\u005fdef"}', { status: 400 }))).text();
  assert.equal(JSON.parse(json).e, "*".repeat("tok\\u005fabc\\u005f1\\u005fdef".length));

  // Substring: shorter token never leaves longer token's tail exposed.
  const sub = { accessToken: "tok_short", refreshToken: "tok_short_and_longer" };
  const subAuth = createSubscriptionAuthorizer([makeSpec(async () => sub)], { credentials: () => sub });
  const subBody = await (await runFetch(subAuth, async () => new Response("tok_short_and_longer", { status: 400 }))).text();
  assert.equal(subBody, "*".repeat("tok_short_and_longer".length));

  // Self-overlapping token: ababa with secret aba.
  const self = { accessToken: "aba" };
  const selfAuth = createSubscriptionAuthorizer([makeSpec(async () => self)], { credentials: () => self });
  const selfBody = await (await runFetch(selfAuth, async () => new Response("ababa", { status: 400 }))).text();
  assert.equal(selfBody, "*****");
});

// 9. Benign escapes preserved verbatim alone and alongside a masked secret.
await check("benign unicode escapes preserved verbatim", async () => {
  const creds = { accessToken: "tok_secret_9" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const plainAlone = "ok marker \\u0041 stays";
  assert.equal(await (await runFetch(auth, async () => new Response(plainAlone, { status: 400 }))).text(), plainAlone);
  const plainMixed = "keep \\u0041 hide tok\\u005fsecret_9 keep \\u0041";
  assert.equal(await (await runFetch(auth, async () => new Response(plainMixed, { status: 400 }))).text(), "keep \\u0041 hide ***************** keep \\u0041");
  const jsonAlone = '{"msg":"keep \\\\u0041 stays"}';
  assert.equal(await (await runFetch(auth, async () => new Response(jsonAlone, { status: 400 }))).text(), jsonAlone);
  const jsonMixed = '{"msg":"keep \\\\u0041 hide tok\\\\u005fsecret_9"}';
  assert.equal(await (await runFetch(auth, async () => new Response(jsonMixed, { status: 400 }))).text(), '{"msg":"keep \\\\u0041 hide *****************"}');
});

// 10. Non-printable, invalid, uppercase-U, and truncated escapes are untouched.
await check("non-printable and invalid escapes untouched", async () => {
  const creds = { accessToken: "tok_secret_9" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const plain = "\\u001f \\u007f \\u00zz \\u00+5 \\u00 5 \\U005f \\u005 \\u00";
  assert.equal(await (await runFetch(auth, async () => new Response(plain, { status: 400 }))).text(), plain);
  const json = '{"bad":"\\\\u001f \\\\u007f \\\\u00zz \\\\u00+5 \\\\u00 5 \\\\U005f \\\\u005 \\\\u00"}';
  assert.equal(await (await runFetch(auth, async () => new Response(json, { status: 400 }))).text(), json);
  // Secret matching what \u001f or \u007f would decode to is not triggered by non-printable escapes.
  const ctrlAuth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: "a\x7fb" }))], { credentials: () => ({ accessToken: "a\x7fb" }) });
  assert.equal(await (await runFetch(ctrlAuth, async () => new Response("a\\u007fb", { status: 400 }))).text(), "a\\u007fb");
});

// 11. Surrogate pairs before a secret keep exact UTF-16 alignment.
await check("surrogate pairs preserve masking offsets", async () => {
  const creds = { accessToken: "tok_emoji_1" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  const plain = "😀🎉 tok_emoji_1 and tok\\u005femoji_1 end";
  const plainOut = await (await runFetch(auth, async () => new Response(plain, { status: 400 }))).text();
  assert.equal(plainOut, "😀🎉 *********** and **************** end");
  const json = '{"e":"😀 tok\\\\u005femoji_1"}';
  const jsonOut = await (await runFetch(auth, async () => new Response(json, { status: 400 }))).text();
  assert.equal(jsonOut, '{"e":"😀 ****************"}');
});

// 12. 200, bodiless, redirects, literal backslash-u secret, and malformed JSON.
await check("boundary responses and literal escape token", async () => {
  const creds = { accessToken: "tok\\u005flit" };
  const auth = createSubscriptionAuthorizer([makeSpec(async () => creds)], { credentials: () => creds });
  // 200 passes untouched.
  const ok = new Response("data: tok\\u005flit", { status: 200 });
  assert.equal(await runFetch(auth, async () => ok), ok);
  // Bodiless passes untouched.
  const empty = new Response(null, { status: 204 });
  assert.equal(await runFetch(auth, async () => empty), empty);
  // Opaque/followed redirect passes untouched.
  const followed = { status: 302, statusText: "Found", headers: new Headers(), body: null, redirected: true };
  assert.equal(await runFetch(auth, async () => followed), followed);
  // Direct 302 body is masked.
  const redir = await (await runFetch(auth, async () => new Response("moved tok\\u005flit", { status: 302 }))).text();
  assert.equal(redir, "moved ************");
  // Malformed JSON starting with { stays replaced with fallback notice.
  const badJson = await (await runFetch(auth, async () => new Response("{broken tok\\u005flit", { status: 400 }))).text();
  assert.equal(badJson, "Provider error details could not be decoded");
});

// 13. Fixed-seed fuzz test: 2000 iterations including quotes, backslashes, and rotations.
await check("seeded fuzz (2000 iterations)", async () => {
  let seed = 0x5eed1234;
  const nextRand = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const alphabet = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+/=:~"\\';
  const denseAlphabet = 'abcXYZ012_~""\\\\';
  const randToken = (dense = false) => {
    const chars = dense ? denseAlphabet : alphabet;
    const len = (dense ? 7 : 10) + (nextRand() % 19);
    let out = "";
    for (let i = 0; i < len; i += 1) out += chars[nextRand() % chars.length];
    return out;
  };
  const escapeSome = (token, slashes, isJson) => {
    const prefix = "\\".repeat(slashes) + "u00";
    let out = "";
    for (const ch of token) {
      if ((nextRand() & 3) === 0) {
        const hex = ch.charCodeAt(0).toString(16).padStart(2, "0");
        out += prefix + ((nextRand() & 1) === 0 ? hex : hex.toUpperCase());
      } else if (isJson && (ch === '"' || ch === "\\")) {
        out += "\\" + ch;
      } else {
        out += ch;
      }
    }
    return out;
  };
  const nowMs = 1_700_000_000_000;
  for (let i = 0; i < 2000; i += 1) {
    const mode = i % 3;
    const dense = (i & 1) === 1;
    const t1 = randToken(dense);
    const overlap = (nextRand() & 3) === 0;
    const r1 = overlap ? t1.slice(3) + randToken(dense).slice(0, 6) : randToken(dense);
    const t2 = (nextRand() & 3) === 0 ? t1.slice(2) + randToken(dense).slice(0, 6) : randToken(dense);
    const r2 = randToken(dense);
    const prior = { accessToken: t1, refreshToken: r1, expiresAt: mode === 2 ? nowMs + 60_000 : nowMs + 3_600_000 };
    const next = { accessToken: t2, refreshToken: r2, expiresAt: nowMs + 3_600_000 };
    const auth = createSubscriptionAuthorizer([makeSpec(async () => next)], {
      credentials: () => prior,
      now: () => nowMs,
    });
    const activeSecrets = mode === 0 ? [t1, r1] : [t1, r1, t2, r2];
    const picked = overlap ? t1 + r1.slice(t1.length - 3) : activeSecrets[nextRand() % activeSecrets.length];
    const second = activeSecrets[nextRand() % activeSecrets.length];
    const isJson = (nextRand() & 1) === 0;
    const slashes = isJson ? ((nextRand() & 1) === 0 ? 2 : 1) : 1;
    const lead = (nextRand() & 1) === 0 ? "😀 " : "";
    const status = [302, 400, 403, 429, 500][nextRand() % 5];
    const noise = isJson ? "\\\\u0041 \\\\u001f \\\\u007f \\\\u00zz \\\\u00" : "\\u0041 \\u001f \\\\u007f \\u00zz \\u00";
    const wire = isJson
      ? `{"e":"${lead}${escapeSome(picked, slashes, true)} ${noise} ${escapeSome(second, slashes, true)}","tail":"${escapeSome(picked.slice(0, -1), slashes, true)}"}`
      : `${lead}${escapeSome(picked, 1, false)} ${noise} ${escapeSome(second, 1, false)}`;
    let calls = 0;
    const res = await runFetch(auth, async () => {
      calls += 1;
      if (mode === 1 && calls === 1) return new Response("retry", { status: 401 });
      return new Response(wire, { status });
    });
    const body = await res.text();
    assertMasked(body, activeSecrets, { isJson, label: `fuzz iter=${i} mode=${mode} json=${isJson} slashes=${slashes}` });

    // Benign body without any secret stays verbatim.
    if (i < 200) {
      const benign = isJson ? `{"ok":"${lead}${noise}"}` : `${lead}${noise}`;
      const benignAuth = createSubscriptionAuthorizer([makeSpec(async () => next)], { credentials: () => ({ accessToken: t1 }) });
      const benignOut = await (await runFetch(benignAuth, async () => new Response(benign, { status }))).text();
      assert.equal(benignOut, benign, `fuzz benign iter=${i}`);
    }
  }
});

// 14. Hybrid escapes in double-escaped JSON, JSON object keys, and plain-text JSON fragments.
await check("hybrid escapes in JSON, keys, and plain-text fragments", async () => {
  const hybridCases = [
    ['a"b"c', '{"e":"a\\"b\\\\u0022c"}'],
    ['a"b\\c', '{"e":"a\\"b\\\\u005cc"}'],
    ["a\\b\\c", '{"e":"a\\\\b\\\\u005cc"}'],
    ['tok\t"a', '{"e":"tok\\t\\\\u0022a"}'],
    ['a"b"c', '{"a\\"b\\\\u0022c":"ok"}'],
    ["tok_key_1", '{"tok\\\\u005fkey_1":"v","tok_key_1":"w"}'],
  ];
  for (const [secret, wire] of hybridCases) {
    const auth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: secret }))], { credentials: () => ({ accessToken: secret }) });
    const body = await (await runFetch(auth, async () => new Response(wire, { status: 400 }))).text();
    assertMasked(body, [secret], { isJson: true, label: `hybrid ${secret}` });
  }
  // Plain-text (non-JSON-prefixed) fragment still masks JSON-escaped copies.
  const fragSecret = 'tok"frag\\1';
  const fragAuth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: fragSecret }))], { credentials: () => ({ accessToken: fragSecret }) });
  const fragBody = await (await runFetch(fragAuth, async () => new Response('HTTP 400: {"e":"tok\\"frag\\\\1"}', { status: 400 }))).text();
  assert.equal(fragBody, 'HTTP 400: {"e":"************"}');
});

// 15. Quote/backslash secrets never corrupt valid JSON into invalid JSON.
await check("quote and backslash secrets keep JSON valid", async () => {
  const cases = [
    ['tok_"', '{"e":"tok\\\\u005f"}', false],
    ['tok_"', '{"e":"tok\\\\u005f\\""}', true],
    ["tok_\\", '{"e":"tok\\\\u005f\\""}', false],
    ["tok_\\", '{"e":"tok\\\\u005f\\\\"}', true],
    ['"/a\\', '{"e":"\\"/a\\\\"}', true],
    ['"\\a_', '{"e":"\\"\\\\a\\\\u005f"}', true],
    ['tok"', '{"e":"tok"}', false],
    ['tok"', '{"e":"tok\\""}', true],
    ["tok\\", '{"e":"tok\\\\"}', true],
    ['"tok', '{"e":"tok"}', false],
    ['"tok', '{"e":"\\"tok"}', true],
    ["\\", '{"e":"a\\\\b\\\\u005cc"}', true],
  ];
  for (const [secret, wire, shouldMask] of cases) {
    const auth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: secret }))], { credentials: () => ({ accessToken: secret }) });
    const body = await (await runFetch(auth, async () => new Response(wire, { status: 400 }))).text();
    const parsed = JSON.parse(body);
    if (shouldMask) assertMasked(body, [secret], { isJson: true, label: `valid-json ${secret}` });
    else assert.equal(typeof parsed.e, "string");
  }
});

// 16. __proto__ key stays an own data property without touching Object.prototype.
await check("__proto__ key handled safely without prototype mutation", async () => {
  const secret = "tok_a";
  const auth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: secret }))], { credentials: () => ({ accessToken: secret }) });
  const wire = '{"__proto__":{"e":"tok\\\\u005fa"}}';
  const body = await (await runFetch(auth, async () => new Response(wire, { status: 400 }))).text();
  assert.equal(Object.prototype.e, undefined);
  assertMasked(body, [secret], { isJson: true, label: "__proto__ nested" });
  const parsed = JSON.parse(body);
  assert.equal(Object.prototype.hasOwnProperty.call(parsed, "__proto__"), true);
  assert.equal(parsed["__proto__"].e, "*".repeat("tok\\u005fa".length));

  const flat = await (await runFetch(auth, async () => new Response('{"__proto__":"tok\\\\u005fa"}', { status: 400 }))).text();
  assertMasked(flat, [secret], { isJson: true, label: "__proto__ flat" });
});

// 17. Deeply nested JSON does not overflow the call stack.
await check("deeply nested JSON masked iteratively", async () => {
  const depth = 2000;
  const secret = "tok_a";
  const auth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: secret }))], { credentials: () => ({ accessToken: secret }) });
  const arrWire = "[".repeat(depth) + '"tok\\\\u005fa"' + "]".repeat(depth);
  const arrBody = await (await runFetch(auth, async () => new Response(arrWire, { status: 400 }))).text();
  assertMasked(arrBody, [secret], { isJson: true, label: "deep array" });
  assert.equal(arrBody.startsWith("[".repeat(depth)), true);

  const objWire = '{"a":'.repeat(depth) + '"tok\\\\u005fa"' + "}".repeat(depth);
  const objBody = await (await runFetch(auth, async () => new Response(objWire, { status: 400 }))).text();
  assertMasked(objBody, [secret], { isJson: true, label: "deep object" });
});

// 18. Intermediate cached expired best and latest.best tokens are masked.
await check("intermediate best and latest.best tokens masked", async () => {
  // T0 -> T1 (cached in memory), then T1 expires and refreshes to T2 on first error.
  {
    let nowMs = 1_700_000_000_000;
    const t0 = { accessToken: "at-t0-stale", refreshToken: "rt-t0-stale", expiresAt: nowMs + 60_000 };
    const t1 = { accessToken: "at-t1-best", refreshToken: "rt-t1-best", expiresAt: nowMs + 600_000 };
    const t2 = { accessToken: "at-t2-used", refreshToken: "rt-t2-used", expiresAt: nowMs + 3_600_000 };
    const auth = createSubscriptionAuthorizer([
      makeSpec(async (c) => (c.accessToken === t0.accessToken ? t1 : t2)),
    ], { credentials: () => t0, now: () => nowMs, memory: createCredentialMemory() });
    assert.equal((await runFetch(auth, async () => new Response("ok", { status: 200 }))).status, 200);
    nowMs += 500_000;
    const secrets = [t0, t1, t2].flatMap((c) => [c.accessToken, c.refreshToken]);
    const body = await (await runFetch(auth, async () => new Response(secrets.join(" "), { status: 500 }))).text();
    assertMasked(body, secrets, { label: "best first error" });
  }
  // T0 -> T1 -> T2 (proactive) -> T3 (on 401 retry).
  {
    let nowMs = 1_700_000_000_000;
    const t0 = { accessToken: "at-r0-stale", refreshToken: "rt-r0-stale", expiresAt: nowMs + 60_000 };
    const t1 = { accessToken: "at-r1-best", refreshToken: "rt-r1-best", expiresAt: nowMs + 600_000 };
    const t2 = { accessToken: "at-r2-used", refreshToken: "rt-r2-used", expiresAt: nowMs + 3_600_000 };
    const t3 = { accessToken: "at-r3-next", refreshToken: "rt-r3-next", expiresAt: nowMs + 7_200_000 };
    const auth = createSubscriptionAuthorizer([
      makeSpec(async (c) => (c.accessToken === t0.accessToken ? t1 : c.accessToken === t1.accessToken ? t2 : t3)),
    ], { credentials: () => t0, now: () => nowMs, memory: createCredentialMemory() });
    assert.equal((await runFetch(auth, async () => new Response("ok", { status: 200 }))).status, 200);
    nowMs += 500_000;
    const secrets = [t0, t1, t2, t3].flatMap((c) => [c.accessToken, c.refreshToken]);
    let calls = 0;
    const body = await (await runFetch(auth, async () => {
      calls += 1;
      return calls === 1 ? new Response("expired", { status: 401 }) : new Response(secrets.join(" "), { status: 403 });
    })).text();
    assert.equal(calls, 2);
    assertMasked(body, secrets, { label: "best 401 retry" });
  }
  // latest.best on 401 retry: H0 rejected, host flips to H1 whose cached descendant D1 refreshes to D2.
  {
    let nowMs = 1_700_000_000_000;
    const h0 = { accessToken: "at-h0-first", refreshToken: "rt-h0-first", expiresAt: nowMs + 3_600_000 };
    const h1 = { accessToken: "at-h1-next-host", refreshToken: "rt-h1-next-host", expiresAt: nowMs + 60_000 };
    const d1 = { accessToken: "at-d1-latest-best", refreshToken: "rt-d1-latest-best", expiresAt: nowMs + 600_000 };
    const d2 = { accessToken: "at-d2-latest-used", refreshToken: "rt-d2-latest-used", expiresAt: nowMs + 3_600_000 };
    let active = h1;
    const auth = createSubscriptionAuthorizer([
      makeSpec(async (c) => (c.accessToken === h1.accessToken ? d1 : d2)),
    ], { credentials: () => active, now: () => nowMs, memory: createCredentialMemory() });
    // Seed memory with H1 -> D1.
    assert.equal((await runFetch(auth, async () => new Response("ok", { status: 200 }))).status, 200);
    nowMs += 500_000;
    active = h0;
    const secrets = [h0, h1, d1, d2].flatMap((c) => [c.accessToken, c.refreshToken]);
    let calls = 0;
    const body = await (await runFetch(auth, async () => {
      calls += 1;
      if (calls === 1) { active = h1; return new Response("expired", { status: 401 }); }
      return new Response(secrets.join(" "), { status: 500 });
    })).text();
    assert.equal(calls, 2);
    assertMasked(body, secrets, { label: "latest.best 401 retry" });
  }
});

// 19. Periodic long secrets run in linear time and mask completely.
await check("periodic 64KB body vs 8 distinct ~32KB secrets stays fast", async () => {
  let nowMs = 1_700_000_000_000;
  const mk = (n, exp) => ({ accessToken: "a".repeat(32768 + n), refreshToken: "a".repeat(32769 + n), expiresAt: exp });
  const t0 = mk(0, nowMs + 60_000);
  const t1 = mk(2, nowMs + 600_000);
  const t2 = mk(4, nowMs + 3_600_000);
  const t3 = mk(6, nowMs + 7_200_000);
  const auth = createSubscriptionAuthorizer([
    makeSpec(async (c) => (c.accessToken === t0.accessToken ? t1 : c.accessToken === t1.accessToken ? t2 : t3)),
  ], { credentials: () => t0, now: () => nowMs, memory: createCredentialMemory() });
  assert.equal((await runFetch(auth, async () => new Response("ok", { status: 200 }))).status, 200);
  nowMs += 500_000;
  const payload = "a".repeat(65536);
  let calls = 0;
  const start = performance.now();
  const res = await runFetch(auth, async () => {
    calls += 1;
    return calls === 1 ? new Response("expired", { status: 401 }) : new Response(payload, { status: 500 });
  });
  const body = await res.text();
  const elapsedMs = performance.now() - start;
  assert.equal(calls, 2);
  assert.equal(body, "*".repeat(65536));
  assert.ok(elapsedMs < 500, `periodic masking too slow: ${elapsedMs.toFixed(1)} ms`);

  // Many tiny JSON strings vs 8 long secrets also stays fast.
  const tinyJson = "[" + Array(15000).fill('"a"').join(",") + "]";
  const tinyStart = performance.now();
  const tinyBody = await (await runFetch(auth, async () => new Response(tinyJson, { status: 500 }))).text();
  const tinyMs = performance.now() - tinyStart;
  assert.equal(tinyBody, tinyJson);
  assert.ok(tinyMs < 500, `tiny JSON masking too slow: ${tinyMs.toFixed(1)} ms`);
  if (process.env.PRINT_TIMING === "1") console.log(`periodic=${elapsedMs.toFixed(1)}ms tinyJson=${tinyMs.toFixed(1)}ms`);
});

// 20. Unquoted JSON primitives matching a secret are masked; others keep their original JSON types.
await check("matching JSON primitives masked while non-matching keep types", async () => {
  const cases = [
    ["12345", '{"n":12345}', '{"n":"*****"}'],
    ["987654321012345", '{"key":987654321012345}', '{"key":"***************"}'],
    ["12345.67", '{"n":12345.67}', '{"n":"********"}'],
    ["true", '{"b":true}', '{"b":"****"}'],
    ["null", '{"x":null}', '{"x":"****"}'],
    ["123", '{"n":12345}', '{"n":"***45"}'],
    ["12345", "[12345,true,null]", '["*****",true,null]'],
  ];
  for (const [secret, wire, expected] of cases) {
    const auth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: secret }))], { credentials: () => ({ accessToken: secret }) });
    const body = await (await runFetch(auth, async () => new Response(wire, { status: 400 }))).text();
    assert.equal(body, expected, `primitive secret=${secret} wire=${wire}`);
    assert.doesNotThrow(() => JSON.parse(body));
  }
  const auth = createSubscriptionAuthorizer([makeSpec(async () => ({ accessToken: "tok_opaque_999" }))], { credentials: () => ({ accessToken: "tok_opaque_999" }) });
  const untouched = '{"status":401,"ok":false,"x":null}';
  const out = await (await runFetch(auth, async () => new Response(untouched, { status: 401 }))).text();
  assert.equal(out, untouched);
  const parsed = JSON.parse(out);
  assert.strictEqual(parsed.status, 401);
  assert.strictEqual(parsed.ok, false);
  assert.strictEqual(parsed.x, null);
});

if (failures.length > 0) {
  console.error(`${failures.length} check(s) failed:`);
  for (const { name, error } of failures) console.error(`  FAIL ${name}: ${error.message}`);
  process.exit(1);
}
console.log("subscription redaction tests passed");
