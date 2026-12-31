#!/usr/bin/env node
import { readFile } from "node:fs/promises";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { createFxTerminal, supportsJspi } from "../node.js";
import { redirectingIssuer } from "./redirecting-issuer.mjs";

const scriptDir = fileURLToPath(new URL(".", import.meta.url));
const defaultWasm = resolve(scriptDir, "../../zig-out/bin/fx-term.wasm");
const wasmPath = resolve(process.argv[2] || defaultWasm);

if (!supportsJspi()) {
  console.error("Node JSPI is disabled. Run with: node --experimental-wasm-jspi sdk/tests/test-term-login.mjs");
  process.exit(2);
}

const wasm = await readFile(wasmPath);
const encoder = new TextEncoder();
const issuer = "https://vercel.com";
const verificationUrl = "https://vercel.com/oauth/device";
const verificationUrlComplete = `${verificationUrl}?user_code=TEST-CODE`;
const accessToken = "term-login-access-token-sentinel";
const refreshToken = "term-login-refresh-token-sentinel";
const placeholder = "term-login-placeholder";
const teamId = "team_sdk_e2e";
const gatewayRequests = [];
const openedUrls = [];
let tokenPolls = 0;

const json = (body, status = 200) => new Response(JSON.stringify(body), {
  status,
  headers: { "content-type": "application/json" },
});

function sseResponse(label) {
  return new Response(new ReadableStream({
    start(controller) {
      controller.enqueue(encoder.encode(`data: {"type":"text-delta","id":"answer","delta":"${label}"}\n\n`));
      controller.enqueue(encoder.encode('data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"},"usage":{"inputTokens":{"total":1},"outputTokens":{"total":1}}}\n\n'));
      controller.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller.close();
    },
  }), { status: 200, headers: { "content-type": "text/event-stream" } });
}

const stubFetch = async (input, init = {}) => {
  const url = new URL(String(input));
  const method = init.method || "GET";
  const headers = new Headers(init.headers);

  if (url.href === `${issuer}/.well-known/openid-configuration`) {
    return json({
      issuer,
      device_authorization_endpoint: "https://api.vercel.com/login/oauth/device-authorization",
      token_endpoint: "https://api.vercel.com/login/oauth/token",
      revocation_endpoint: "https://api.vercel.com/login/oauth/revoke",
    });
  }
  if (url.href === "https://api.vercel.com/login/oauth/device-authorization") {
    if (method !== "POST" || headers.get("content-type") !== "application/x-www-form-urlencoded") {
      throw new Error("device authorization request contract mismatch");
    }
    return json({
      device_code: "stub-device-code",
      user_code: "TEST-CODE",
      verification_uri: verificationUrl,
      verification_uri_complete: verificationUrlComplete,
      expires_in: 60,
      interval: 1,
    });
  }
  if (url.href === "https://api.vercel.com/login/oauth/token") {
    tokenPolls += 1;
    if (tokenPolls <= 2) return json({ error: "authorization_pending" }, 400);
    return json({
      access_token: accessToken,
      refresh_token: refreshToken,
      expires_in: 3600,
      scope: "openid offline_access",
      token_type: "Bearer",
    });
  }
  if (url.href === "https://api.vercel.com/v2/teams") {
    if (headers.get("authorization") !== `Bearer ${accessToken}`) {
      throw new Error("teams request did not use the granted credential");
    }
    return json({ teams: [{ id: teamId, slug: "example-team", name: "Example Team" }] });
  }
  if (url.href === "https://api.vercel.com/login/oauth/revoke") return json({});
  if (`${url.origin}${url.pathname}` === "https://ai-gateway.vercel.sh/coding-agent/v1/models") {
    // Like AI Gateway, the catalog reads an fx login's team only from the
    // teamId query value; the x-vercel-ai-gateway-team header is not enough.
    if (headers.get("authorization") === `Bearer ${accessToken}` && url.searchParams.get("teamId") !== teamId) {
      return json({ error: { message: "Authentication failed.", type: "authentication_error" } }, 401);
    }
    return json({
      object: "list",
      data: [{ id: "stub/login-model", type: "language", released: 1, tags: ["tool-use"] }],
    });
  }
  if (url.href === "https://ai-gateway.vercel.sh/v4/ai/language-model") {
    gatewayRequests.push({ authorization: headers.get("authorization") });
    return sseResponse(`LOGIN_GATEWAY_OK_${gatewayRequests.length}`);
  }
  throw new Error(`unexpected stub request: ${method} ${url.origin}${url.pathname}`);
};

