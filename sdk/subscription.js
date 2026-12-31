// Subscription credentials for libfx agents: Codex on a ChatGPT plan, Grok on
// a Grok plan. The engine sends these providers' requests without credentials;
// this module adds them at the fetch edge, from the host's `credentials`
// callback, refreshing near expiry and once after a rejection. Credentials
// never enter the engine or a session's saved records, and are masked in the
// body of a failed response.
//
// A provider spec supplies what differs: which requests it authorizes, how its
// credentials are checked and refreshed, and which headers carry them.
//
// TLA+ model: `tests/tla/sdk/ProviderAuth.tla`.

import { redirectStatus } from "./oauth.js";

const refreshSkewMs = 5 * 60 * 1000;
const maxRememberedCredentials = 256;
const maxTokenBytes = 64 * 1024;
const maxErrorBodyBytes = 64 * 1024;
const encoder = new TextEncoder();

/** A non-empty, bounded credential field, or undefined when optional and absent. */
export function tokenString(value, name, required, label) {
  if (value === undefined && !required) return undefined;
  if (typeof value !== "string" || value.length === 0) {
    throw new TypeError(`${label} credentials ${name} must be a non-empty string`);
  }
  if (encoder.encode(value).length > maxTokenBytes) {
    throw new RangeError(`${label} credentials ${name} exceeds ${maxTokenBytes} bytes`);
  }
  return value;
}

/** The claims of a JWT, or null when it is not one. Does not verify it. */
export function jwtClaims(token) {
  const part = typeof token === "string" ? token.split(".")[1] : undefined;
  if (!part) return null;
  try {
    const base64 = part.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(part.length / 4) * 4, "=");
    const binary = atob(base64);
    const bytes = Uint8Array.from(binary, (char) => char.charCodeAt(0));
    const claims = JSON.parse(new TextDecoder().decode(bytes));
    return claims && typeof claims === "object" ? claims : null;
  } catch {
    return null;
  }
}

/**
 * Validates credentials from the host. `accountId` and `expiresAt` default to
 * the access token's claims, `accountClaim(claims)` picking the account.
 * Returns a new object.
 */
export function normalizeCredentials(value, { label, accountClaim }) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new TypeError("credentials() must return { accessToken, refreshToken?, accountId?, expiresAt? }");
  }
  const accessToken = tokenString(value.accessToken, "accessToken", true, label);
  const refreshToken = tokenString(value.refreshToken, "refreshToken", false, label);
  const claims = jwtClaims(accessToken);
  const accountId = value.accountId === undefined ? accountClaim(claims) : tokenString(value.accountId, "accountId", true, label);
  if (typeof accountId !== "string" || accountId.length === 0) {
    throw new TypeError(`${label} credentials need an accountId; it was not in the access token`);
  }
  let expiresAt = value.expiresAt;
  if (expiresAt === undefined && Number.isFinite(claims?.exp)) expiresAt = claims.exp * 1000;
  if (expiresAt !== undefined && !Number.isFinite(expiresAt)) {
    throw new TypeError(`${label} credentials expiresAt must be milliseconds since the epoch`);
  }
  return { accessToken, ...(refreshToken === undefined ? {} : { refreshToken }), accountId, ...(expiresAt === undefined ? {} : { expiresAt }) };
}

/**
 * A refused response whose body cannot repeat the credentials its request
 * carried. Some servers quote the bearer token back in an error, and the
 * engine shows and saves error details, so this edge, the only code that knows
 * the token, masks it the way fx masks error details from its own providers.
 * JSON is normalized first, so an escaped copy cannot survive.
 */
