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
  if (isJson) {
    assert.doesNotThrow(() => JSON.parse(text), `${label}: JSON must stay parseable: ${text}`);
  }
  const decoded = decodePrintableUnicode(text, isJson);
  for (const secret of secrets) {
    assert.equal(text.includes(secret), false, `${label}: raw secret survived (${secret})`);
    assert.equal(decoded.includes(secret), false, `${label}: escaped secret survived (${secret})`);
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
  assert.equal(JSON.parse(json).e, "*".repeat("tok\\\\u005fabc\\\\u005f1\\\\u005fdef".length));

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
  assert.equal(await (await runFetch(auth, async () => new Response(jsonMixed, { status: 400 }))).text(), '{"msg":"keep \\\\u0041 hide ******************"}');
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
  assert.equal(jsonOut, '{"e":"😀 *****************"}');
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

// 13. Fixed-seed fuzz test: 500 iterations of random tokens, escapes, and rotations.
await check("seeded fuzz (500 iterations)", async () => {
  let seed = 0x5eed1234;
  const nextRand = () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed;
  };
  const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-+/=:~";
  const randToken = () => {
    const len = 10 + (nextRand() % 19);
    let out = "";
    for (let i = 0; i < len; i += 1) out += alphabet[nextRand() % alphabet.length];
    return out;
  };
  const escapeSome = (token, slashes) => {
    const prefix = "\\".repeat(slashes) + "u00";
    let out = "";
    for (const ch of token) {
      if ((nextRand() & 3) === 0) {
        const hex = ch.charCodeAt(0).toString(16).padStart(2, "0");
        out += prefix + ((nextRand() & 1) === 0 ? hex : hex.toUpperCase());
      } else {
        out += ch;
      }
    }
    return out;
  };
  const nowMs = 1_700_000_000_000;
  for (let i = 0; i < 500; i += 1) {
    const mode = i % 3;
    const t1 = randToken();
    const overlap = (nextRand() & 3) === 0;
    const r1 = overlap ? t1.slice(4) + randToken().slice(0, 8) : randToken();
    const t2 = (nextRand() & 3) === 0 ? t1.slice(3) + randToken().slice(0, 8) : randToken();
    const r2 = randToken();
    const prior = { accessToken: t1, refreshToken: r1, expiresAt: mode === 2 ? nowMs + 60_000 : nowMs + 3_600_000 };
    const next = { accessToken: t2, refreshToken: r2, expiresAt: nowMs + 3_600_000 };
    const auth = createSubscriptionAuthorizer([makeSpec(async () => next)], {
      credentials: () => prior,
      now: () => nowMs,
    });
    const activeSecrets = mode === 0 ? [t1, r1] : [t1, r1, t2, r2];
    const picked = overlap ? t1 + r1.slice(t1.length - 4) : activeSecrets[nextRand() % activeSecrets.length];
    const second = activeSecrets[nextRand() % activeSecrets.length];
    const isJson = (nextRand() & 1) === 0;
    const slashes = isJson ? ((nextRand() & 1) === 0 ? 2 : 1) : 1;
    const lead = (nextRand() & 1) === 0 ? "😀 " : "";
    const status = [302, 400, 403, 429, 500][nextRand() % 5];
    const noise = isJson ? "\\\\u0041 \\\\u001f \\\\u007f \\\\u00zz \\\\u00" : "\\u0041 \\u001f \\u007f \\u00zz \\u00";
    const wire = isJson
      ? `{"e":"${lead}${escapeSome(picked, slashes)} ${noise} ${escapeSome(second, slashes)}"}`
      : `${lead}${escapeSome(picked, 1)} ${noise} ${escapeSome(second, 1)}`;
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

if (failures.length > 0) {
  console.error(`${failures.length} check(s) failed:`);
  for (const { name, error } of failures) console.error(`  FAIL ${name}: ${error.message}`);
  process.exit(1);
}
console.log("subscription redaction tests passed");