let storedRecord = null;
let nextRevision = 1;
const storeFacts = { loads: 0, commits: [], removes: [] };
const oauthSessionStore = {
  load() {
    storeFacts.loads += 1;
    return storedRecord ? { bytes: storedRecord.bytes.slice(), revision: storedRecord.revision } : null;
  },
  commit(bytes, expectedRevision) {
    const currentRevision = storedRecord?.revision;
    if (currentRevision !== expectedRevision) {
      const error = new Error("OAuth session revision conflict");
      error.code = "FX_OAUTH_SESSION_REVISION_CONFLICT";
      throw error;
    }
    if (!(bytes instanceof Uint8Array)) throw new TypeError("OAuth session commit must receive opaque bytes");
    const revision = String(nextRevision++);
    storedRecord = { bytes: bytes.slice(), revision };
    storeFacts.commits.push({ expectedRevision, revision, opaque: true });
    return { revision };
  },
  remove(expectedRevision) {
    storeFacts.removes.push({ expectedRevision });
    if (!storedRecord) return "missing";
    if (storedRecord.revision !== expectedRevision) {
      const error = new Error("OAuth session revision conflict");
      error.code = "FX_OAUTH_SESSION_REVISION_CONFLICT";
      throw error;
    }
    storedRecord = null;
    return true;
  },
};

function createTerminalCapture() {
  const transcriptDecoder = new TextDecoder();
  const traceDecoder = new TextDecoder();
  let transcript = "";
  let trace = "";
  const events = [];
  return {
    terminal: {
      cols: 90,
      rows: 28,
      write(value) {
        const chunk = value instanceof Uint8Array ? value : encoder.encode(value);
        transcript += transcriptDecoder.decode(chunk, { stream: true });
      },
      async drain() {},
      onData() { return () => {}; },
      onResize() { return () => {}; },
    },
    stderr(value) {
      const chunk = value instanceof Uint8Array ? value : encoder.encode(value);
      trace += traceDecoder.decode(chunk, { stream: true });
    },
    event(event) { events.push(event); },
    transcript() { return transcript; },
    trace() { return trace; },
    events,
  };
}

async function waitFor(predicate, label, diagnostics = () => "") {
  const deadline = performance.now() + 15000;
  while (!predicate()) {
    if (performance.now() >= deadline) throw new Error(`timed out waiting for ${label}: ${diagnostics()}`);
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

async function start(env = {}, fetch = stubFetch) {
  const capture = createTerminalCapture();
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm,
    terminal: capture.terminal,
    env: { FX_THEME: "dark", FX_TRACE_STDERR: "1", FX_TRACE_SCOPES: "auth", ...env },
    fetch,
    openUrl(url) { openedUrls.push(url); return true; },
    oauthSessionStore,
    onEvent: capture.event,
    stderr: capture.stderr,
  });
  await waitFor(
    () => capture.transcript().includes("Run /help for commands"),
    "fx-term startup",
    () => JSON.stringify(capture.transcript().slice(-1000)),
  );
  return { capture, runtime };
}

async function exit(runtime, label) {
  runtime.write("/exit\r");
  const code = await Promise.race([
    runtime.exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`timed out waiting for ${label} exit`)), 5000)),
  ]);
  if (code !== 0) throw new Error(`${label} exited with code ${code}`);
}

function assertNoSecretLeaks(capture, label) {
  const exposed = `${capture.transcript()}\n${capture.trace()}\n${JSON.stringify(capture.events)}`;
  for (const secret of [accessToken, refreshToken]) {
    if (exposed.includes(secret)) throw new Error(`${label} exposed OAuth secret material`);
  }
}