async function withoutCredentials(response, ...credentialList) {
  // The engine takes every status but 200 as a refusal and shows its body,
  // a redirect too (`opened.status != .ok` in `src/gateway/host_*.zig`). A
  // response with no body, such as a 204, has nothing to mask; a host's own
  // Response-like object can leave that body undefined.
  if (response.status === 200 || response.body == null) return response;
  const raw = await boundedText(response, maxErrorBodyBytes);
  let body = raw ?? "Provider error details exceeded the local limit";
  const json = raw !== null && /^\s*[[{"]/.test(raw), forms = new Set();
  let minLen = Infinity;
  for (const s of credentialList
    .flatMap((c) => [c?.accessToken, c?.refreshToken])
    .filter(Boolean)
    .flatMap((v) => [v, v.trim()])
    .filter(Boolean)) {
    forms.add(s);
    minLen = Math.min(minLen, s.length);
    if (!json) forms.add(JSON.stringify(s).slice(1, -1));
  }
  const patterns = [...forms].map((f) => {
    const pi = new Int32Array(f.length);
    for (let i = 1, k = 0; i < f.length; i++) {
      while (k > 0 && f.charCodeAt(i) !== f.charCodeAt(k)) k = pi[k - 1];
      if (f.charCodeAt(i) === f.charCodeAt(k)) pi[i] = ++k;
    }
    return [f, pi];
  });
  const mask = (text) => {
    if (text.length < minLen) return text;
    const masked = new Uint8Array(text.length), pos = [];
    const view = text.includes("\\u00") ? text.replace(/\\u00([2-6][0-9a-fA-F]|7[0-9a-eA-E])|[\s\S]/g, (m, h, i) => (pos.push(i), h ? String.fromCharCode(parseInt(h, 16)) : m)) : null;
    const views = view !== null ? (pos.push(text.length), [[text], [view, pos]]) : [[text]];
    for (const [str, map] of views)
      for (const [f, pi] of patterns)
        for (let i = 0, k = 0, end = 0; f.length <= str.length && i < str.length; i++) {
          while (k > 0 && str.charCodeAt(i) !== f.charCodeAt(k)) k = pi[k - 1];
          if (str.charCodeAt(i) !== f.charCodeAt(k) || ++k !== f.length) continue;
          const from = map ? map[i - f.length + 1] : i - f.length + 1, to = map ? map[i + 1] : i + 1;
          masked.fill(1, Math.max(from, end), to);
          end = Math.max(end, to);
          k = pi[k - 1];
        }
    return masked.includes(1) ? text.split("").map((ch, i) => (masked[i] ? "*" : ch)).join("") : text;
  };
  if (json) {
    try {
      const out = [JSON.parse(raw)];
      for (const stack = [[out, out]]; stack.length; ) {
        const [src, dst] = stack.pop(), arr = Array.isArray(src);
        for (const k of arr ? src.keys() : Object.keys(src)) {
          const v = src[k], dk = arr ? k : mask(k);
          if (v && typeof v === "object") stack.push([v, (dst[dk] = Array.isArray(v) ? v : Object.create(null))]);
          else {
            const s = typeof v === "string" ? v : String(v), m = mask(s);
            dst[dk] = m === s ? v : m;
          }
        }
      }
      body = JSON.stringify(out[0]);
    } catch {
      body = "Provider error details could not be decoded";
    }
  } else if (raw !== null) body = mask(raw);
  const headers = new Headers(response.headers);
  headers.delete("content-length");
  headers.delete("content-encoding");
  return new Response(body, { status: response.status, statusText: response.statusText, headers });
}

/** The body as text, or null once it exceeds `limit` bytes. */
async function boundedText(response, limit) {
  if (!response.body) return "";
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  let size = 0;
  let text = "";
  for (;;) {
    const { done, value } = await reader.read();
    if (done) return text + decoder.decode();
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel().catch(() => {});
      return null;
    }
    text += decoder.decode(value, { stream: true });
  }
}

/** True when the credentials can and should be refreshed before use. */
export function needsRefresh(credentials, nowMs) {
  return credentials.refreshToken !== undefined &&
    credentials.expiresAt !== undefined &&
    credentials.expiresAt - refreshSkewMs <= nowMs;
}

/** The engine option that carries an agent's `createCredentialMemory()`. */
export const credentialMemory = Symbol.for("libfx.credentialMemory");

/**
 * Refresh state for `createSubscriptionAuthorizer()`. An agent gives the same
 * memory to every session's engine, so its sessions refresh an account once.
 */
export function createCredentialMemory() {
  return { descendants: new Map(), refreshing: new Map(), saved: new WeakMap() };
}

/**
 * The fetch edge for subscription requests. `credentials({ provider, sessionId })`
 * supplies credentials; `onCredentials(next, { provider, sessionId })` receives
 * refreshed ones once for each session that uses them, so the host can save them.
 * `refreshLock({ provider, sessionId }, refresh)` runs `refresh` while the host
 * holds a lock on the account, for a host with several servers.
 *
 * Each spec: `{ provider, matches(endpoint), sessionId(headers), normalize(value),
 * refresh(credentials, { fetch, signal }), authorize(headers, endpoint, credentials) }`.
 */
export function createSubscriptionAuthorizer(specs, { credentials, onCredentials, refreshLock, fetch, now = Date.now, memory = createCredentialMemory() }) {
  if (typeof credentials !== "function") throw new TypeError("a subscription provider needs a credentials() function");
  if (onCredentials !== undefined && typeof onCredentials !== "function") {
    throw new TypeError("onCredentials must be a function");
  }
  if (refreshLock !== undefined && typeof refreshLock !== "function") {
    throw new TypeError("refreshLock must be a function");
  }
  // Each (accessToken, refreshToken) pair the host supplied maps to the newest
  // credentials refreshed from it, so a host that has not saved a rotation yet
  // never spends the old refresh token twice. Engines that share `memory` share this.
  const { descendants, refreshing, saved } = memory;
  const keyOf = (spec, token) => `${spec.provider}\u0000${token}`;
  const descendantKey = (spec, value) => keyOf(spec, `${value.accessToken}\u0000${value.refreshToken ?? ""}`);

  const remember = (spec, supplied, next) => {
    const key = descendantKey(spec, supplied);
    if (key === descendantKey(spec, next)) return;
    descendants.delete(key);
    descendants.set(key, next);
    if (descendants.size > maxRememberedCredentials) descendants.delete(descendants.keys().next().value);
  };

  const follow = (spec, start) => {
    let best = start;
    let key = descendantKey(spec, best);
    const seen = new Set([key]);
    for (let next; (next = descendants.get(key)) && !seen.has((key = descendantKey(spec, next))); best = next) seen.add(key);
    return best;
  };

  // A host that keeps credentials per session must also save a rotation that
  // another session's request made.
  const savedBy = (next) => {
    let sessions = saved.get(next);
    if (!sessions) saved.set(next, (sessions = new Map()));
    return sessions;
  };
  const save = async (spec, next, sessionId) => {
    if (!onCredentials) return;
    const sessions = savedBy(next);
    const existing = sessions.get(sessionId);
    if (existing || (sessionId === undefined && sessions.size > 0)) return existing ?? Promise.any(sessions.values()).catch(() => save(spec, next, sessionId));
    const pending = (async () => onCredentials(next, { provider: spec.provider, sessionId }))();
    pending.catch(() => sessions.delete(sessionId));
    sessions.set(sessionId, pending);
    return pending;
  };

  const redeem = async (spec, supplied, current, sessionId, signal) => {
    if (refreshLock) {
      // Another server may have refreshed and saved them while this one waited.
      const rawLatest = spec.normalize(await credentials({ provider: spec.provider, sessionId }));
      const latest = follow(spec, rawLatest);
      if (latest.accessToken !== current.accessToken && latest.accessToken !== supplied.accessToken && !needsRefresh(latest, now())) {
        remember(spec, supplied, latest);
        remember(spec, current, latest);
        if (latest === rawLatest) savedBy(latest).set(sessionId, Promise.resolve());
        return latest;
      }
      if (latest.accessToken === current.accessToken && latest.refreshToken !== undefined && latest.refreshToken !== current.refreshToken && latest.refreshToken !== supplied.refreshToken) {
        remember(spec, current, latest);
        current = latest;
      }
    }
    const onRotated = async (refreshToken) => {
      const kept = { ...current, refreshToken };
      remember(spec, supplied, kept);
      remember(spec, current, kept);
      await save(spec, kept, sessionId);
    };
    const next = await spec.refresh(current, { fetch, signal, onRotated });
    remember(spec, supplied, next);
    remember(spec, current, next);
    await save(spec, next, sessionId);
    return next;
  };

  // With `refreshLock`, the host holds a lock on the account while the refresh
  // runs, so its servers refresh one at a time.
  const locked = async (spec, supplied, current, sessionId, signal) => {
    let next;
    await refreshLock({ provider: spec.provider, sessionId }, async () => {
      next = await redeem(spec, supplied, current, sessionId, signal);
    });
    if (next === undefined) throw new Error("refreshLock must run and await the refresh it is given");
    return next;
  };

  const abortReason = (signal) => signal.reason ?? new DOMException("Aborted", "AbortError");
  const raceSignal = (entry, signal) => new Promise((resolve, reject) => {
    entry.waiters += 1;
    let active = true;
    const done = (fn, value, aborted) => {
      if (!active) return;
      active = false;
      signal?.removeEventListener("abort", onAbort);
      fn(value);
      if (--entry.waiters === 0 && aborted) entry.controller.abort(value);
    };
    const onAbort = () => done(reject, abortReason(signal), true);
    signal?.addEventListener("abort", onAbort, { once: true });
    entry.task.then((value) => done(resolve, value), (error) => done(reject, error));
  });

  const refresh = async (spec, supplied, current, sessionId, signal) => {
    if (signal?.aborted) throw abortReason(signal);
    const key = keyOf(spec, current.refreshToken);
    let entry = refreshing.get(key);
    if (!entry || entry.controller.signal.aborted) {
      const created = { controller: new AbortController(), waiters: 0 };
      created.task = (refreshLock ? locked : redeem)(spec, supplied, current, sessionId, created.controller.signal)
        .finally(() => refreshing.get(key) === created && refreshing.delete(key));
      created.task.catch(() => {});
      refreshing.set(key, (entry = created));
    }
    const next = await raceSignal(entry, signal);
    await save(spec, next, sessionId);
    return next;
  };

  const current = async (spec, sessionId, signal) => {
    const supplied = spec.normalize(await credentials({ provider: spec.provider, sessionId }));
    const best = follow(spec, supplied);
    const used = needsRefresh(best, now()) ? await refresh(spec, supplied, best, sessionId, signal) : best;
    if (used !== supplied) await save(spec, used, sessionId);
    return { supplied, best, used };
  };

  // A request with credentials never follows a redirect: Fetch would send a
  // provider's own key header, such as x-goog-api-key, on to another origin.
  // The engine takes the redirect as a refusal instead. A browser gives an
  // opaque redirect, status 0, which the engine takes as a failed request.
  const withCredentials = (spec, endpoint, init, used) => {
    const headers = new Headers(init.headers);
    spec.authorize(headers, endpoint, used);
    return { ...init, headers, redirect: "manual" };
  };

  return {
    /** The spec that authorizes requests to `endpoint` (origin and path), if any. */
    specFor: (endpoint) => specs.find((spec) => spec.matches(endpoint)),
    /** Sends one request with credentials, refreshing once after a 401. */
    async fetch(spec, endpoint, hostFetch, input, init = {}) {
      const sessionId = spec.sessionId(new Headers(init.headers)) || undefined;
      const { supplied, best, used } = await current(spec, sessionId, init.signal);
      const response = await hostFetch(input, withCredentials(spec, endpoint, init, used));
      // An answer the host's fetch reached by a redirect is not the
      // provider's, so it goes back as it is, for the engine to fail. It never
      // spends a refresh token or sends new credentials through that fetch.
      if (redirectStatus(response) === 0) return response;
      if (response.status !== 401 || used.refreshToken === undefined) return withoutCredentials(response, used, best, supplied);
      await response.body?.cancel().catch(() => {});
      // Another request may have replaced these credentials while this one was
      // out. Only a rejection of the newest ones spends a refresh token.
      const latest = await current(spec, sessionId, init.signal);
      const next = latest.used.accessToken !== used.accessToken
        ? latest.used
        : await refresh(spec, latest.supplied, latest.used.refreshToken === undefined ? used : latest.used, sessionId, init.signal);
      const resent = await hostFetch(input, withCredentials(spec, endpoint, init, next));
      if (redirectStatus(resent) === 0) return resent;
      return withoutCredentials(resent, next, used, best, supplied, latest.used, latest.best, latest.supplied);
    },
  };
}