const first = await start({ AI_GATEWAY_API_KEY: placeholder });
first.runtime.write("/login\r");
await waitFor(
  () => openedUrls.length === 1 && first.capture.transcript().includes("TEST-CODE"),
  "verification URL and code presentation",
  () => JSON.stringify(first.capture.transcript().slice(-1500)),
);
if (openedUrls[0] !== verificationUrlComplete) throw new Error("openUrl did not receive the complete verification URL");
if (!first.capture.transcript().includes(verificationUrl)) throw new Error("terminal did not show the verification URL");
await waitFor(
  () => first.capture.transcript().includes("Signed in to Vercel."),
  "cooperative OAuth completion",
  () => `polls=${tokenPolls}, output=${JSON.stringify(first.capture.transcript().slice(-1500))}`,
);
await waitFor(
  () => first.capture.transcript().includes("Vercel team · Search:"),
  "team selection",
  () => JSON.stringify(first.capture.transcript().slice(-1500)),
);
first.runtime.write("\r");
await waitFor(
  () => first.capture.transcript().includes("Changed Vercel team to Example Team") ||
    first.capture.transcript().includes("The Vercel team changed and a valid model was selected for this run"),
  "validated team activation",
  () => JSON.stringify(first.capture.transcript().slice(-1500)),
);
if (tokenPolls !== 3) throw new Error(`expected three token polls, received ${tokenPolls}`);
if (storeFacts.commits.length !== 2 || storeFacts.commits[0].expectedRevision !== undefined) {
  throw new Error("initial OAuth commit did not honor the empty revision contract");
}
if (storeFacts.commits[1].expectedRevision !== storeFacts.commits[0].revision) {
  throw new Error("team selection did not update the current OAuth revision");
}
if (!storedRecord || !storeFacts.commits.every((commit) => commit.opaque)) {
  throw new Error("OAuth session was not committed as opaque records");
}

first.runtime.write("first authenticated prompt\r");
await waitFor(
  () => gatewayRequests.length === 1,
  "first authenticated gateway response",
  () => JSON.stringify(first.capture.transcript().slice(-1500)),
);
await new Promise((resolve) => setTimeout(resolve, 200));
if (gatewayRequests[0]?.authorization !== `Bearer ${accessToken}`) {
  throw new Error("gateway did not receive the logged-in bearer credential");
}
if (gatewayRequests[0].authorization === `Bearer ${placeholder}`) {
  throw new Error("gateway received the placeholder after login");
}
assertNoSecretLeaks(first.capture, "first terminal");
await exit(first.runtime, "first terminal");

const pollsBeforeRestore = tokenPolls;
const second = await start();
if (tokenPolls !== pollsBeforeRestore) throw new Error("restored boot unexpectedly restarted OAuth login");
if (openedUrls.length !== 1) throw new Error("restored boot unexpectedly raised a verification URL");
second.runtime.write("restored authenticated prompt\r");
await waitFor(
  () => gatewayRequests.length === 2,
  "restored authenticated gateway response",
  () => JSON.stringify(second.capture.transcript().slice(-1500)),
);
await new Promise((resolve) => setTimeout(resolve, 200));
if (gatewayRequests[1]?.authorization !== `Bearer ${accessToken}`) {
  throw new Error("restored terminal did not use the stored logged-in credential");
}

second.runtime.write("/logout\r");
await waitFor(
  () => second.capture.transcript().includes("Signed out of fx."),
  "OAuth logout",
  () => JSON.stringify(second.capture.transcript().slice(-1500)),
);
if (storedRecord !== null || storeFacts.removes.length !== 1) throw new Error("logout did not remove the OAuth record");
if (storeFacts.removes[0].expectedRevision !== storeFacts.commits[1].revision) {
  throw new Error("logout did not remove the expected OAuth revision");
}
assertNoSecretLeaks(second.capture, "restored terminal");
await exit(second.runtime, "second terminal");

// A device code poll carries the device code, and a model request the API
// key and the prompt, in a body a 307 keeps. Neither follows a redirect: the
// redirect's target hears nothing, and each request fails. A host fetch that
// drops `redirect: "manual"` follows it, and fx refuses the target's answer.
const redirectedToken = "term-login-redirected-token-sentinel";
const loginStream = "https://ai-gateway.vercel.sh/v4/ai/language-model";
const redirectProblems = [];
async function redirectedTerminal(label, redirectedUrl, send, act, redirectBody) {
  const issuer = await redirectingIssuer({ access_token: redirectedToken, refresh_token: redirectedToken, expires_in: 3600, token_type: "Bearer" }, "application/json", 200, { redirectBody });
  const redirecting = (input, init = {}) => String(input) === redirectedUrl ? issuer[send](input, init) : stubFetch(input, init);
  try {
    const terminal = await start({ AI_GATEWAY_API_KEY: placeholder }, redirecting);
    await act(terminal, issuer);
    if (terminal.capture.transcript().includes("term-login-redirected")) redirectProblems.push(`${label}: the target's answer reached the terminal`);
    assertNoSecretLeaks(terminal.capture, label);
    await exit(terminal.runtime, label);
  } catch (error) {
    // Report every case at the end, so one stuck terminal hides no other.
    redirectProblems.push(`${label}: ${String(error?.message).split("\n")[0].slice(0, 160)}`);
  } finally {
    await issuer.close();
  }
}

const signIn = async ({ capture, runtime }, issuer, label, follows) => {
  runtime.write("/login\r");
  await waitFor(
    () => capture.transcript().includes("Vercel sign-in failed") || capture.transcript().includes("Signed in to Vercel."),
    `the ${label} to end`,
    () => `reached=${issuer.reached.length}, output=${JSON.stringify(capture.transcript().slice(-1500))}`,
  );
  if (capture.transcript().includes("Signed in to Vercel.")) redirectProblems.push(`${label}: signed the terminal in`);
  if (!follows && issuer.reached.length !== 0) redirectProblems.push(`${label}: the device code reached the redirect's target`);
  // The 307 says authorization_pending, which fx must not read as the
  // issuer's answer: the first poll ends the sign-in.
  if (issuer.redirected.length !== 1) redirectProblems.push(`${label}: fx sent the device code ${issuer.redirected.length} times, not once`);
};

const prompt = async ({ capture, runtime }, issuer, label, follows) => {
  runtime.write("redirected prompt\r");
  await waitFor(
    () => (!follows && issuer.reached.length > 0) || /press esc|Request failed:/.test(capture.transcript()),
    `the ${label} to end`,
    () => `reached=${issuer.reached.length}, output=${JSON.stringify(capture.transcript().slice(-1500))}`,
  );
  if (!follows && issuer.reached.length !== 0) redirectProblems.push(`${label}: the prompt reached the redirect's target`);
  // fx refuses a 307 as the provider's answer, and fails a request whose
  // redirect the host's fetch followed.
  const failure = follows ? "Request failed: host stream failed" : "The provider rejected this request";
  if (!capture.transcript().includes(failure)) redirectProblems.push(`${label}: the terminal did not show "${failure}"`);
  if (!capture.transcript().includes("press esc")) return;
  // Ctrl+C ends the refused turn and Esc clears its notice, so /exit reaches
  // the composer. Esc is sent as its CSI u key, which needs no wait to tell
  // it from the start of an escape sequence.
  for (const key of ["\x03", "\x1b[27u"]) {
    const shown = capture.transcript().length;
    runtime.write(key);
    await waitFor(() => capture.transcript().length > shown, `the ${label} turn to close`);
  }
};

for (const follows of [false, true]) {
  const how = follows ? "followed redirect" : "redirect";
  const send = follows ? "follow" : "send";
  await redirectedTerminal(`sign-in ${how}`, "https://api.vercel.com/login/oauth/token", send,
    (terminal, issuer) => signIn(terminal, issuer, `sign-in ${how}`, follows), { error: "authorization_pending" });
  await redirectedTerminal(`model request ${how}`, loginStream, send,
    (terminal, issuer) => prompt(terminal, issuer, `model request ${how}`, follows));
}
if (redirectProblems.length) throw new Error(`redirects were followed or accepted:\n${redirectProblems.join("\n")}`);

// Refresh persistence under concurrent optimistic-revision conflicts.
const textDecoder = new TextDecoder();
const baseClientId = "cl_zzh5hiOZbwJ9bfqEcYqPIJv3TaPaEYL0";
const encodeRecord = (record) => encoder.encode(`${JSON.stringify(record)}\n`);
const decodeRecord = (bytes) => JSON.parse(textDecoder.decode(bytes));

function makeSessionRecord(overrides = {}) {
  return {
    version: 1,
    issuer,
    client_id: baseClientId,
    access_token: "term-refresh-access-a1-sentinel",
    refresh_token: "term-refresh-token-r1-sentinel",
    expires_at_ms: 1,
    scope: "openid offline_access",
    token_type: "Bearer",
    team_slug: "team-one",
    team_id: "team_one",
    ...overrides,
  };
}

function conflictError() {
  const error = new Error("OAuth session revision conflict");
  error.code = "FX_OAUTH_SESSION_REVISION_CONFLICT";
  return error;
}

async function runRefreshConflictScenario(label, spec) {
  let record = { bytes: encodeRecord(makeSessionRecord(spec.initial)), revision: "1" };
  let revCounter = 2;
  const commits = [];
  let loads = 0;
  let tokenRefreshes = 0;
  let modelRequests = 0;
  const store = {
    load() {
      loads += 1;
      return record ? { bytes: record.bytes.slice(), revision: record.revision } : null;
    },
    commit(bytes, expectedRevision) {
      const attempt = commits.length + 1;
      if (spec.onBeforeCommit) {
        spec.onBeforeCommit({ attempt, expectedRevision, setRecord: (next) => {
          record = next === null ? null : {
            bytes: next instanceof Uint8Array ? next.slice() : encodeRecord(next),
            revision: String(revCounter++),
          };
        } });
      }
      const currentRevision = record?.revision;
      if (currentRevision !== expectedRevision) {
        commits.push({ expectedRevision, ok: false, revision: currentRevision });
        throw conflictError();
      }
      const revision = String(revCounter++);
      record = { bytes: bytes.slice(), revision };
      commits.push({ expectedRevision, ok: true, revision });
      return { revision };
    },
    remove() { return true; },
  };
  const setRecord = (next) => {
    record = next === null ? null : {
      bytes: next instanceof Uint8Array ? next.slice() : encodeRecord(next),
      revision: String(revCounter++),
    };
  };
  const fetchImpl = async (input, init = {}) => {
    const url = new URL(String(input));
    const method = init.method || "GET";
    if (url.href === `${issuer}/.well-known/openid-configuration`) {
      return json({
        issuer,
        device_authorization_endpoint: "https://api.vercel.com/login/oauth/device-authorization",
        token_endpoint: "https://api.vercel.com/login/oauth/token",
        revocation_endpoint: "https://api.vercel.com/login/oauth/revoke",
      });
    }
    if (url.href === "https://api.vercel.com/login/oauth/token") {
      if (method !== "POST") throw new Error(`${label}: expected POST to token endpoint`);
      tokenRefreshes += 1;
      if (tokenRefreshes === 1 && spec.beforeTokenReply) spec.beforeTokenReply({ setRecord });
      return json({
        access_token: spec.nextAccess ?? "term-refresh-access-a2-sentinel",
        refresh_token: spec.nextRefresh ?? "term-refresh-token-r2-sentinel",
        expires_in: spec.expiresIn ?? 3600,
        scope: "openid offline_access",
        token_type: "Bearer",
      });
    }
    if (`${url.origin}${url.pathname}` === "https://ai-gateway.vercel.sh/coding-agent/v1/models") {
      return json({
        object: "list",
        data: [{ id: "stub/login-model", type: "language", released: 1, tags: ["tool-use"] }],
      });
    }
    if (url.href === "https://ai-gateway.vercel.sh/v4/ai/language-model") {
      modelRequests += 1;
      return sseResponse(`CONFLICT_OK_${modelRequests}`);
    }
    throw new Error(`${label}: unexpected fetch ${method} ${url.origin}${url.pathname}`);
  };
  const capture = createTerminalCapture();
  const runtime = await createFxTerminal({
    backend: "wasm",
    wasm,
    terminal: capture.terminal,
    env: { FX_THEME: "dark", FX_TRACE_STDERR: "1", FX_TRACE_SCOPES: "auth" },
    fetch: fetchImpl,
    openUrl() { return true; },
    oauthSessionStore: store,
    onEvent: capture.event,
    stderr: capture.stderr,
  });
  try {
    await waitFor(
      () => capture.transcript().includes("Run /help for commands"),
      `${label} startup`,
      () => JSON.stringify(capture.transcript().slice(-800)),
    );
    runtime.write("check refresh conflict\r");
    await waitFor(
      () => spec.settled({ record, commits, loads, tokenRefreshes, modelRequests, trace: capture.trace(), transcript: capture.transcript() }),
      `${label} settle`,
      () => `commits=${JSON.stringify(commits)} refreshes=${tokenRefreshes} models=${modelRequests} trace=${JSON.stringify(capture.trace().slice(-800))} out=${JSON.stringify(capture.transcript().slice(-800))}`,
    );
    const exposed = `${capture.transcript()}\n${capture.trace()}\n${JSON.stringify(capture.events)}`;
    for (const token of [
      "term-refresh-access-a1-sentinel",
      "term-refresh-token-r1-sentinel",
      "term-refresh-access-a2-sentinel",
      "term-refresh-token-r2-sentinel",
      "term-refresh-access-a3-sentinel",
      "term-refresh-token-r3-sentinel",
    ]) {
      if (exposed.includes(token)) throw new Error(`${label}: exposed OAuth secret material`);
    }
    if (commits.length > 2) throw new Error(`${label}: expected at most 2 commit attempts, got ${commits.length}`);
    spec.assert({ record, commits, loads, tokenRefreshes, modelRequests, trace: capture.trace() });
  } finally {
    runtime.abort();
    await runtime.exited.catch(() => {});
  }
}

const conflictSettled = (expectCommits, expectError) => (s) => {
  const errSeen = /CredentialRefreshPersistenceUncertain|InvalidOAuthResponse|Credential could not be saved|Request failed:|press esc/.test(`${s.trace}\n${s.transcript}`);
  if (s.tokenRefreshes < 1) return false;
  if (expectError) return s.commits.length >= expectCommits && errSeen;
  return (s.commits.length >= expectCommits && s.commits.some((c) => c.ok)) || errSeen;
};

await runRefreshConflictScenario("team switch conflict", {
  beforeTokenReply({ setRecord }) {
    setRecord(makeSessionRecord({ team_id: "team_two", team_slug: "team-two" }));
  },
  settled: conflictSettled(2, false),
  assert({ record, commits }) {
    if (commits.length !== 2 || commits[0].ok || !commits[1].ok || commits[1].expectedRevision !== "2") {
      throw new Error(`unexpected commits: ${JSON.stringify(commits)}`);
    }
    const saved = decodeRecord(record.bytes);
    if (saved.access_token !== "term-refresh-access-a2-sentinel" ||
        saved.refresh_token !== "term-refresh-token-r2-sentinel" ||
        saved.team_id !== "team_two" || saved.team_slug !== "team-two") {
      throw new Error(`unexpected merged record: team=${saved.team_id} rt_ok=${saved.refresh_token === "term-refresh-token-r2-sentinel"}`);
    }
  },
});

await runRefreshConflictScenario("partial refresh team switch conflict", {
  expiresIn: 0,
  beforeTokenReply({ setRecord }) {
    setRecord(makeSessionRecord({ team_id: "team_two", team_slug: "team-two" }));
  },
  settled: conflictSettled(2, true),
  assert({ record, commits }) {
    if (commits.length !== 2 || !commits[1].ok || commits[1].expectedRevision !== "2") {
      throw new Error(`unexpected commits: ${JSON.stringify(commits)}`);
    }
    const saved = decodeRecord(record.bytes);
    if (saved.refresh_token !== "term-refresh-token-r2-sentinel" ||
        saved.access_token !== "term-refresh-access-a1-sentinel" ||
        saved.team_id !== "team_two") {
      throw new Error(`partial refresh did not keep rotated token and new team`);
    }
  },
});

await runRefreshConflictScenario("logout conflict does not resurrect", {
  beforeTokenReply({ setRecord }) { setRecord(null); },
  settled: conflictSettled(1, true),
  assert({ record, commits }) {
    if (record !== null) throw new Error("logged-out session was resurrected");
    if (commits.length !== 1) throw new Error(`expected 1 commit attempt, got ${commits.length}`);
  },
});

await runRefreshConflictScenario("foreign user conflict does not overwrite", {
  initial: { fx_account: "acct_u1" },
  beforeTokenReply({ setRecord }) {
    setRecord(makeSessionRecord({ fx_account: "acct_u2", team_id: "team_two", team_slug: "team-two" }));
  },
  settled: conflictSettled(1, true),
  assert({ record, commits }) {
    const saved = decodeRecord(record.bytes);
    if (saved.fx_account !== "acct_u2" || saved.refresh_token !== "term-refresh-token-r1-sentinel") {
      throw new Error("foreign user session was overwritten");
    }
    if (commits.length !== 1) throw new Error(`expected 1 commit attempt, got ${commits.length}`);
  },
});

await runRefreshConflictScenario("other rotation conflict does not overwrite", {
  beforeTokenReply({ setRecord }) {
    setRecord(makeSessionRecord({
      access_token: "term-refresh-access-a3-sentinel",
      refresh_token: "term-refresh-token-r3-sentinel",
      expires_at_ms: Date.now() + 3600_000,
      team_id: "team_two",
      team_slug: "team-two",
    }));
  },
  settled: conflictSettled(1, true),
  assert({ record, commits }) {
    const saved = decodeRecord(record.bytes);
    if (saved.refresh_token !== "term-refresh-token-r3-sentinel") {
      throw new Error("already-rotated refresh token was overwritten");
    }
    if (commits.length !== 1) throw new Error(`expected 1 commit attempt, got ${commits.length}`);
  },
});

await runRefreshConflictScenario("same rotation adopts without extra commit", {
  beforeTokenReply({ setRecord }) {
    setRecord(makeSessionRecord({
      access_token: "term-refresh-access-a2-sentinel",
      refresh_token: "term-refresh-token-r2-sentinel",
      expires_at_ms: Date.now() + 3600_000,
      team_id: "team_two",
      team_slug: "team-two",
    }));
  },
  settled: (s) => s.tokenRefreshes >= 1 && s.commits.length >= 1 && s.loads >= 2 &&
    (/outcome=rotated|authority_changed|CredentialAuthorityChanged/.test(`${s.trace}\n${s.transcript}`) || s.modelRequests >= 1),
  assert({ record, commits }) {
    const saved = decodeRecord(record.bytes);
    if (saved.refresh_token !== "term-refresh-token-r2-sentinel" || saved.team_id !== "team_two") {
      throw new Error("adopted session changed unexpectedly");
    }
    if (commits.length !== 1) throw new Error(`expected 1 commit attempt, got ${commits.length}`);
  },
});

await runRefreshConflictScenario("double conflict stops after one retry", {
  beforeTokenReply({ setRecord }) {
    setRecord(makeSessionRecord({ team_id: "team_two", team_slug: "team-two" }));
  },
  onBeforeCommit({ attempt, setRecord }) {
    if (attempt === 2) setRecord(makeSessionRecord({ team_id: "team_three", team_slug: "team-three" }));
  },
  settled: conflictSettled(2, true),
  assert({ record, commits }) {
    if (commits.length !== 2 || commits[0].ok || commits[1].ok || commits[0].expectedRevision !== "1" || commits[1].expectedRevision !== "2") {
      throw new Error(`expected 2 failed commits on revisions 1 then 2, got ${JSON.stringify(commits)}`);
    }
    if (record.revision !== "3" || decodeRecord(record.bytes).team_id !== "team_three") {
      throw new Error("double conflict overwrote third writer");
    }
  },
});

// Deterministic 20-seed outside fuzz over concurrent store mutations.
const fuzzKinds = [
  "team_switch",
  "rev_bump",
  "logout",
  "corrupt",
  "foreign_user",
  "other_rot",
  "same_rot",
  "double_conflict",
  "partial_team_switch",
];
const corruptBytes = encoder.encode("{not-valid-json");
let rng = 0x5f3759df;
const nextRand = () => {
  rng = (rng + 0x6d2b79f5) >>> 0;
  let t = Math.imul(rng ^ (rng >>> 15), 1 | rng);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0);
};
for (let seed = 1; seed <= 20; seed += 1) {
  const kind = fuzzKinds[nextRand() % fuzzKinds.length];
  const nonRotating = (nextRand() & 1) === 1 && kind !== "same_rot";
  const nextRefresh = nonRotating ? "term-refresh-token-r1-sentinel" : "term-refresh-token-r2-sentinel";
  const targetTeam = `team_seed_${seed}`;
  const spec = {
    initial: kind === "foreign_user" ? { fx_account: "acct_u1" } : {},
    nextRefresh,
    expiresIn: kind === "partial_team_switch" ? 0 : 3600,
    beforeTokenReply({ setRecord }) {
      if (kind === "team_switch" || kind === "double_conflict" || kind === "partial_team_switch") {
        setRecord(makeSessionRecord({ team_id: targetTeam, team_slug: targetTeam }));
      } else if (kind === "rev_bump") {
        setRecord(makeSessionRecord());
      } else if (kind === "logout") {
        setRecord(null);
      } else if (kind === "corrupt") {
        setRecord(corruptBytes);
      } else if (kind === "foreign_user") {
        setRecord(makeSessionRecord({ fx_account: "acct_u2", team_id: targetTeam }));
      } else if (kind === "other_rot") {
        setRecord(makeSessionRecord({ access_token: "term-refresh-access-a3-sentinel", refresh_token: "term-refresh-token-r3-sentinel", expires_at_ms: Date.now() + 3600_000, team_id: targetTeam }));
      } else if (kind === "same_rot") {
        setRecord(makeSessionRecord({ access_token: "term-refresh-access-a2-sentinel", refresh_token: "term-refresh-token-r2-sentinel", expires_at_ms: Date.now() + 3600_000, team_id: targetTeam }));
      }
    },
    onBeforeCommit({ attempt, setRecord }) {
      if (kind === "double_conflict" && attempt === 2) {
        setRecord(makeSessionRecord({ team_id: "team_third", team_slug: "team-third" }));
      }
    },
    settled: kind === "same_rot"
      ? (s) => s.tokenRefreshes >= 1 && s.commits.length >= 1 && s.loads >= 2 &&
        (/outcome=rotated|authority_changed|CredentialAuthorityChanged/.test(`${s.trace}\n${s.transcript}`) || s.modelRequests >= 1)
      : conflictSettled(
        kind === "team_switch" || kind === "rev_bump" || kind === "double_conflict" || kind === "partial_team_switch" ? 2 : 1,
        kind !== "team_switch" && kind !== "rev_bump",
      ),
    assert({ record, commits }) {
      if (kind === "team_switch" || kind === "rev_bump") {
        const saved = decodeRecord(record.bytes);
        const wantTeam = kind === "team_switch" ? targetTeam : "team_one";
        if (commits.length !== 2 || !commits[1].ok || saved.access_token !== "term-refresh-access-a2-sentinel" || saved.refresh_token !== nextRefresh || saved.team_id !== wantTeam) {
          throw new Error(`seed=${seed} kind=${kind} mismatch`);
        }
      } else if (kind === "partial_team_switch") {
        const saved = decodeRecord(record.bytes);
        if (commits.length !== 2 || !commits[1].ok || saved.refresh_token !== nextRefresh || saved.access_token !== "term-refresh-access-a1-sentinel" || saved.team_id !== targetTeam) {
          throw new Error(`seed=${seed} kind=${kind} mismatch`);
        }
      } else if (kind === "logout") {
        if (record !== null || commits.length !== 1) throw new Error(`seed=${seed} logout mismatch`);
      } else if (kind === "corrupt") {
        if (textDecoder.decode(record.bytes) !== "{not-valid-json" || commits.length !== 1) throw new Error(`seed=${seed} corrupt mismatch`);
      } else if (kind === "foreign_user") {
        if (decodeRecord(record.bytes).fx_account !== "acct_u2" || commits.length !== 1) throw new Error(`seed=${seed} foreign mismatch`);
      } else if (kind === "other_rot") {
        if (decodeRecord(record.bytes).refresh_token !== "term-refresh-token-r3-sentinel" || commits.length !== 1) throw new Error(`seed=${seed} other_rot mismatch`);
      } else if (kind === "same_rot") {
        if (decodeRecord(record.bytes).refresh_token !== "term-refresh-token-r2-sentinel" || commits.length !== 1) throw new Error(`seed=${seed} same_rot mismatch`);
      } else if (kind === "double_conflict") {
        if (commits.length !== 2 || commits[1].ok || decodeRecord(record.bytes).team_id !== "team_third") throw new Error(`seed=${seed} double_conflict mismatch`);
      }
    },
  };
  await runRefreshConflictScenario(`fuzz seed=${seed} ${kind}`, spec);
}

console.log(`term login passed: open_url=true, transcript_url=true, transcript_code=true, signed_in=true, polls=${tokenPolls}, oauth_bearer=true, opaque_commit=true, restored=true, logout_removed=true, redirects_refused=true, conflict_retry=true, fuzz_seeds=20, leaks=0`);
