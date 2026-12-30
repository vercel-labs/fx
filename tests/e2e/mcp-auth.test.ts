import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { createHash, randomUUID } from "node:crypto";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer, connect as netConnect, type AddressInfo, type Socket } from "node:net";
import { homedir, tmpdir } from "node:os";
import { delimiter, join } from "node:path";
import { runTrace, type TraceReport, traceReportNames, waitForNewTraceReport } from "./trace-report";
import { catalogMenuItemCount, catalogMenuShown } from "./tui-render-assertions";
import { spawnSync } from "node:child_process";
import { FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { loadsPreloadedLibraries } from "./preloaded-libraries";
import { startIdleDropProxy } from "./fixtures/idle-drop-proxy";
import { runUntilTerminalHangsUp } from "./fixtures/pty-hangup";
import { LEGACY_REMOTE_TOOL_RESULT, startLegacyStreamableHttpFixture as startLegacyStreamableHttpFixtureOnce } from "./fixtures/mcp-legacy-remote";
import { startModernMcpHttpFixture as startModernMcpHttpFixtureOnce } from "./fixtures/mcp-modern-http";
import { PtySession, revokeAvailable } from "./pty-session";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  isComposerLine,
  startFakeGateway as startFakeGatewayOnce,
  TmuxSession,
  tmuxAvailable,
  type FakeGatewayResponse,
} from "./tmux-helpers";
import { bunSpawnFx } from "./fx-spawn";
import { waitForCondition } from "./fixtures/shared-helpers";
import { makePrivateCa } from "./fixtures/private-ca";
import { seededRandom } from "./shared-login-fakes";
import { writtenBytesHolding } from "./tape-writes";

const MODEL = "openai/gpt-5";
const TOOL_NAME = "mcp_fixture_echo";
// How the compact view names that tool: its server, then what the tool does.
const TOOL_ROW = "Fixture to echo";
const ACCESS_INITIAL = "mcp-access-initial-secret";
const ACCESS_REFRESHED = "mcp-access-refreshed-secret";
const REFRESH_INITIAL = "mcp-refresh-initial-secret";
const REFRESH_ROTATED = "mcp-refresh-rotated-secret";
const FX_SLACK_CLIENT_ID = "12364000946.12017137861236";
const inheritedKeychainDisable = process.env.FX_DISABLE_KEYCHAIN;

type AuthFixture = ReturnType<typeof startAuthFixture>;

/** Every gateway and fixture server the running test started, which `afterEach` stops, so none stays open past
 * its test, also when a test or a helper starts more than one. A server the test stopped itself stops again, which
 * does nothing. */
const startedServers: Array<{ stop(): void }> = [];

function startFakeGateway(...args: Parameters<typeof startFakeGatewayOnce>) {
  const started = startFakeGatewayOnce(...args);
  startedServers.push(started);
  return started;
}

function startModernMcpHttpFixture(...args: Parameters<typeof startModernMcpHttpFixtureOnce>) {
  const started = startModernMcpHttpFixtureOnce(...args);
  startedServers.push(started);
  return started;
}

function startLegacyStreamableHttpFixture(...args: Parameters<typeof startLegacyStreamableHttpFixtureOnce>) {
  const started = startLegacyStreamableHttpFixtureOnce(...args);
  startedServers.push(started);
  return started;
}

function startAuthFixture(...args: Parameters<typeof startAuthFixtureOnce>) {
  const started = startAuthFixtureOnce(...args);
  startedServers.push(started);
  return started;
}

const cleanupRoots: string[] = [];
let upstream: ReturnType<typeof startModernMcpHttpFixture> | null = null;
let legacyStreamable:
  | ReturnType<typeof startLegacyStreamableHttpFixture>
  | null = null;
let auth: AuthFixture | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
let tui: TmuxSession | null = null;
let tokenProxy: Awaited<ReturnType<typeof startIdleDropProxy>> | null = null;

beforeAll(() => {
  process.env.FX_DISABLE_KEYCHAIN = "1";
});

afterAll(() => {
  if (inheritedKeychainDisable === undefined) {
    delete process.env.FX_DISABLE_KEYCHAIN;
  } else {
    process.env.FX_DISABLE_KEYCHAIN = inheritedKeychainDisable;
  }
});

/** Whether `path` exists within `timeoutMs`. A `signal` that aborts ends the wait with its reason. */
async function waitForFile(path: string, timeoutMs: number, signal?: AbortSignal): Promise<boolean> {
  return waitForCondition(() => existsSync(path), timeoutMs, 10, signal);
}

async function waitForFileText(
  path: string,
  expected: string,
  timeoutMs: number,
): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(path) && readFileSync(path, "utf8").includes(expected)) {
      return true;
    }
    await Bun.sleep(10);
  }
  return existsSync(path) && readFileSync(path, "utf8").includes(expected);
}

function unusedCallbackPort(): number {
  const listener = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: () => new Response("reserved"),
  });
  const port = listener.port;
  listener.stop(true);
  return port;
}

/** What `readLoginAddress` needs of a child made with `Bun.spawn` and three pipes. */
type LoginChild = {
  readonly exited: Promise<number>;
  readonly signalCode: string | null;
  readonly stderr: ReadableStream<Uint8Array>;
  kill(): void;
};

const timedOut = Symbol("timed out");
/** How long a child that closed its stdout is given to exit. */
const exitGraceMs = 2_000;

/** `work`, or `timedOut` once `ms` have passed; the timer never outlives the wait. */
async function raceDeadline<T>(work: Promise<T>, ms: number): Promise<T | typeof timedOut> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([work, new Promise<typeof timedOut>((resolve) => { timer = setTimeout(() => resolve(timedOut), Math.max(ms, 0)); })]);
  } finally {
    clearTimeout(timer);
  }
}

/**
 * Reads `reader`, the stdout of `child`, until the whole line holding the sign-in address has arrived (a long
 * address can arrive in pieces), and returns the address with everything read so far. When stdout ends or
 * `timeoutMs` passes first, it stops `child` and throws how it ended, what both streams held, and its trace at
 * `tracePath`, so a failure says why there was no address.
 */
async function readLoginAddress(
  child: LoginChild,
  reader: ReadableStreamDefaultReader<Uint8Array>,
  tracePath: string,
  timeoutMs = 15_000,
): Promise<{ address: string; stdout: string }> {
  const started = performance.now();
  const decoder = new TextDecoder();
  let stdout = "";
  for (;;) {
    const line = /^[^\n]*\/authorize\?[^\n]*(?=\n)/m.exec(stdout);
    if (line) return { address: line[0].trim(), stdout };
    const chunk = await raceDeadline(reader.read(), timeoutMs - (performance.now() - started));
    if (chunk !== timedOut && !chunk.done) {
      stdout += decoder.decode(chunk.value, { stream: true });
      continue;
    }
    // A child that closed its stdout may still be running; give it a moment, then stop it so its stderr ends.
    const exit = chunk === timedOut ? timedOut : await raceDeadline(child.exited, exitGraceMs);
    if (exit === timedOut) child.kill();
    const code = await child.exited;
    const stderr = await new Response(child.stderr).text();
    const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8").trim() : "";
    const how = exit !== timedOut
      ? (child.signalCode ? `it was killed by ${child.signalCode}` : `it exited with code ${code}`)
      : chunk === timedOut
        ? `it was still running after ${timeoutMs} ms, so it was stopped`
        : `it closed its stdout but was still running ${exitGraceMs} ms later, so it was stopped`;
    throw new Error([
      `fx mcp login printed no sign-in address, after ${Math.round(performance.now() - started)} ms: ${how}`,
      `stdout: ${JSON.stringify(stdout)}`,
      `stderr: ${JSON.stringify(stderr)}`,
      `trace: ${trace === "" ? "(empty)" : trace}`,
    ].join("\n"));
  }
}

afterEach(async () => {
  const activeTui = tui;
  const activeGateway = gateway;
  const activeAuth = auth;
  const activeUpstream = upstream;
  const activeLegacyStreamable = legacyStreamable;
  const activeTokenProxy = tokenProxy;
  const activeCleanupRoots = cleanupRoots.splice(0);
  tui = null;
  gateway = null;
  auth = null;
  upstream = null;
  legacyStreamable = null;
  tokenProxy = null;

  if (activeTui) await activeTui.kill();
  activeGateway?.stop();
  activeTokenProxy?.stop();
  activeAuth?.stop();
  activeUpstream?.stop();
  activeLegacyStreamable?.stop();
  for (const started of startedServers.splice(0)) started.stop();
  for (const dir of activeCleanupRoots) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function startAuthFixtureOnce(
  upstreamUrl: string,
  options: {
    rejectRefresh?: boolean;
    authorizationMetadataContentType?: string;
    stallRefresh?: boolean;
    rotateAuthorizationToken?: boolean;
    /** Appended to the access token a code is exchanged for, such as "\r\n". */
    accessTokenSuffix?: string;
    omitScopes?: boolean;
    /** The metadata's token endpoint, in place of its own. */
    tokenEndpoint?: string;
    slackBridgeClientId?: string;
    /** fx's Slack app signs in with `http://localhost:<port>/callback`, as fx does now, not fx.sh's redirect. */
    slackLocalhostRedirect?: boolean;
    /** Answer every refresh with this status and body, such as Slack's HTTP-200 `ok:false`. A string body is the raw JSON text. */
    refreshAnswer?: { status: number; body: unknown };
    challengeScope?: string;
    rejectCodeExchange?: boolean;
    /** The token endpoint answers a code with this, in place of tokens. A string body is the raw JSON text. */
    codeExchangeAnswer?: { status: number; body: unknown };
    /** With `registration`, the raw JSON text of the registration answer's `token_endpoint_auth_method`, such as `"n\\u006fne"`. */
    registrationMethodJson?: string;
    /** The raw JSON text of `token_type` in the answers that carry tokens, such as `"Be\u0061rer"`; `null` leaves it out. */
    tokenTypeJson?: string | null;
    /** The raw JSON text of the authorization server's `code_challenge_methods_supported`, such as `["S\\u0032\\u0035\\u0036"]`. */
    pkceMethodsJson?: string;
    /** The raw JSON text of the authorization server's `scopes_supported`, such as `["tools.read","offline\\u005faccess"]`. */
    scopesSupportedJson?: string;
    /** The authorization server publishes no metadata, so a sign-in can't find where to go. */
    omitAuthorizationMetadata?: boolean;
    /** With `registration`, the registration endpoint refuses every client. */
    refuseRegistration?: boolean;
    resourceAtOrigin?: boolean;
    /** Answer revocations this late. */
    revokeDelayMs?: number;
    /** Answer revocations with this status, in place of 200. */
    revokeStatus?: number;
    /** Answer the authorization server's metadata this late, like a slow sign-in. */
    discoveryDelayMs?: number;
    /** Make the metadata's authorization endpoint this many bytes longer, with a `pad` query. */
    authorizationEndpointPad?: number;
    /** Give the metadata's authorization endpoint this `marks` query, as it is. */
    authorizationEndpointMarks?: string;
    /**
     * Each refresh token works once, as WorkOS and RFC 9700 have it: a refresh
     * returns a new one and retires the one sent. The one just retired still
     * returns the same tokens for `graceMs`; after that it's refused, and with
     * `revokeOnReplay` the newest login of the chain stops working too.
     */
    singleUseRefresh?: { graceMs: number; revokeOnReplay?: boolean };
    /** With `singleUseRefresh`, answer each refresh this late, after retiring the token it sent. */
    refreshDelayMs?: number;
    /** The code exchange waits for this file, after writing the other. */
    codeBarrierStartedPath?: string;
    codeBarrierReleasePath?: string;
    /** Lists a registration endpoint, so a server added without a client ID can sign in. */
    registration?: boolean;
    /** Sets `client_id_metadata_document_supported`, so a client may sign in with its document's URL as its client ID. */
    clientIdMetadataDocuments?: boolean;
    /**
     * Every 401 names this error in its challenge and body, as ClickState's does:
     * `Bearer error="invalid_token", error_description="No authorization provided"`.
     */
    refusal?: { error: string; description?: string };
    /** A request that carries a token the server takes still gets the 401 when it is a `tools/call`, as a login that worked and then stops. */
    refuseToolCalls?: boolean;
    /** Every 401 comes without a WWW-Authenticate header. */
    omitChallenge?: boolean;
    /** Put in front of the Bearer challenge in each 401's header, such as `Basic realm="fx", `. */
    challengePrefix?: string;
    /** The code exchange brings no refresh token. */
    noRefreshToken?: boolean;
    /** The MCP endpoint holds each request that carries the rotated token (`ACCESS_REFRESHED`) until this file exists, after writing the other, then answers by whether the token is valid then. */
    checkBarrierStartedPath?: string;
    checkBarrierReleasePath?: string;
    /** How long that hold lasts without the release file, in milliseconds (20 000 by default). */
    checkBarrierMs?: number;
  } = {},
) {
  const resourcePath = "/mcp";
  const metadataResourcePath = (options.resourceAtOrigin ?? Boolean(options.slackBridgeClientId)) ? "" : resourcePath;
  const requests: Array<{
    method: string;
    path: string;
    authorization: string | null;
    sessionId: string | null;
    lastEventId: string | null;
    body: string;
  }> = [];
  const validTokens = new Set([ACCESS_INITIAL, ACCESS_REFRESHED]);
  // A scope the server asks for on top of a valid token: a step-up.
  let moreScopes: string | null = null;
  let refreshHold: { arrived: () => void; released: Promise<void> } | null = null;
  // The next request to the MCP server waits here before its answer, while a test acts.
  let serverHold: { match: string; arrived: () => void; released: Promise<void> } | null = null;
  let authorizationRequests = 0;
  let tokenExchanges = 0;
  let refreshes = 0;
  let replays = 0;
  const chain = {
    current: REFRESH_INITIAL,
    issued: 0,
    retired: "",
    retiredAt: 0,
    retiredAnswer: {} as Record<string, unknown>,
  };
  let refreshCancellations = 0;
  let revocations = 0;
  const revocationWaiters: Array<() => void> = [];
  let registrations = 0;
  // The client ID and redirect of each authorization request, and the client ID and secret of each code exchange.
  const authorizations: Array<{ clientId: string | null; redirectUri: string | null }> = [];
  const codeExchanges: Array<{ clientId: string | null; clientSecret: string | null; authorization: string | null }> = [];
  const refreshClientIds: Array<string | null> = [];
  let protectedToolCalls = 0;
  let firstRefreshStartedAt = 0;
  let expectedChallenge = "";
  let expectedScope = "tools.read offline_access";
  let requestedScope: string | null = null;
  // The next tool call waits here before its answer, while a test acts.
  let callHold: { arrived: () => void; released: Promise<void> } | null = null;
  // The MCP server is down: its sessions are gone, and it refuses every new start.
  let down = false;
  // `stop()` ends the barrier waits, so a test that ends while one holds leaves
  // no wait polling its removed folder.
  const stopBarrierWaits = new AbortController();

  // The answer that carries tokens; `tokenTypeJson` writes its `token_type` as raw text, which
  // JSON.stringify can't, since it never escapes a letter.
  const tokenAnswer = (answer: Record<string, unknown>) => {
    if (options.tokenTypeJson === undefined) return Response.json(answer);
    const { token_type: _, ...rest } = answer;
    const fields = Object.entries(rest).map(([key, value]) => `${JSON.stringify(key)}:${JSON.stringify(value)}`);
    if (options.tokenTypeJson !== null) fields.push(`"token_type":${options.tokenTypeJson}`);
    return new Response(`{${fields.join(",")}}`, { headers: { "content-type": "application/json" } });
  };

  // A configured answer; a string body is written as it is, which JSON.stringify can't for an escape.
  const configured = (answer: { status: number; body: unknown }) =>
    typeof answer.body === "string"
      ? new Response(answer.body, { status: answer.status, headers: { "content-type": "application/json" } })
      : Response.json(answer.body, { status: answer.status });

  const server = Bun.serve({
    port: 0,
    // Keep stalled responses (such as `stallRefresh`) open until fx's own 30 s
    // renewal deadline cancels them; `idleTimeout: 30` sweeps in 4 s ticks and
    // closes quiet streams around 28 s. `stop()` calls `server.stop(true)`.
    idleTimeout: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const body = request.method === "GET" ? "" : await request.text();
      requests.push({
        method: request.method,
        path: url.pathname,
        authorization: request.headers.get("authorization"),
        sessionId: request.headers.get("mcp-session-id"),
        lastEventId: request.headers.get("last-event-id"),
        body,
      });
      const origin = `http://127.0.0.1:${server.port}`;
      const resource = `${origin}${metadataResourcePath}`;
      const protectedRoute = url.pathname === resourcePath;
      if (serverHold && protectedRoute && body.includes(serverHold.match)) {
        const hold = serverHold;
        serverHold = null;
        hold.arrived();
        await hold.released;
      }

      if (url.pathname === "/api/slack/install/config" && options.slackBridgeClientId) {
        expect(url.searchParams.get("flow")).toBe("auth");
        return Response.json({
          client_id: options.slackBridgeClientId,
          redirect_uri: "https://fx.sh/api/slack/oauth/callback",
          user_scopes: ["tools.read"],
        });
      }

      if (protectedRoute && down) return new Response("", { status: request.headers.get("mcp-session-id") ? 404 : 503 });
      if (protectedRoute) {
        const bearer = request.headers.get("authorization");
        const token = bearer?.startsWith("Bearer ") ? bearer.slice(7) : "";
        if (callHold && body.includes("\"tools/call\"")) {
          const hold = callHold;
          callHold = null;
          hold.arrived();
          await hold.released;
        }
        if (options.checkBarrierStartedPath && options.checkBarrierReleasePath && token === ACCESS_REFRESHED) {
          writeFileSync(options.checkBarrierStartedPath, "check-started");
          const released = await waitForFile(options.checkBarrierReleasePath, options.checkBarrierMs ?? 20_000, stopBarrierWaits.signal).catch(() => false);
          if (!released) return new Response("", { status: 504 });
        }
        const refusedCall = options.refuseToolCalls === true && body.includes("\"tools/call\"");
        if (!validTokens.has(token) || refusedCall) {
          const refusal = options.refusal;
          const errorParams = refusal
            ? `error="${refusal.error}", ${refusal.description === undefined ? "" : `error_description="${refusal.description}", `}`
            : "";
          const challenge = `${options.challengePrefix ?? ""}Bearer ${errorParams}${options.omitScopes
            ? `resource_metadata="${origin}/.well-known/oauth-protected-resource${resourcePath}"`
            : `resource_metadata="${origin}/.well-known/oauth-protected-resource${resourcePath}", scope="${options.challengeScope ?? "tools.read"}"`}`;
          const headers = options.omitChallenge ? {} : { "www-authenticate": challenge };
          if (!refusal) return new Response("", { status: 401, headers });
          return Response.json(
            refusal.description === undefined ? { error: refusal.error } : { error: refusal.error, error_description: refusal.description },
            { status: 401, headers },
          );
        }
        if (moreScopes) {
          return new Response("", {
            status: 403,
            headers: {
              "www-authenticate": `Bearer error="insufficient_scope", scope="${moreScopes}", resource_metadata="${origin}/.well-known/oauth-protected-resource${resourcePath}"`,
            },
          });
        }
        const message = body === "" ? null : JSON.parse(body);
        if (message?.method === "tools/call") protectedToolCalls += 1;
        const upstreamHeaders = new Headers(request.headers);
        upstreamHeaders.set("connection", "close");
        return await fetch(upstreamUrl, {
          method: request.method,
          headers: upstreamHeaders,
          ...(body === "" ? {} : { body }),
        });
      }
      if (
        url.pathname ===
          `/.well-known/oauth-protected-resource${resourcePath}`
      ) {
        return Response.json({
          resource,
          authorization_servers: [
            origin,
          ],
          ...(options.omitScopes
            ? {}
            : { scopes_supported: ["tools.read", "tools.call", "offline_access"] }),
        });
      }
      if (url.pathname === "/.well-known/oauth-authorization-server") {
        if (options.omitAuthorizationMetadata) return new Response("not found", { status: 404 });
        if (options.discoveryDelayMs) await Bun.sleep(options.discoveryDelayMs);
        const query = [
          ...(options.authorizationEndpointPad ? [`pad=${"a".repeat(options.authorizationEndpointPad)}`] : []),
          ...(options.authorizationEndpointMarks ? [`marks=${options.authorizationEndpointMarks}`] : []),
        ].join("&");
        const metadata = {
          issuer: origin,
          authorization_endpoint: `${origin}/authorize${query ? `?${query}` : ""}`,
          token_endpoint: options.tokenEndpoint ?? `${origin}/token`,
          revocation_endpoint: `${origin}/revoke`,
          ...(options.omitScopes
            ? {}
            : { scopes_supported: ["tools.read", "tools.call", "offline_access"] }),
          grant_types_supported: ["authorization_code", "refresh_token"],
          token_endpoint_auth_methods_supported: ["none"],
          code_challenge_methods_supported: ["S256"],
          authorization_response_iss_parameter_supported: true,
          ...(options.registration ? { registration_endpoint: `${origin}/register` } : {}),
          ...(options.clientIdMetadataDocuments ? { client_id_metadata_document_supported: true } : {}),
        };
        if (options.pkceMethodsJson !== undefined || options.scopesSupportedJson !== undefined) {
          // Raw text, which JSON.stringify can't write for an escape, since it never escapes a letter.
          let text = JSON.stringify(metadata);
          if (options.pkceMethodsJson !== undefined) {
            text = text.replace('"code_challenge_methods_supported":["S256"]', `"code_challenge_methods_supported":${options.pkceMethodsJson}`);
          }
          if (options.scopesSupportedJson !== undefined) {
            text = text.replace('"scopes_supported":["tools.read","tools.call","offline_access"]', `"scopes_supported":${options.scopesSupportedJson}`);
          }
          return new Response(text, { headers: { "content-type": "application/json" } });
        }
        if (options.authorizationMetadataContentType) {
          return new Response(JSON.stringify(metadata), {
            headers: {
              "content-type": options.authorizationMetadataContentType,
            },
          });
        }
        return Response.json(metadata);
      }
      if (url.pathname === "/authorize") {
        authorizationRequests += 1;
        authorizations.push({ clientId: url.searchParams.get("client_id"), redirectUri: url.searchParams.get("redirect_uri") });
        expect(url.searchParams.get("resource")).toBe(new URL(resource).href);
        expect(url.searchParams.get("code_challenge_method")).toBe("S256");
        expectedChallenge = url.searchParams.get("code_challenge") ?? "";
        expectedScope = url.searchParams.get("scope") ?? "";
        requestedScope = expectedScope;
        const redirect = new URL(url.searchParams.get("redirect_uri")!);
        redirect.searchParams.set("code", "fixture-code");
        redirect.searchParams.set(
          "state",
          url.searchParams.get("state")!,
        );
        redirect.searchParams.set(
          "iss",
          origin,
        );
        return Response.redirect(redirect, 302);
      }
      if (url.pathname === "/token") {
        const form = new URLSearchParams(body);
        expect(form.get("resource")).toBe(new URL(resource).href);
        if (form.get("grant_type") === "refresh_token") {
          refreshes += 1;
          if (refreshes === 1) firstRefreshStartedAt = Date.now();
          refreshClientIds.push(form.get("client_id"));
          if (refreshHold) {
            const hold = refreshHold;
            refreshHold = null;
            hold.arrived();
            await hold.released;
          }
          const rule = options.singleUseRefresh;
          if (rule) {
            const sent = form.get("refresh_token") ?? "";
            if (sent !== "" && sent === chain.current) {
              chain.issued += 1;
              const answer = {
                access_token: `${ACCESS_REFRESHED}-${chain.issued}`,
                refresh_token: `${REFRESH_ROTATED}-${chain.issued}`,
                token_type: "Bearer",
                scope: "tools.read offline_access",
                expires_in: 3600,
              };
              Object.assign(chain, { current: answer.refresh_token, retired: sent, retiredAt: Date.now(), retiredAnswer: answer });
              validTokens.add(answer.access_token);
              if (options.refreshDelayMs) await Bun.sleep(options.refreshDelayMs);
              return Response.json(answer);
            }
            if (sent === chain.retired && Date.now() - chain.retiredAt <= rule.graceMs) return Response.json(chain.retiredAnswer);
            replays += 1;
            if (rule.revokeOnReplay) {
              chain.current = "";
              validTokens.clear();
            }
            return Response.json({ error: "invalid_grant" }, { status: 400 });
          }
          // A refused refresh is refused whichever token it presents.
          if (!options.rejectRefresh) expect(form.get("refresh_token")).toBe(options.rotateAuthorizationToken ? REFRESH_ROTATED : REFRESH_INITIAL);
          if (options.stallRefresh && refreshes === 1) {
            return new Response(
              new ReadableStream({
                cancel() {
                  refreshCancellations += 1;
                },
              }),
              { headers: { "content-type": "application/json" } },
            );
          }
          if (options.rejectRefresh) {
            return Response.json(
              { error: "invalid_grant" },
              { status: 400 },
            );
          }
          if (options.refreshAnswer) return configured(options.refreshAnswer);
          return tokenAnswer({
            access_token: ACCESS_REFRESHED,
            refresh_token: REFRESH_ROTATED,
            token_type: "Bearer",
            scope: "tools.read offline_access",
            expires_in: 3600,
          });
        }
        tokenExchanges += 1;
        codeExchanges.push({ clientId: form.get("client_id"), clientSecret: form.get("client_secret"), authorization: request.headers.get("authorization") });
        if (options.codeBarrierStartedPath && options.codeBarrierReleasePath) {
          writeFileSync(options.codeBarrierStartedPath, "code-started");
          if (!await waitForFile(options.codeBarrierReleasePath, 10_000, stopBarrierWaits.signal).catch(() => false)) {
            return Response.json({ error: "code barrier timed out" }, { status: 504 });
          }
        }
        // Only a server playing Slack's bridge gets fx.sh's redirect; another
        // server that names fx's Slack app signs in on its own.
        if (options.slackBridgeClientId && form.get("client_id") === FX_SLACK_CLIENT_ID) {
          if (options.slackLocalhostRedirect) expect(form.get("redirect_uri")).toMatch(/^http:\/\/localhost:\d+\/callback$/);
          else expect(form.get("redirect_uri")).toBe("https://fx.sh/api/slack/oauth/callback");
          expect(form.get("client_secret")).toBeNull();
        }
        if (options.rejectCodeExchange) return Response.json({ error: "invalid_grant" }, { status: 400 });
        if (options.codeExchangeAnswer) return configured(options.codeExchangeAnswer);
        expect(form.get("grant_type")).toBe("authorization_code");
        expect(form.get("code")).toBe("fixture-code");
        const verifier = form.get("code_verifier") ?? "";
        const actualChallenge = createHash("sha256")
          .update(verifier)
          .digest("base64url");
        expect(actualChallenge).toBe(expectedChallenge);
        return tokenAnswer({
          access_token: (options.rotateAuthorizationToken
            ? ACCESS_REFRESHED
            : ACCESS_INITIAL) + (options.accessTokenSuffix ?? ""),
          ...(options.noRefreshToken
            ? {}
            : { refresh_token: options.rotateAuthorizationToken ? REFRESH_ROTATED : REFRESH_INITIAL }),
          token_type: "Bearer",
          ...(options.omitScopes ? {} : { scope: expectedScope }),
          expires_in: 3600,
        });
      }
      if (url.pathname === "/revoke") {
        revocations += 1;
        for (const wake of revocationWaiters.splice(0)) wake();
        if (options.revokeDelayMs) await Bun.sleep(options.revokeDelayMs);
        return new Response("", { status: options.revokeStatus ?? 200 });
      }
      if (url.pathname === "/register" && options.registration && request.method === "POST") {
        registrations += 1;
        if (options.refuseRegistration) return Response.json({ error: "invalid_client_metadata" }, { status: 400 });
        const asked = JSON.parse(body) as { redirect_uris?: string[] };
        if (options.registrationMethodJson !== undefined) {
          const redirects = JSON.stringify(asked.redirect_uris ?? []);
          return new Response(`{"client_id":"fx-mcp-auth-test","token_endpoint_auth_method":${options.registrationMethodJson},"redirect_uris":${redirects}}`, {
            status: 201,
            headers: { "content-type": "application/json" },
          });
        }
        return Response.json({ client_id: "fx-mcp-auth-test", token_endpoint_auth_method: "none", redirect_uris: asked.redirect_uris ?? [] }, { status: 201 });
      }
      return new Response("not found", { status: 404 });
    },
  });

  return {
    resource: `http://127.0.0.1:${server.port}${metadataResourcePath}`,
    url: `http://127.0.0.1:${server.port}/mcp`,
    requests,
    /** The access tokens the server takes; a test may withdraw them. */
    validTokens,
    /** Holds the next request to the MCP server whose body holds `match` before it is answered: `arrived` resolves once it comes in, and its answer goes out at `release()`. */
    holdNextServerRequest(match: string) {
      let arrived = () => {};
      let release = () => {};
      const came = new Promise<void>((resolve) => { arrived = resolve; });
      const released = new Promise<void>((resolve) => { release = resolve; });
      serverHold = { match, arrived, released };
      return { arrived: came, release };
    },
    /** Holds the answer to the next refresh: `arrived` resolves once it comes in, and the answer goes out at `release()`. */
    holdNextRefresh() {
      let arrived = () => {};
      let release = () => {};
      const came = new Promise<void>((resolve) => { arrived = resolve; });
      const released = new Promise<void>((resolve) => { release = resolve; });
      refreshHold = { arrived, released };
      return { arrived: came, release };
    },
    /** Takes the MCP server down, or brings it back: while down, a request in a session gets 404 and any other 503. */
    setDown(on: boolean) {
      down = on;
    },
    /** From now on, a valid token gets a 403 asking for `scope` too; null stops it. */
    askForMoreScopes(scope: string | null) {
      moreScopes = scope;
    },
    /** Holds the next tool call before it is answered: `arrived` resolves once it comes in, and its answer goes out at `release()`. */
    holdNextToolCall() {
      let arrived = () => {};
      let release = () => {};
      const came = new Promise<void>((resolve) => { arrived = resolve; });
      const released = new Promise<void>((resolve) => { release = resolve; });
      callHold = { arrived, released };
      return { arrived: came, release };
    },
    get authorizationRequests() {
      return authorizationRequests;
    },
    get tokenExchanges() {
      return tokenExchanges;
    },
    get registrations() {
      return registrations;
    },
    authorizations,
    codeExchanges,
    refreshClientIds,
    /** The `scope` of the last authorization request, or null before one. */
    get requestedScope() {
      return requestedScope;
    },
    get refreshes() {
      return refreshes;
    },
    get firstRefreshStartedAt() {
      return firstRefreshStartedAt;
    },
    /** Refreshes with a retired refresh token, past its grace. */
    get replays() {
      return replays;
    },
    get refreshCancellations() {
      return refreshCancellations;
    },
    get revocations() {
      return revocations;
    },
    /** Resolves once a revocation request has arrived, before it is answered. */
    revocationArrived(): Promise<void> {
      if (revocations > 0) return Promise.resolve();
      return new Promise((resolve) => revocationWaiters.push(resolve));
    },
    get protectedToolCalls() {
      return protectedToolCalls;
    },
    stop() {
      stopBarrierWaits.abort();
      server.stop(true);
    },
  };
}

function createRoot(
  activeAuth: AuthFixture,
  configureOauth = true,
  transport: "http" | "sse" = "http",
  serverUrl = activeAuth.url,
  followAuthorization = true,
  clientId = "fx-mcp-auth-test",
  startupMs = 5_000,
) {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-auth-")));
  cleanupRoots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const bin = join(root, "bin");
  const trace = join(root, "trace.log");
  const openLog = join(root, "open.log");
  const callbackLog = join(root, "callback.html");
  const stderr = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(bin, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({}),
  );
  writeFileSync(
    join(home, ".fx", "mcp.json"),
    JSON.stringify({
      mcp: {
        fixture: {
          type: transport,
          url: serverUrl,
          ...(configureOauth
            ? {
                oauth: {
                  client_id: clientId,
                  scopes: ["tools.read"],
                },
              }
            : {}),
          startup_timeout_ms: startupMs,
        },
      },
    }),
  );
  const follow = followAuthorization
    ? `nohup curl --location --silent --show-error "$1" > '${callbackLog}' 2>/dev/null &\n`
    : "";
  const opener =
    `#!/bin/sh\nprintf '%s\\n' "$1" > '${openLog}'\n${follow}exit 0\n`;
  for (const name of ["open", "xdg-open"]) {
    const path = join(bin, name);
    writeFileSync(path, opener);
    chmodSync(path, 0o700);
  }
  return { root, home, workspace, bin, trace, openLog, callbackLog, stderr };
}

function moveAuthFixtureToWorkspace(root: ReturnType<typeof createRoot>): void {
  const profilePath = join(root.home, ".fx", "mcp.json");
  const profile = JSON.parse(readFileSync(profilePath, "utf8"));
  writeFileSync(
    join(root.workspace, ".mcp.json"),
    JSON.stringify({ mcpServers: { fixture: profile.mcp.fixture } }),
  );
  writeFileSync(profilePath, JSON.stringify({ mcp: {} }));
}

function baseEnv(root: ReturnType<typeof createRoot>) {
  return {
    HOME: root.home,
    PATH: `${root.bin}${delimiter}${process.env.PATH ?? ""}`,
    AI_GATEWAY_API_KEY: "fake-mcp-auth-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "auto",
    FX_MODEL: MODEL,
    FX_TRACE_LOG: root.trace,
    FX_TRACE_SCOPES: "mcp,core",
  };
}

/** fx exited 0. When it didn't, the failure shows what it printed. */
function expectExit0(result: { code: number; stdout: string; stderr: string }): void {
  expect({ code: result.code, stdout: result.stdout, stderr: result.stderr }).toMatchObject({ code: 0 });
}

function seedExpiredCredentials(
  root: ReturnType<typeof createRoot>,
  activeAuth: AuthFixture,
  expiresAtMs = 0,
) {
  const endpoint = activeAuth.url;
  const origin = new URL(endpoint).origin;
  const directory = join(root.home, ".fx", "mcp-credentials");
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const path = join(directory, "credentials.json");
  writeFileSync(
    path,
    JSON.stringify({
      version: 1,
      credentials: [{
        server_identity: "fixture",
        endpoint,
        resource: new URL(activeAuth.resource).href,
        issuer: origin,
        client_id: "fx-mcp-auth-test",
        client_secret: null,
        access_token: ACCESS_INITIAL,
        refresh_token: REFRESH_INITIAL,
        scope: "tools.read offline_access",
        token_type: "Bearer",
        token_endpoint_auth_method: "none",
        expires_at_ms: expiresAtMs,
        authorization_endpoint: `${origin}/authorize`,
        token_endpoint: `${origin}/token`,
        revocation_endpoint: `${origin}/revoke`,
      }],
    }),
    { mode: 0o600 },
  );
  chmodSync(path, 0o600);
  return path;
}

/**
 * Holds fx's MCP credential store lock from another process, as a busy fx would, for
 * `seconds`; resolves once it is held.
 */
async function holdStoreLock(root: ReturnType<typeof createRoot>, seconds: number) {
  const path = join(root.home, ".fx", "mcp-credentials", "credentials-v3.lock");
  const holder = Bun.spawn(["perl", "-e", 'use Fcntl qw(:flock); open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die; $| = 1; print "held\n"; sleep $ARGV[1];', path, String(seconds)], { stdout: "pipe" });
  const reader = holder.stdout.getReader();
  const { value } = await reader.read();
  expect(new TextDecoder().decode(value)).toBe("held\n");
  return holder;
}

/** A login in fx's MCP credential store (FX_DISABLE_KEYCHAIN), as fx saves it. */
function seedV2Credential(root: ReturnType<typeof createRoot>, activeAuth: AuthFixture, fields: Record<string, unknown> = {}) {
  const origin = new URL(activeAuth.url).origin;
  const directory = join(root.home, ".fx", "mcp-credentials");
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const credential = JSON.stringify({
    access: ACCESS_INITIAL, refresh: REFRESH_INITIAL, expires_at_ms: null, skew_ms: 30_000,
    token_endpoint: `${origin}/token`, revocation_endpoint: `${origin}/revoke`,
    resource: new URL(activeAuth.resource).href, client_id: "fx-mcp-auth-test", client_secret: null, method: "none", ...fields,
  });
  const path = join(directory, "credentials-v3.json");
  writeFileSync(path, JSON.stringify({ version: 1, servers: [{ name: "fixture", url: activeAuth.url, credential }] }), { mode: 0o600 });
  return path;
}

/**
 * The MCP credential store's Keychain item for a throwaway account, through
 * the same Security calls fx's osascript helper makes, so no other program
 * needs Keychain access to it. `op` is "load" (the item's text, "" when
 * there is none) or "delete".
 */
const MCP_KEYCHAIN_SERVICE = "FX_MCP_OAUTH_CREDENTIALS_V3";
const MCP_KEYCHAIN_ACCOUNT_PREFIX = "fx-e2e-mcp-lock-";
const MCP_KEYCHAIN_SCRIPT = `
ObjC.import("Security");
ObjC.import("Foundation");
const object = (value) => ObjC.castRefToObject(value);
function run(argv) {
  const query = $.NSMutableDictionary.alloc.init;
  query.setObjectForKey(object($.kSecClassGenericPassword), object($.kSecClass));
  query.setObjectForKey($(argv[1]), object($.kSecAttrAccount));
  query.setObjectForKey($(argv[2]), object($.kSecAttrService));
  if (argv[0] === "delete") {
    const status = $.SecItemDelete(query);
    if (status !== 0 && status !== -25300) throw new Error("keychain status=" + status);
    return "";
  }
  query.setObjectForKey($.NSNumber.numberWithBool(true), object($.kSecReturnData));
  query.setObjectForKey(object($.kSecMatchLimitOne), object($.kSecMatchLimit));
  const result = Ref();
  const status = $.SecItemCopyMatching(query, result);
  if (status === -25300) return "";
  if (status !== 0) throw new Error("keychain status=" + status);
  return $.NSString.alloc.initWithDataEncoding(ObjC.castRefToObject(result[0]), $.NSUTF8StringEncoding).js;
}`;

function mcpKeychainItem(op: "load" | "delete", account: string, home: string): string {
  if (!account.startsWith(MCP_KEYCHAIN_ACCOUNT_PREFIX)) throw new Error("refusing to touch a non-test MCP Keychain account");
  const result = spawnSync("/usr/bin/osascript", ["-l", "JavaScript", "-e", MCP_KEYCHAIN_SCRIPT, op, account, MCP_KEYCHAIN_SERVICE], {
    encoding: "utf8",
    env: { ...process.env, HOME: home, USER: account },
  });
  if (result.status !== 0) {
    const cause =
      result.stderr?.trim() ||
      result.error?.message ||
      (result.signal ? `killed by ${result.signal}` : `exit status ${result.status}`);
    throw new Error(`MCP Keychain ${op} failed: ${cause}`);
  }
  return result.stdout.trim();
}

/**
 * Pauses the first Keychain read fx makes for `account` from now on, as a
 * slow Keychain does; resolves with its pid, or null if none starts in 15 s.
 */
function pauseNextKeychainRead(account: string): { pid: Promise<number | null>; stop: () => void } {
  const watcher = Bun.spawn(["/bin/sh", "-c", `while :; do p=$(pgrep -f "load ${account} ${MCP_KEYCHAIN_SERVICE}" | head -1); if [ -n "$p" ]; then kill -STOP "$p"; echo "$p"; exit 0; fi; done`], { stdout: "pipe" });
  const pid = Promise.race([new Response(watcher.stdout).text(), Bun.sleep(15_000).then(() => "")]).then((out) => Number(out.trim()) || null);
  return { pid, stop: () => { try { watcher.kill(); } catch {} } };
}

function releaseProcess(pid: number | null) {
  if (pid) try { process.kill(pid, "SIGCONT"); } catch {}
}

function startToolGateway() {
  return startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: { text: "authenticated" } }),
    fakeGatewayFinalText("Authenticated MCP call complete."),
  ], {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

/// Holds the call to the protected tool until `callAt`, a wall-clock time in ms.
function startDelayedToolGateway(callAt: number, finalText: string) {
  return startFakeGateway([
    fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
    async () => {
      await Bun.sleep(Math.max(0, callAt - Date.now()));
      return fakeGatewayToolCall("call_mcp", "toolbox", { run: TOOL_NAME, arguments: {
        text: "authenticated",
      } });
    },
    fakeGatewayFinalText(finalText),
  ], {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

/// Holds the first call to the protected tool until `callAt()`, a wall-clock
/// time in ms.
function startRefreshRecoveryGateway(callAt: () => number) {
  return startFakeGateway([
    fakeGatewayToolCall("select_cancel", "toolbox", { open: TOOL_NAME }),
    async () => {
      await Bun.sleep(Math.max(0, callAt() - Date.now()));
      return fakeGatewayToolCall("call_cancel", "toolbox", { run: TOOL_NAME, arguments: {
        text: "cancelled",
      } });
    },
    fakeGatewayToolCall("select_retry", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_retry", "toolbox", { run: TOOL_NAME, arguments: {
      text: "retried",
    } }),
    fakeGatewayFinalText("Retry ended."),
    fakeGatewayToolCall("select_recovery", "toolbox", { open: TOOL_NAME }),
    fakeGatewayToolCall("call_recovery", "toolbox", { run: TOOL_NAME, arguments: {
      text: "recovered",
    } }),
    fakeGatewayFinalText("Refresh recovery complete."),
  ], {
    models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
  });
}

function collectRegularFiles(root: string): string[] {
  const files: string[] = [];
  for (const entry of readdirSync(root)) {
    const path = join(root, entry);
    const stat = statSync(path);
    if (stat.isDirectory()) {
      files.push(...collectRegularFiles(path));
    } else if (stat.isFile()) {
      files.push(path);
    }
  }
  return files;
}

function toolResultText(
  body: string,
  toolCallId: string,
  outputType: "text" | "error-text" = "text",
): string {
  const request = JSON.parse(body) as {
    prompt?: Array<{ content?: Array<Record<string, unknown>> }>;
  };
  const result = (request.prompt ?? [])
    .flatMap((message) => message.content ?? [])
    .find((part) =>
      part.type === "tool-result" && part.toolCallId === toolCallId
    );
  if (!result) throw new Error(`Missing tool result for ${toolCallId}`);
  const output = result.output as Record<string, unknown>;
  if (output.type !== outputType || typeof output.value !== "string") {
    throw new Error(`Invalid tool result for ${toolCallId}`);
  }
  return output.value;
}

describe("MCP login", () => {
  test(
    "fx ask isolates failed-server authentication from healthy tool search",
    async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url);
      const root = createRoot(auth);
      writeFileSync(
        join(root.home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            linear: {
              type: "http",
              url: upstream.url,
              startup_timeout_ms: 5_000,
              operation_timeout_ms: 5_000,
            },
            slack: {
              type: "http",
              url: auth.url,
              oauth: {
                client_id: "fx-mcp-auth-test",
                scopes: ["tools.read"],
              },
              startup_timeout_ms: 5_000,
              operation_timeout_ms: 5_000,
            },
          },
        }),
      );
      gateway = startFakeGateway([
        fakeGatewayToolCall("search_exact", "toolbox", { search: "Please use mcp_linear_echo for this request" }),
        fakeGatewayToolCall("search_noisy", "toolbox", { search: "linear issue" }),
        fakeGatewayToolCall("search_auth_collision", "toolbox", { search: "slack data" }),
        fakeGatewayToolCall("search_targeted", "toolbox", { search: "authenticate slack now" }),
        fakeGatewayToolCall("search_healthy", "toolbox", { search: "linear echo" }),
        fakeGatewayFinalText("MCP search isolation observed."),
      ], {
        models: [{ id: MODEL, type: "language", tags: ["tool-use"] }],
      });

      const result = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Exercise mixed MCP search."],
        {
          cwd: root.workspace,
          env: {
            ...baseEnv(root),
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          },
          timeoutMs: 20_000,
        },
      );

      expect(result.code).toBe(0);
      const finalBody = gateway.requests.at(-1)?.body ?? "";
      const exact = toolResultText(finalBody, "search_exact");
      expect(exact).toContain("mcp_linear_echo");
      expect(exact).not.toContain("authentication_required");
      const noisy = toolResultText(finalBody, "search_noisy");
      expect(noisy).toContain("mcp_linear_echo");
      expect(noisy).not.toContain("authentication_required");
      const collision = toolResultText(finalBody, "search_auth_collision");
      expect(collision).toContain("authentication_required");
      expect(collision).toContain('\"server\":\"slack\"');
      expect(collision).not.toContain("mcp_linear_echo");
      const targeted = toolResultText(finalBody, "search_targeted");
      expect(targeted).toContain("authentication_required");
      expect(targeted).toContain('\"server\":\"slack\"');
      expect(toolResultText(finalBody, "search_healthy")).toContain(
        "mcp_linear_echo",
      );
      expect(auth.authorizationRequests).toBe(0);
    },
    30_000,
  );

  // Without a display (Linux with no DISPLAY, an SSH session, or
  // FX_NO_OPEN_BROWSER) fx offers paste-back instead of opening a browser.
  // `DEFAULT_UNSET_ENV_KEYS` clears ambient SSH variables; these tests drive
  // the fake browser, so they also declare a display and clear FX_NO_OPEN_BROWSER.
  const v2Env = (root: ReturnType<typeof createRoot>) => ({
    ...baseEnv(root),
    FX_DISABLE_KEYCHAIN: "1",
    DISPLAY: ":0",
    FX_NO_OPEN_BROWSER: undefined,
  });
  /** The first server's `status` and `login` in `fx mcp list --json`: `["idle", "saved"]` for one that holds a saved login. */
  const statusOf = async (root: ReturnType<typeof createRoot>) => {
    const list = await runFx(["mcp", "list", "--json"], { cwd: root.workspace, env: v2Env(root) });
    expect(list.code).toBe(0);
    const server = JSON.parse(list.stdout).servers[0];
    return [server.status, server.login];
  };
  // What the model is told to ask for depends on where the user is.
  const searchNeedingLogin = () => startFakeGateway([
    fakeGatewayToolCall("search_auth", "toolbox", { search: "fixture", server: "fixture" }),
    fakeGatewayFinalText("Sign in first."),
  ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });

  test("fx ask tells the model the user signs in with fx mcp login in a terminal", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    gateway = searchNeedingLogin();
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Find the protected MCP tool."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 20_000,
    });
    expect(result.code).toBe(0);
    expect(gateway.requests[1]?.body).toContain("Run fx mcp login fixture in a terminal, then search again.");
    expect(auth.authorizationRequests).toBe(0);
  }, 30_000);

  test("an open search that matches nothing names the servers it couldn't look in, and why", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const profile = join(root.home, ".fx", "mcp.json");
    const config = JSON.parse(readFileSync(profile, "utf8"));
    config.mcp.broken = { type: "local", command: ["false"], startup_timeout_ms: 5_000 };
    writeFileSync(profile, JSON.stringify(config));
    gateway = startFakeGateway([
      fakeGatewayToolCall("search_open", "toolbox", { search: "weather forecast" }),
      fakeGatewayFinalText("Nothing found."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "What's the weather?"], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const told = toolResultText(gateway.requests[1]?.body ?? "", "search_open");
    expect(told).toContain('"state":"no_match"');
    expect(told).toContain('"mcp_unavailable":[');
    expect(told).toContain("\"MCP server 'fixture' needs a login. Ask the user to run fx mcp login fixture in a terminal, then try again.\"");
    expect(told).toContain("\"MCP server 'broken' is unavailable: ");
    expect(auth.authorizationRequests).toBe(0);
  }, 45_000);

  // A deny rule names the tool, but the server's list is not loaded until the
  // user signs in, so open answers why, in the same words in every mode: full
  // access ignores the rule and the login text is not a rule's doing.
  test("a tool of a server that needs a login says so in the same words in full access and in auto, with a deny rule on it", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const settingsPath = join(root.home, ".fx", "settings.json");
    const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
    writeFileSync(settingsPath, JSON.stringify({ ...settings, permission: { [TOOL_NAME]: "deny" } }));
    const told: Record<string, string> = {};
    for (const mode of ["--auto", "--full-access"]) {
      gateway = startFakeGateway([
        fakeGatewayToolCall("open_login", "toolbox", { open: TOOL_NAME }),
        fakeGatewayFinalText("Sign in first."),
      ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
      const result = await runFx(["ask", "--json", mode, "--no-save", "Open the protected tool."], {
        cwd: root.workspace,
        env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
        timeoutMs: 20_000,
      });
      expect(result.code).toBe(0);
      told[mode] = toolResultText(gateway.requests[1]?.body ?? "", "open_login", "error-text");
      gateway.stop();
      gateway = null;
    }
    expect(told["--auto"]).toContain("needs a login");
    expect(told["--full-access"]).toBe(told["--auto"]);
    expect(auth.authorizationRequests).toBe(0);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("the shell tells the model the user signs in with /mcp login", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    gateway = searchNeedingLogin();
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 120,
      height: 40,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Find the protected MCP tool.");
    await tui.waitForText("Sign in first.", 20_000);
    const told = gateway.requests[1]?.body ?? "";
    expect(told).toContain("Run /mcp login fixture, then search again.");
    expect(told).not.toContain("fx mcp login fixture in a terminal");
    expect(auth.authorizationRequests).toBe(0);
  }, 45_000);

  test("fx mcp login signs in through the browser, and logout signs out", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { revokeDelayMs: 500 });
    const root = createRoot(auth);
    const env = v2Env(root);
    expect(await statusOf(root)).toEqual(["idle", null]);

    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(login.stdout).toContain("Approve in your browser.");
    expect(login.stdout).toContain("Signed in to fixture.");
    const opened = new URL(readFileSync(root.openLog, "utf8").trim());
    expect(opened.pathname).toBe("/authorize");
    expect(new URL(opened.searchParams.get("redirect_uri")!).hostname).toBe("127.0.0.1");
    expect(auth.tokenExchanges).toBe(1);
    expect(login.stdout).not.toContain(ACCESS_INITIAL);
    expect(await statusOf(root)).toEqual(["idle", "saved"]);

    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.stderr).toBe("");
    expectExit0(show);
    expect(show.stdout).toMatch(/status +ready/);
    expect(show.stdout).not.toContain(ACCESS_INITIAL);

    const logoutStart = Date.now();
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    const logoutMs = Date.now() - logoutStart;
    expect(logout.code).toBe(0);
    expect(logout.stdout).toBe("Signed out of fixture.\n");
    // The refresh token is revoked, and fx waits for the answer before it
    // exits: hanging up loses the revocation on a real network.
    expect(auth.revocations).toBe(1);
    expect(logoutMs).toBeGreaterThanOrEqual(500);
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 60_000);

  // Before, a logout that sent no revocation, as for a server whose
  // authorization server takes none, still said only "Signed out", though
  // the tokens kept working there.
  test("a logout that can't revoke the login at its server says the tokens stay valid", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    seedV2Credential(root, auth, { revocation_endpoint: null });
    expect(await statusOf(root)).toEqual(["idle", "saved"]);

    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(logout.stdout).toBe("Signed out of fixture here, but the login wasn't revoked at its server, so its tokens stay valid until they expire.\n");
    expect(logout.stderr).toBe("");
    expect(logout.code).toBe(0);
    expect(auth.revocations).toBe(0);
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 60_000);

  test("a saved login whose server name, address or credential is a list of bytes is never read, and the store stays", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const path = seedV2Credential(root, auth);
    expect(await statusOf(root)).toEqual(["idle", "saved"]);
    const saved = readFileSync(path, "utf8");
    const store = JSON.parse(saved);
    // Each as an array of its bytes, which fx never writes.
    for (const key of ["name", "url", "credential"]) {
      const server = store.servers[0];
      const damaged = JSON.stringify({ ...store, servers: [{ ...server, [key]: [...Buffer.from(server[key])] }] });
      writeFileSync(path, damaged, { mode: 0o600 });
      // fx reads no login there, and never writes over a store it can't read.
      expect(await statusOf(root)).toEqual(["idle", null]);
      expect(readFileSync(path, "utf8")).toBe(damaged);
    }
    writeFileSync(path, saved, { mode: 0o600 });
    expect(await statusOf(root)).toEqual(["idle", "saved"]);
  }, 60_000);

  // A revocation the server refused, or didn't answer before fx stopped
  // waiting, may have left the tokens working there. Before, fx forgot them
  // and never tried again; now it keeps them to revoke later.
  const unconfirmedLogout =
    "Signed out of fixture here, but its server didn't confirm the revocation, so its tokens may stay valid for now. fx will try again later.\n";
  const keptSignOuts = (root: { home: string }) => join(root.home, ".fx", "mcp-revocations.json");
  const revokedTokens = (fixture: AuthFixture) =>
    fixture.requests.filter((request) => request.path === "/revoke").map((request) => new URLSearchParams(request.body).get("token"));

  for (const [what, options] of [
    ["refuses", { revokeStatus: 503 }],
    ["doesn't answer in time", { revokeDelayMs: 4_000 }],
  ] as const) {
    test(`a logout whose revocation the server ${what} keeps it to try again later`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, options);
      const root = createRoot(auth);
      seedV2Credential(root, auth);
      const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expect(logout.stdout).toBe(unconfirmedLogout);
      expect(logout.stderr).toBe("");
      expect(logout.code).toBe(0);
      expect(auth.revocations).toBe(1);
      expect(await statusOf(root)).toEqual(["idle", null]);
      // Kept in a private file, with the refresh token the revocation sent.
      expect(statSync(keptSignOuts(root)).mode & 0o777).toBe(0o600);
      expect(readFileSync(keptSignOuts(root), "utf8")).toContain(`"refresh_token":"${REFRESH_INITIAL}"`);
    }, 60_000);
  }

  test("a logout whose revocation can't reach the server keeps it to try again later", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    // A port that was just listening and is now closed refuses the connection.
    const closed = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response(null) });
    const revokeUrl = `http://127.0.0.1:${closed.port}/revoke`;
    closed.stop(true);
    seedV2Credential(root, auth, { revocation_endpoint: revokeUrl });
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(logout.stdout).toBe(unconfirmedLogout);
    expect(logout.stderr).toBe("");
    expect(logout.code).toBe(0);
    expect(auth.revocations).toBe(0);
    expect(await statusOf(root)).toEqual(["idle", null]);
    expect(existsSync(keptSignOuts(root))).toBe(true);
  }, 60_000);

  test("the next fx mcp logout revokes a sign-out its server didn't confirm, and forgets it", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { revokeStatus?: number } = { revokeStatus: 503 };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const env = v2Env(root);
    const first = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(first.stdout).toBe(unconfirmedLogout);
    // The logout's own retry leaves the sign-out it just kept to itself.
    expect(auth.revocations).toBe(1);
    expect(existsSync(keptSignOuts(root))).toBe(true);

    // The server works again. The next logout has nothing of its own to
    // sign out of, and sends the kept revocation.
    delete options.revokeStatus;
    const second = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(second.stdout).toBe("fixture wasn't signed in.\n");
    expect(second.stderr).toBe("");
    expect(second.code).toBe(0);
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    expect(existsSync(keptSignOuts(root))).toBe(false);

    // Nothing is kept, so a third sends nothing.
    const third = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expectExit0(third);
    expect(auth.revocations).toBe(2);
  }, 60_000);

  // Before, a shell's `/mcp logout` whose revocation the server refused held
  // the kept sign-out's lease for its whole send budget, so every other fx's
  // retry left it while the shell stayed open.
  test.skipIf(!tmuxAvailable())("a sign-out a shell's logout kept is sent by another fx's logout while the shell stays open", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { revokeStatus?: number } = { revokeStatus: 503 };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 110, height: 34,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp logout fixture");
    await tui.waitForText("fx will try again later.", 15_000);
    expect(auth.revocations).toBe(1);
    expect(existsSync(keptSignOuts(root))).toBe(true);

    // The server works again, and the shell stays open.
    delete options.revokeStatus;
    const other = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(other.stdout).toBe("fixture wasn't signed in.\n");
    expect(other.stderr).toBe("");
    expect(other.code).toBe(0);
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    expect(existsSync(keptSignOuts(root))).toBe(false);
  }, 60_000);

  // A shell's `/mcp logout` stops waiting for its revocation when the shell's
  // MCP host closes (`Runtime.logout` takes the host's close as its cancel), so
  // quitting during that wait neither stalls nor loses the revocation.
  test.skipIf(!tmuxAvailable())("a shell that quits while its /mcp logout waits for the revocation exits at once, and the next logout sends the kept revocation", async () => {
    upstream = startModernMcpHttpFixture("json");
    // Much longer than the 2 s a logout waits for its revocation's answer.
    const options: { revokeDelayMs?: number } = { revokeDelayMs: 30_000 };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 110, height: 34,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp logout fixture");
    await auth.revocationArrived();
    const revocationSeenAt = Date.now();
    expect(auth.revocations).toBe(1);

    await tui.sendText("/quit");
    expect(await tui.waitForSessionEnd(15_000)).toBe(true);
    const exitedAfterMs = Date.now() - revocationSeenAt;
    expect(tui.recordedExitStatus()).toBe(0);
    // Before the logout's own 2 s wait for the answer would have ended.
    expect(exitedAfterMs).toBeLessThan(2_000);

    // Signed out, and the revocation kept with the refresh token it sent.
    expect(await statusOf(root)).toEqual(["idle", null]);
    expect(readFileSync(keptSignOuts(root), "utf8")).toContain(`"refresh_token":"${REFRESH_INITIAL}"`);

    // The server answers again: the next logout sends the kept revocation and forgets it.
    delete options.revokeDelayMs;
    const next = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(next.stdout).toBe("fixture wasn't signed in.\n");
    expect(next.stderr).toBe("");
    expect(next.code).toBe(0);
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    expect(existsSync(keptSignOuts(root))).toBe(false);
  }, 60_000);

  // A logout of a server that is up removes the names of its tools, and fx must not write them back at once from the
  // list the server still holds, or the next launch names the signed-out account's tools.
  test.skipIf(!tmuxAvailable())("a shell's /mcp logout of a server that is up removes the names of its tools, and they stay removed", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const savedDir = join(root.home, ".fx", "mcp-tools");
    const savedFiles = () => (existsSync(savedDir) ? readdirSync(savedDir) : []);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText("ready · 1 tool", 15_000);
    expect(await waitForCondition(() => savedFiles().length === 1, 10_000)).toBe(true);

    await tui.sendText("/mcp logout fixture");
    await tui.waitForText("Signed out of fixture.", 15_000);
    expect(savedFiles()).toEqual([]);
    await tui.sendText("/quit");
    expect(await tui.waitForSessionEnd(15_000)).toBe(true);
    expect(savedFiles()).toEqual([]);
  }, 60_000);

  // RFC 7009 confirms a revocation with any 2xx. Before, the retry took only
  // a 200, so a server that answers 204 got the same kept sign-out again at
  // every later command.
  test("a kept sign-out its server confirms with a 204 is forgotten", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { revokeStatus?: number } = { revokeStatus: 503 };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const env = v2Env(root);
    const first = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(first.stdout).toBe(unconfirmedLogout);

    options.revokeStatus = 204;
    const second = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expectExit0(second);
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    expect(existsSync(keptSignOuts(root))).toBe(false);
    const third = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expectExit0(third);
    expect(auth.revocations).toBe(2);
  }, 60_000);

  test("a kept MCP sign-out record fx cannot read is reported once, at the next fx mcp logout", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    writeFileSync(keptSignOuts(root), "{invalid-json", { mode: 0o600 });
    chmodSync(keptSignOuts(root), 0o600);
    const env = v2Env(root);
    const first = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(first.stdout).toBe("fixture wasn't signed in.\n");
    expect(first.stderr).toBe(
      "fx: 1 earlier MCP sign-out was dropped before fx could revoke it; it may stay active until it expires.\n",
    );
    expect(first.code).toBe(0);
    expect(auth.revocations).toBe(0);
    expect(existsSync(keptSignOuts(root))).toBe(false);

    const second = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(second.stdout).toBe("fixture wasn't signed in.\n");
    expect(second.stderr).toBe("");
    expect(second.code).toBe(0);
  }, 60_000);

  // A terminal that hangs up ends the wait quietly with 129, as fx login does.
  test("fx mcp login exits 129 quietly when its terminal hangs up while it waits for the browser", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    // The fake browser follows the authorize URL unless told not to, and that approves the login at once. Skip it so the wait stays open.
    const root = createRoot(auth, true, "http", auth.url, false);
    const run = await runUntilTerminalHangsUp({
      fxBin: FX_BIN,
      argv: ["mcp", "login", "fixture"],
      cwd: root.workspace,
      env: fxChildEnv({ ...v2Env(root), FX_SOUND: "0" }),
      needle: "Approve in your browser.",
      stdin: "pty",
      holdMs: 1_500,
    });
    expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129, stderr: "" });
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 30_000);

  test("fx mcp login waiting for a pasted address exits 129 when its terminal hangs up, with /dev/null on stdin", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const run = await runUntilTerminalHangsUp({
      fxBin: FX_BIN,
      argv: ["mcp", "login", "fixture"],
      cwd: root.workspace,
      env: fxChildEnv({ ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_SOUND: "0" }),
      needle: "Then paste the address",
      stdin: "devnull",
    });
    expect(run).toMatchObject({ needleSeen: true, killed: false, status: 129, stderr: "" });
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 30_000);

  for (const stdin of ["devnull", "pipe"] as const) {
    test(`fx mcp login keeps waiting for a pasted address on a live terminal with ${stdin} on stdin`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url);
      const root = createRoot(auth);
      const run = await runUntilTerminalHangsUp({
        fxBin: FX_BIN,
        argv: ["mcp", "login", "fixture"],
        cwd: root.workspace,
        env: fxChildEnv({ ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_SOUND: "0" }),
        needle: "Then paste the address",
        stdin,
        holdMs: 1_500,
      });
      expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129, stderr: "" });
      expect(await statusOf(root)).toEqual(["idle", null]);
    }, 30_000);
  }

  test("fx mcp login waiting for a pasted address on a terminal stdin exits 129 when the terminal hangs up", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const run = await runUntilTerminalHangsUp({
      fxBin: FX_BIN,
      argv: ["mcp", "login", "fixture"],
      cwd: root.workspace,
      env: fxChildEnv({ ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_SOUND: "0" }),
      needle: "Then paste the address",
      stdin: "pty",
      holdMs: 1_500,
    });
    expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129, stderr: "" });
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 30_000);

  // `add` waits for the browser when it signs in, so a terminal that hangs up
  // there must end the add as quietly as `login` does, and keep the server.
  test("fx mcp add exits 129 quietly when its terminal hangs up while it waits for the browser", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { registration: true });
    const root = createRoot(auth, false, "http", auth.url, false);
    rmSync(join(root.home, ".fx", "mcp.json"));
    const run = await runUntilTerminalHangsUp({
      fxBin: FX_BIN,
      argv: ["mcp", "add", "fixture", auth.url],
      cwd: root.workspace,
      env: fxChildEnv({ ...baseEnv(root), DISPLAY: ":99", FX_SOUND: "0" }),
      needle: "Approve in your browser.",
      stdin: "pty",
      holdMs: 1_500,
    });
    expect(run).toMatchObject({ needleSeen: true, exitedWhileLive: false, killed: false, status: 129, stderr: "" });
    expect(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8")).toContain("fixture");
  }, 30_000);

  test("the next fx mcp login that signs in revokes a sign-out its server didn't confirm", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { revokeStatus?: number } = { revokeStatus: 503 };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const env = v2Env(root);
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(logout.stdout).toBe(unconfirmedLogout);
    expect(existsSync(keptSignOuts(root))).toBe(true);

    delete options.revokeStatus;
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(login.stdout).toContain("Signed in to fixture.");
    expect(auth.tokenExchanges).toBe(1);
    // After the sign-in, the kept revocation goes, and nothing stays kept.
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    expect(existsSync(keptSignOuts(root))).toBe(false);
    expect(await statusOf(root)).toEqual(["idle", "saved"]);
  }, 60_000);

  // The kept sign-outs go before the sign-in starts, as for fx login, so a
  // sign-in that then fails has still sent them.
  test("an fx mcp login sends the kept sign-outs before it signs in, also when the sign-in then fails", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { revokeStatus?: number; rejectCodeExchange?: boolean } = { revokeStatus: 503 };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const env = v2Env(root);
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(logout.stdout).toBe(unconfirmedLogout);

    delete options.revokeStatus;
    options.rejectCodeExchange = true;
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toContain("Couldn't sign in to fixture");
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    const paths = auth.requests.map((request) => request.path);
    expect(paths.lastIndexOf("/revoke")).toBeLessThan(paths.indexOf("/authorize"));
    expect(existsSync(keptSignOuts(root))).toBe(false);
  }, 60_000);

  test("fx mcp add sends the kept sign-outs before it signs in to the new server", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { revokeStatus?: number; registration: boolean } = { revokeStatus: 503, registration: true };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const env = v2Env(root);
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(logout.stdout).toBe(unconfirmedLogout);

    delete options.revokeStatus;
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));
    const added = await runFx(["mcp", "add", "web", auth.url], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(added.stderr).toBe("");
    expectExit0(added);
    expect(added.stdout).toEndWith("Signed in to web.\n");
    expect(revokedTokens(auth)).toEqual([REFRESH_INITIAL, REFRESH_INITIAL]);
    const paths = auth.requests.map((request) => request.path);
    expect(paths.lastIndexOf("/revoke")).toBeLessThan(paths.indexOf("/authorize"));
    expect(existsSync(keptSignOuts(root))).toBe(false);
  }, 90_000);

  test("a confirmed logout keeps nothing", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(logout.stdout).toBe("Signed out of fixture.\n");
    expect(auth.revocations).toBe(1);
    expect(existsSync(keptSignOuts(root))).toBe(false);
  }, 60_000);

  // `list` never connects: a login it finds saved is only saved, so it says that. A server fx connected, and
  // that took the login, is ready.
  test("fx mcp list says idle with a saved login for a server it hasn't started, and show says ready once it connected", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    seedV2Credential(root, auth);
    const list = await runFx(["mcp", "list"], { cwd: root.workspace, env });
    expect(list.code).toBe(0);
    expect(list.stdout).toMatch(/^fixture +~\/\.fx\/mcp\.json +http +idle · saved login$/m);
    expect(list.stdout).not.toContain("signed in");
    const listJson = await runFx(["mcp", "list", "--json"], { cwd: root.workspace, env });
    expect(listJson.code).toBe(0);
    expect(JSON.parse(listJson.stdout).servers).toHaveLength(1);
    expect(JSON.parse(listJson.stdout).servers[0]).toMatchObject({ name: "fixture", transport: "http", status: "idle", login: "saved", tools: null });
    expect(auth.protectedToolCalls).toBe(0);
    // The same saved login, once fx connected and the server accepted it.
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.code).toBe(0);
    expect(show.stdout).toMatch(/^ {2}status {5}ready · 1 tool$/m);
    expect(show.stdout).not.toContain("saved login");
    const showJson = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(JSON.parse(showJson.stdout)).toMatchObject({ name: "fixture", status: "ready", login: null });
  }, 60_000);

  test("fx mcp login says why the server refused the sign-in, in its words", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { rejectCodeExchange: true });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    // The token endpoint's own error, not the stage's name.
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
    // The one exchange, refused.
    expect(auth.tokenExchanges).toBe(1);
    expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
  }, 30_000);

  // A token endpoint may write `token_type` with a JSON escape, which is the same string. The
  // sign-in and the refresh both take it, and the type is still compared without regard to case.
  for (const spelling of ['"Be\\u0061rer"', '"\\u0062EARER"', '"\\u0075ser"']) {
    test(`fx mcp login signs in when the token endpoint writes token_type as ${spelling}`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { tokenTypeJson: spelling });
      const root = createRoot(auth);
      const env = v2Env(root);
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect(login.stderr).toBe("");
      expectExit0(login);
      expect(login.stdout).toContain("Signed in to fixture.");
      expect(await statusOf(root)).toEqual(["idle", "saved"]);
    }, 60_000);
  }

  test("a refresh whose answer writes token_type with a JSON escape keeps the login", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { tokenTypeJson: '"Be\\u0061rer"' });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(JSON.parse(show.stdout).status).toBe("ready");
    expect(auth.refreshes).toBe(1);
  }, 60_000);

  // An error code, and a registration's method, may be written with a JSON escape too.
  test("fx mcp login names the error code a token endpoint writes with an escape", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_\\u0067rant","error_description":"expired"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant: expired).\n");
    expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
  }, 60_000);

  test("fx mcp login shows no error code that an escape spells as a control character", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"bad\\u001b[31mcode"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (its token endpoint answered HTTP 400).\n");
    expect(login.stderr).not.toContain("\u001b");
  }, 60_000);

  test("fx mcp login shows no error words when the error code is empty, whatever the description says", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"","error_description":"empty code desc"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (its token endpoint answered HTTP 400).\n");
  }, 60_000);

  test("fx mcp login shows the error code alone when its description is empty", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":""}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
  }, 60_000);

  test("fx mcp login shows the error code alone when its description is a tab", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"\\t"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
  }, 60_000);

  test("fx mcp login shows the error code alone when its description is a CRLF", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"\\r\\n"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
  }, 60_000);

  test("fx mcp login shows the error code alone when its description is a vertical tab", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"\\u000b"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
  }, 60_000);

  test("fx mcp login shows the error code alone when its description is a dot", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"."}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
  }, 60_000);

  test("fx mcp login drops a vertical tab before the final dot of the description", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"expired\\u000b."}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant: expired).\n");
    for (const raw of ["\u000b", "\u000c"]) expect(login.stderr).not.toContain(raw);
  }, 60_000);

  test("fx mcp login drops a form feed before the final dot of the description", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"expired\\u000c."}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant: expired).\n");
    for (const raw of ["\u000b", "\u000c"]) expect(login.stderr).not.toContain(raw);
  }, 60_000);

  // The 300-byte cut covers the words with their error code, `invalid_grant: ` being 15 of them, so 284 letters
  // put the cut on the space after them.
  test("fx mcp login cuts a token description at a space within its 300 bytes, counting the error code", async () => {
    upstream = startModernMcpHttpFixture("json");
    const kept = "a".repeat(284);
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: { error: "invalid_grant", error_description: `${kept} ${"more ".repeat(20)}` } } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe(`Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant: ${kept}).\n`);
    for (const raw of ["\u000b", "\u000c"]) expect(login.stderr).not.toContain(raw);
  }, 60_000);

  test("fx mcp login shows an error code with a leading space as its words, without the space", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":" invalid_grant"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant).\n");
    for (const raw of ["\u000b", "\u000c"]) expect(login.stderr).not.toContain(raw);
  }, 60_000);

  test("fx mcp login names no error code that is only spaces, and says the HTTP status when a description follows", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"   ","error_description":"expired"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (its token endpoint answered HTTP 400).\n");
    expect(login.stderr).not.toMatch(/[\x00-\x09\x0b-\x1f\x7f]/);
  }, 60_000);

  test("fx mcp login drops the spaces after an error code and joins its description with no space before the colon", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant  ","error_description":"expired"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant: expired).\n");
    expect(login.stderr).not.toMatch(/[\x00-\x09\x0b-\x1f\x7f]/);
  }, 60_000);

  test("fx mcp login names no error code that is only spaces with no description, and says the HTTP status", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"   "}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (its token endpoint answered HTTP 400).\n");
    expect(login.stderr).not.toMatch(/[\x00-\x09\x0b-\x1f\x7f]/);
  }, 60_000);

  // The description is the server's own text and is not checked for control bytes where it is read; the sign-in's
  // words escape it where they are printed.
  test("fx mcp login prints a control byte in the error description escaped, never raw", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 400, body: '{"error":"invalid_grant","error_description":"bad\\u001b[31m and \\u007f and \\u0007"}' } });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).toBe(1);
    for (const raw of ["\u001b", "\u007f", "\u0007"]) expect(login.stderr).not.toContain(raw);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant: bad\\x1b[31m and \\x7f and \\x07).\n");
  }, 60_000);

  for (const [what, status, body] of [
    ["invalid_grant at 400", 400, '{"error":"invalid_\\u0067rant"}'],
    ["Slack's invalid_refresh_token at 200", 200, '{"ok":false,"error":"invalid_refresh_t\\u006fken"}'],
  ] as const) {
    test(`a refresh refused with ${what}, with the code written with an escape, needs a new login at once and isn't tried again`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { refreshAnswer: { status, body } });
      const root = createRoot(auth);
      seedV2Credential(root, auth, { expires_at_ms: 0 });
      const env = v2Env(root);
      const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect(JSON.parse(show.stdout).status).toBe("needs_login");
      expect(auth.refreshes).toBe(1);
      // The dead refresh token is dropped, so the next run doesn't send it.
      const again = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect(JSON.parse(again.stdout).status).toBe("needs_login");
      expect(auth.refreshes).toBe(1);
    }, 60_000);
  }

  // A refused refresh says why, when, and what to do, and the reason outlives the process that
  // saw it: the next fx reads it from `dropped-v1.json` until a login is saved again.
  const DROPPED = (root: ReturnType<typeof createRoot>) => join(root.home, ".fx", "mcp-credentials", "dropped-v1.json");
  const RENEWAL_REFUSED = /^The sign-in server refused to renew the saved login \(invalid_grant\) on [A-Z][a-z]{2} \d{1,2} at \d{2}:\d{2}\.$/;
  test("a refused refresh says why in show and its JSON, a new process still says it, and a login clears it", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 400, body: { error: "invalid_grant" } } });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const env = v2Env(root);
    const json = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    const shownJson = JSON.parse(json.stdout);
    expect(shownJson.status).toBe("needs_login");
    expect(shownJson.error).toMatch(RENEWAL_REFUSED);
    expect(auth.refreshes).toBe(1);

    // The record is private and holds no token.
    const record = readFileSync(DROPPED(root), "utf8");
    expect(statSync(DROPPED(root)).mode & 0o777).toBe(0o600);
    for (const token of [ACCESS_INITIAL, REFRESH_INITIAL]) expect(record).not.toContain(token);

    // Each run is a new process: none of them asks the server, and each says why.
    const text = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(text.stdout).toContain("  status     needs login · renewal refused\n");
    expect(text.stdout.match(/^ {2}error {6}(.*)$/m)?.[1]).toMatch(RENEWAL_REFUSED);
    // What to do is the next line's, not the sentence's.
    expect(text.stdout).toContain("  next       fx mcp login fixture\n");
    const list = await runFx(["mcp", "list"], { cwd: root.workspace, env });
    expect(list.stdout).toMatch(/^fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused$/m);
    const listed = JSON.parse((await runFx(["mcp", "list", "--json"], { cwd: root.workspace, env })).stdout).servers[0];
    expect(listed).toMatchObject({ status: "needs_login", login: null });
    expect(listed.error).toMatch(RENEWAL_REFUSED);
    expect(auth.refreshes).toBe(1);

    // A new login clears the record.
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    expect(readFileSync(DROPPED(root), "utf8")).not.toContain("refresh_refused");
    const after = await runFx(["mcp", "list"], { cwd: root.workspace, env });
    expect(after.stdout).toMatch(/^fixture +~\/\.fx\/mcp\.json +http +idle · saved login$/m);
  }, 90_000);

  // The user logs out in one fx while another's refresh is out. When that refresh is refused, the login
  // it would renew is gone already: the logout stays a logout, with no record of a drop.
  test("a refresh refused after a logout in another fx records no drop", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 400, body: { error: "invalid_grant" } } });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const env = v2Env(root);
    // The refresh's refusal waits for the logout to end, so the logout always comes first.
    const hold = auth.holdNextRefresh();
    const showing = runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    try {
      await hold.arrived;
      expect(auth.refreshes).toBe(1);
      expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    } finally {
      hold.release();
    }
    await showing;
    expect(existsSync(DROPPED(root)) ? readFileSync(DROPPED(root), "utf8") : "").not.toContain("refresh_refused");
    const listed = JSON.parse((await runFx(["mcp", "list", "--json"], { cwd: root.workspace, env })).stdout).servers[0];
    expect(listed.status).not.toBe("needs_login");
    expect(listed.error).toBeNull();
  }, 60_000);

  test("a refresh the token endpoint can't answer now keeps the login and records no drop", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 503, body: { error: "temporarily_unavailable" } } });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const env = v2Env(root);
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(JSON.parse(show.stdout).status).not.toBe("needs_login");
    expect(auth.refreshes).toBe(1);
    expect(existsSync(DROPPED(root))).toBe(false);
    expect(await statusOf(root)).toEqual(["idle", "saved"]);
  }, 60_000);

  test("a refresh whose error code is written with an escape but names nothing fatal keeps the login", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 400, body: '{"error":"temporarily_\\u0075navailable"}' } });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(JSON.parse(show.stdout).status).not.toBe("needs_login");
    expect(auth.refreshes).toBe(1);
  }, 60_000);

  test("fx mcp login signs in when the registration names its token_endpoint_auth_method with an escape", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { registration: true, registrationMethodJson: '"n\\u006fne"' });
    const root = createRoot(auth, false);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(login.stdout).toContain("Signed in to fixture.");
    expect(auth.registrations).toBe(1);
  }, 60_000);

  test("fx mcp login signs in as fx's client ID metadata document, before registering, when the authorization server supports them and the config names no client", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { clientIdMetadataDocuments: true, registration: true });
    const root = createRoot(auth, false);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(login.stdout).toContain("Signed in to fixture.");
    expect(auth.registrations).toBe(0);
    expect(auth.authorizations).toHaveLength(1);
    expect(auth.authorizations[0].clientId).toBe("https://fx.sh/oauth/client-metadata.json");
    // The document registers this redirect on any loopback port.
    expect(auth.authorizations[0].redirectUri).toMatch(/^http:\/\/127\.0\.0\.1:\d+\/callback$/);
    // A public client: the client ID goes in the form, with no secret.
    expect(auth.codeExchanges).toEqual([{ clientId: "https://fx.sh/oauth/client-metadata.json", clientSecret: null, authorization: null }]);
  }, 60_000);

  test("a config's client_metadata_url, and then its client_id, win over fx's client ID metadata document", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { clientIdMetadataDocuments: true, registration: true });
    const root = createRoot(auth, false);
    const profile = join(root.home, ".fx", "mcp.json");
    const config = JSON.parse(readFileSync(profile, "utf8"));
    config.mcp.fixture.oauth = { client_metadata_url: "https://client.example/fx.json" };
    writeFileSync(profile, JSON.stringify(config));
    const own = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(own.stderr).toBe("");
    expectExit0(own);
    config.mcp.fixture.oauth = { client_id: "fx-mcp-auth-test", client_metadata_url: "https://client.example/fx.json" };
    writeFileSync(profile, JSON.stringify(config));
    const registered = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(registered.stderr).toBe("");
    expectExit0(registered);
    expect(auth.authorizations.map((a) => a.clientId)).toEqual(["https://client.example/fx.json", "fx-mcp-auth-test"]);
    expect(auth.codeExchanges.map((c) => c.clientId)).toEqual(["https://client.example/fx.json", "fx-mcp-auth-test"]);
    expect(auth.registrations).toBe(0);
  }, 60_000);

  test("a login saved with a registered client keeps refreshing as that client once its server supports client ID metadata documents", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { clientIdMetadataDocuments: true, registration: true });
    const root = createRoot(auth, false);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(JSON.parse(show.stdout).status).toBe("ready");
    expect(auth.refreshClientIds).toEqual(["fx-mcp-auth-test"]);
    expect(auth.authorizations).toHaveLength(0);
    expect(auth.registrations).toBe(0);
  }, 60_000);

  test("fx mcp login registers as before when the authorization server doesn't support client ID metadata documents", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { registration: true });
    const root = createRoot(auth, false);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(auth.registrations).toBe(1);
    expect(auth.authorizations.map((a) => a.clientId)).toEqual(["fx-mcp-auth-test"]);
  }, 60_000);

  // A list in the authorization server's metadata may write an entry with a JSON escape too.
  test("fx mcp login signs in when the server writes S256 with escapes", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { pkceMethodsJson: '["plain","S\\u0032\\u0035\\u0036"]' });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(login.stdout).toContain("Signed in to fixture.");
    expect(auth.tokenExchanges).toBe(1);
  }, 60_000);

  for (const [what, methods] of [
    ["only plain, spelled with an escape", '["pl\\u0061in"]'],
    ["an escape that spells another method", '["S\\u0032\\u0035\\u0037"]'],
    ["an escape that is not valid", '["S\\u00zz56"]'],
  ] as const) {
    test(`fx mcp login refuses a server whose code_challenge_methods_supported lists ${what}`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { pkceMethodsJson: methods });
      const root = createRoot(auth);
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expect(login.code).toBe(1);
      expect(login.stdout).not.toContain("Signed in");
      expect(auth.authorizationRequests).toBe(0);
      expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
    }, 60_000);
  }

  for (const [when, scopes, asks] of [
    ["when the server lists it with an escape", '["tools.read","tools.call","offline\\u005faccess"]', true],
    ["when the server lists it plain", '["tools.read","tools.call","offline_access"]', true],
    ["when the server does not list it", '["tools.read","tools.call"]', false],
    ["when the server lists only another word, spelled with an escape", '["tools.read","offline\\u005faccess\\u0021"]', false],
  ] as const) {
    test(`fx mcp login ${asks ? "asks" : "does not ask"} for offline_access ${when}`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { scopesSupportedJson: scopes });
      const root = createRoot(auth);
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expectExit0(login);
      expect(auth.requestedScope?.split(" ").includes("offline_access")).toBe(asks);
    }, 60_000);
  }

  // An access_token that is not a string is said not to be one; only a missing one is said to be missing.
  for (const [what, body, words] of [
    ["a number", '{"access_token":7,"token_type":"Bearer"}', "its access_token isn't a string"],
    ["null", '{"access_token":null,"token_type":"Bearer"}', "its access_token isn't a string"],
    ["an array", '{"access_token":["x"],"token_type":"Bearer"}', "its access_token isn't a string"],
    ["missing", '{"token_type":"Bearer"}', "its token response has no access_token"],
  ] as const) {
    test(`fx mcp login refuses an access_token that is ${what}, and says so`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { codeExchangeAnswer: { status: 200, body } });
      const root = createRoot(auth);
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expect(login.code).toBe(1);
      expect(login.stderr).toBe(`Couldn't sign in to fixture: it didn't accept the sign-in (${words}).\n`);
      expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
    }, 60_000);
  }

  // A token_type that isn't a usable string still refuses the sign-in, and the words say which way.
  for (const [what, spelling, words] of [
    ["missing", null, "its token response has no token_type"],
    ["a number", "7", "its token_type isn't a string"],
    ["null", "null", "its token_type isn't a string"],
    ["a lone surrogate, which spoils the answer", '"\\ud800"', "its token endpoint's answer isn't a JSON object"],
    ["DPoP, written with an escape", '"DP\\u006fP"', "its token is of type DPoP, which can't be sent as a Bearer token"],
  ] as const) {
    test(`fx mcp login refuses a token_type that is ${what}, and says so`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { tokenTypeJson: spelling });
      const root = createRoot(auth);
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expect(login.code).toBe(1);
      expect(login.stderr).toBe(`Couldn't sign in to fixture: it didn't accept the sign-in (${words}).\n`);
      expect(auth.tokenExchanges).toBe(1);
      expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
    }, 60_000);
  }

  // ---- A server that refuses a login says so ----
  //
  // The server answers every request that carries fx's token with 401 invalid_token. The
  // sign-in then ends with the server's own words and saves nothing, so the person can tell
  // that the server refused the token, instead of finding only "needs login" later.
  const REFUSAL = { error: "invalid_token", description: "No authorization provided" };
  // The server's own words go in quotes inside fx's sentence, so they can't close it.
  const REFUSED_NEW = 'fixture refused the new login (invalid_token: "No authorization provided")';
  const REFUSED_SAVED = 'fixture refused the saved login (invalid_token: "No authorization provided")';
  // A description that tries to end fx's sentence and start one of its own.
  const FORGED = "x). Signed in to fixture";
  // The model's search answer is JSON whose text the search escapes for HTML, so a quote reaches it as `&quot;`.
  const inSearch = (words: string) => words.replaceAll('"', "&quot;");

  test("fx mcp login to a server that refuses the new login says so, exits 1, and saves nothing", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refusal: REFUSAL });
    auth.validTokens.clear();
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 30_000 });
    expect(login.stdout).not.toContain("Signed in");
    expect(login.stderr).toBe(`Couldn't sign in to fixture: ${REFUSED_NEW}.\n`);
    expect(login.code).toBe(1);
    expect(auth.tokenExchanges).toBe(1);
    // Forgetting the refused token is not a logout: nothing is revoked, and nothing says "Signed out".
    expect(auth.revocations).toBe(0);
    expect(login.stdout + login.stderr).not.toContain("Signed out");
    // The server was asked once with the new token, and the refused token was never saved.
    expect(auth.requests.filter((r) => r.authorization === `Bearer ${ACCESS_INITIAL}`).length).toBeGreaterThan(0);
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 60_000);

  // The server refuses the new token with a 401, and the token endpoint then fails the refresh that
  // 401 starts (a 500, a 429). The 401 is the server's answer to the new login, so the sign-in ends
  // refused and nothing is saved, whatever happens to the refresh. fx used to take the failed refresh
  // for "couldn't check", save the token the server had refused, and say it couldn't reach the server.
  for (const [what, answer] of [
    ["answers 500", { status: 500, body: { error: "server_error" } }],
    ["answers 429", { status: 429, body: { error: "slow_down" } }],
  ] as const) {
    test(`fx mcp login to a server that refuses the new login, whose refresh then ${what}, is refused, exits 1, and saves nothing`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { refusal: REFUSAL, refreshAnswer: answer });
      auth.validTokens.clear();
      const root = createRoot(auth);
      const store = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 30_000 });
      expect(login.code).toBe(1);
      expect(login.stdout).not.toContain("Signed in");
      // The store holds nothing: the refused token was never written.
      expect(existsSync(store)).toBe(false);
      expect(await statusOf(root)).toEqual(["idle", null]);
      expect(login.stderr).toBe(`Couldn't sign in to fixture: ${REFUSED_NEW}.\n`);
      // The 401 did start a refresh, and it was the one that failed.
      expect(auth.refreshes).toBe(1);
      expect(auth.revocations).toBe(0);
    }, 60_000);
  }

  // The server refuses the new token with a 401 and takes the refresh that 401 starts, then holds
  // the request that carries the refreshed token past the owner's 45 second wait for the check.
  // The engine still holds the 401 when that wait ends, so the sign-in ends refused and nothing is
  // saved. fx used to keep the login then, with a note, though the server had refused its token.
  test("fx mcp login to a server that refuses the new login, whose retry then hangs past the wait, is refused, exits 1, and saves nothing", async () => {
    upstream = startModernMcpHttpFixture("json");
    const barrier = mkdtempSync(join(tmpdir(), "fx-mcp-check-barrier-"));
    cleanupRoots.push(barrier);
    const started = join(barrier, "started");
    const release = join(barrier, "release");
    auth = startAuthFixture(upstream.url, { refusal: REFUSAL, checkBarrierStartedPath: started, checkBarrierReleasePath: release, checkBarrierMs: 80_000 });
    // The new token is refused; the refresh brings one the server takes, and holds its request.
    auth.validTokens.delete(ACCESS_INITIAL);
    // The server's start budget is longer than the owner's 45 second wait, so the engine's own timer
    // doesn't end the check first.
    const root = createRoot(auth, true, "http", auth.url, true, "fx-mcp-auth-test", 120_000);
    const store = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    const began = Date.now();
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 100_000 });
    const seconds = (Date.now() - began) / 1000;
    writeFileSync(release, "go");
    expect(existsSync(started)).toBe(true);
    expect(login.stdout).not.toContain("Signed in");
    expect(login.stderr).toBe(`Couldn't sign in to fixture: ${REFUSED_NEW}.\n`);
    expect(login.code).toBe(1);
    // The wait ended it, not the engine: the request with the refreshed token was still held.
    expect(seconds).toBeGreaterThan(40);
    expect(auth.refreshes).toBe(1);
    expect(auth.revocations).toBe(0);
    expect(existsSync(store)).toBe(false);
    expect(await statusOf(root)).toEqual(["idle", null]);
  }, 150_000);

  test("a new login the server refuses, whose refresh then fails, leaves the saved login as it was", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rotateAuthorizationToken?: boolean; refusal: typeof REFUSAL; refreshAnswer: { status: number; body: unknown } } = {
      refusal: REFUSAL, refreshAnswer: { status: 500, body: { error: "server_error" } },
    };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const store = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    const before = readFileSync(store, "utf8");
    // The server takes the login it has and refuses the next one it issues.
    auth.validTokens.clear();
    auth.validTokens.add(ACCESS_INITIAL);
    options.rotateAuthorizationToken = true;
    const again = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(again.code).toBe(1);
    expect(again.stdout).not.toContain("Signed in");
    expect(readFileSync(store, "utf8")).toBe(before);
    expect(again.stderr).toContain(REFUSED_NEW);
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.code).toBe(0);
    expect(show.stdout).toMatch(/status +ready/);
  }, 120_000);

  // The host's store of saved logins turns unreadable while a new login waits for its check
  // request (a reload read it for a server it added, and a newer fx had saved it). The
  // branch for an unreadable store must not take the server's refusal of the new login:
  // the sign-in still ends refused, with nothing saved.
  test.skipIf(!tmuxAvailable())("a new login the server refuses is refused when the saved logins can't be read meanwhile, and nothing is saved", async () => {
    upstream = startModernMcpHttpFixture("json");
    const barrier = mkdtempSync(join(tmpdir(), "fx-mcp-check-barrier-"));
    cleanupRoots.push(barrier);
    const started = join(barrier, "started");
    const release = join(barrier, "release");
    auth = startAuthFixture(upstream.url, {
      rotateAuthorizationToken: true, noRefreshToken: true, refusal: REFUSAL, checkBarrierStartedPath: started, checkBarrierReleasePath: release,
    });
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = seedV2Credential(root, auth, { refresh: null });
    auth.validTokens.delete(ACCESS_INITIAL);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp login fixture");
    expect(await waitForFile(started, 20_000)).toBe(true);
    // A newer fx saves the store, and a reload that adds a server reads it: it can't.
    writeFileSync(storePath, JSON.stringify({ ...JSON.parse(readFileSync(storePath, "utf8")), version: 3 }));
    const before = readFileSync(storePath, "utf8");
    await tui.sendText(`/mcp add --no-login web ${auth.url}`);
    await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
    await tui.sendText("/mcp show web");
    await tui.waitForText("couldn't be read: a newer fx saved it, or it's damaged", 10_000);
    // The server refuses the new login now.
    auth.validTokens.delete(ACCESS_REFRESHED);
    writeFileSync(release, "go");
    await tui.waitForText(`Couldn't sign in to fixture: ${REFUSED_NEW}.`, 20_000);
    expect(await tui.captureFullScrollback()).not.toContain("Signed in to fixture");
    expect(readFileSync(storePath, "utf8")).toBe(before);
  }, 120_000);

  // A typed login links its sign-in address in the transcript, and an address
  // past the terminal engine's 4096-byte limit must not fail the frame and end
  // fx with "out of memory".
  test.skipIf(!tmuxAvailable())("a typed /mcp login with a sign-in address longer than the terminal engine reads keeps fx running through resizes and scrollback", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { authorizationEndpointPad: 5 * 1024 });
    const root = createRoot(auth);
    const env = v2Env(root);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp login fixture");
    // The address is too long for a link, so the notice shows it as text to
    // copy, in more rows than the pane has: its start is in the scrollback.
    await tui.waitForStableScrollback((scrollback) => scrollback.includes("Sign in to fixture in your browser."), 20_000);
    await tui.waitForComposer(10_000);
    expect(tui.isAlive()).toBe(true);
    // A resize and a scroll read the notice again in other grids, so the
    // notice shows a link that long as text to copy.
    await tui.resizeWindow(90, 30);
    await tui.resizeWindow(140, 36);
    await tui.waitForComposer(10_000);
    for (let i = 0; i < 6; i += 1) {
      await tui.sendText("/mcp show fixture");
      await tui.waitForComposer(10_000);
    }
    await tui.resizeWindow(100, 24);
    await tui.waitForComposer(10_000);
    expect(tui.isAlive()).toBe(true);
    const scrollback = await tui.captureFullScrollback();
    expect(scrollback).toContain("If it didn't open, go to:");
    expect(scrollback).not.toContain("out of memory");
    expect(scrollback).not.toContain("control string too large");
    await tui.sendText("/quit");
    expect(await tui.waitForSessionEnd(15_000)).toBe(true);
  }, 120_000);

  test("fx mcp show says the server refused the saved login, with its error, in text and in --json", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { noRefreshToken: true, refusal: REFUSAL });
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    // The server stops taking that login, and there is no refresh token to try.
    auth.validTokens.clear();
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.code).toBe(1);
    expect(show.stdout).toMatch(/status +needs login/);
    expect(show.stdout).toContain(REFUSED_SAVED);
    const json = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(json.code).toBe(1);
    const shown = JSON.parse(json.stdout);
    expect(shown.status).toBe("needs_login");
    expect(shown.error).toContain(REFUSED_SAVED);
    expect(`${show.stdout}${json.stdout}`).not.toContain(ACCESS_INITIAL);
  }, 90_000);

  test("fx mcp show with a refresh token tries one refresh and one retry, then says the server refused the login", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refusal: REFUSAL });
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    // The server refuses the saved token, and the one a refresh brings.
    auth.validTokens.clear();
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.code).toBe(1);
    expect(show.stdout).toContain(REFUSED_SAVED);
    expect(auth.refreshes).toBe(1);
    expect(auth.requests.filter((r) => r.authorization === `Bearer ${ACCESS_REFRESHED}`).length).toBe(1);
  }, 90_000);

  test("fx mcp show with no saved login still says needs login, with no error and the command to run", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refusal: REFUSAL });
    const root = createRoot(auth);
    const env = v2Env(root);
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.code).toBe(1);
    expect(show.stdout).toMatch(/status +needs login/);
    expect(show.stdout).not.toContain("refused");
    expect(show.stdout).toContain("fx mcp login fixture");
    const json = JSON.parse((await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 30_000 })).stdout);
    expect(json.status).toBe("needs_login");
    expect(json.error ?? null).toBeNull();
  }, 90_000);

  test("a refused refresh keeps its own words, not the words for a refused login", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean; refusal?: typeof REFUSAL } = { refusal: REFUSAL };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    // The server stops taking that login, and refuses its refresh too.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.stdout).toMatch(/status +needs login/);
    expect(show.stdout).not.toContain("refused the saved login");
  }, 90_000);

  test("a refusal's words hold no control characters and are cut at a bound", async () => {
    upstream = startModernMcpHttpFixture("json");
    const description = `bad\u007f\u009b[31mred${"x".repeat(1000)}`;
    auth = startAuthFixture(upstream.url, { noRefreshToken: true, refusal: { error: "invalid_token", description } });
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    auth.validTokens.clear();
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    const json = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    // The JSON output writes a quote as \".
    for (const [text, opening] of [[show.stdout, 'refused the saved login (invalid_token: "bad'], [json.stdout, 'refused the saved login (invalid_token: \\"bad']] as const) {
      expect(text).toContain(opening);
      expect(text).not.toMatch(/[\u007f-\u009f]/);
      expect(text).not.toContain("x".repeat(300));
      expect(text).toContain("x".repeat(50));
    }
  }, 90_000);

  test("a refusal with no challenge header is still named, with no server text", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { noRefreshToken: true, omitChallenge: true });
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    auth.validTokens.clear();
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.stdout).toContain("fixture refused the saved login.");
    expect(show.stdout).not.toContain("(");
  }, 90_000);

  test("a refusal that follows another scheme's challenge in the header is still named", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { noRefreshToken: true, challengePrefix: 'Basic realm="fx", ', refusal: REFUSAL });
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    auth.validTokens.clear();
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.stdout).toContain(REFUSED_SAVED);
  }, 90_000);

  test("a refused new login leaves the saved login another sign-in made as it was", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rotateAuthorizationToken?: boolean; refusal?: typeof REFUSAL; noRefreshToken?: boolean } = { refusal: REFUSAL, noRefreshToken: true };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    // The server takes the login it has and refuses the next one it issues.
    auth.validTokens.clear();
    auth.validTokens.add(ACCESS_INITIAL);
    options.rotateAuthorizationToken = true;
    const again = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(again.code).toBe(1);
    expect(again.stderr).toContain(REFUSED_NEW);
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.code).toBe(0);
    expect(show.stdout).toMatch(/status +ready/);
  }, 120_000);

  // ---- Every surface says it in the same words (acceptance A8) ----
  //
  // One words function turns the login's reason into text. A saved login the server
  // refuses reads the same on the model's search page, `fx mcp call`, the status
  // line and /trace, with the server's error.
  /** A login that worked, then the server stops taking it, with no refresh token to try. */
  const refusedSavedLogin = async (refusal: { error: string; description?: string } = REFUSAL) => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { noRefreshToken: true, refusal });
    const root = createRoot(auth);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 30_000 }));
    auth.validTokens.clear();
    return root;
  };

  test("capability_search tells the model the server refused the saved login, with its error", async () => {
    const root = await refusedSavedLogin();
    gateway = searchNeedingLogin();
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Find the protected MCP tool."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 30_000,
    });
    expect(result.code).toBe(0);
    const told = toolResultText(gateway.requests[1]?.body ?? "", "search_auth");
    expect(told).toContain(inSearch(REFUSED_SAVED));
    // The way back is still said.
    expect(told).toContain("fx mcp login fixture");
    expect(told).not.toContain(ACCESS_INITIAL);
  }, 60_000);

  test("fx mcp call, run from the agent's shell, prints that the server refused the saved login", async () => {
    const root = await refusedSavedLogin();
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command: `"${FX_BIN}" mcp call list fixture; echo "list=$?"` }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("CALL_DONE");
      },
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the command."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 60_000,
    });
    expect(result.code).toBe(0);
    // What the shell printed comes back inside the tool result's JSON, which writes a quote as \".
    expect(seen).toContain(`MCP server 'fixture' needs a login: ${REFUSED_SAVED.replaceAll('"', '\\"')}`);
    expect(seen).not.toContain(ACCESS_INITIAL);
  }, 90_000);

  // The reason a tool can't be used is one sentence, whoever says it: `toolbox open` and a command's
  // `fx mcp call`, `help`, `list` and `search` word a server that needs a login the same way.
  test("fx mcp call, run from the agent's shell, says a server needs a login in the words toolbox open uses", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const sentence = "MCP server 'fixture' needs a login. Ask the user to run fx mcp login fixture in a terminal, then try again.";
    const command = [
      `"${FX_BIN}" mcp call ${TOOL_NAME} '{}' 2>&1; echo "call=$?"`,
      `"${FX_BIN}" mcp call help ${TOOL_NAME} 2>&1; echo "help=$?"`,
      `"${FX_BIN}" mcp call list fixture 2>&1; echo "list=$?"`,
      `"${FX_BIN}" mcp call search fixture 2>&1; echo "search=$?"`,
    ].join("; ");
    let seen = "";
    gateway = startFakeGateway([
      fakeGatewayToolCall("run_call", "shell", { action: "run", command }),
      (body: string) => {
        seen = toolResultText(body, "run_call");
        return fakeGatewayFinalText("CALL_DONE");
      },
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["ask", "--json", "--full-access", "--no-save", "Run the commands."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 60_000,
    });
    expect(result.code).toBe(0);
    // The call did not run; help, list and search each print the sentence.
    expect(seen).toContain(`fx mcp call: ${TOOL_NAME} did not run. ${sentence}`);
    expect(seen.split(`fx mcp call: ${sentence}`).length - 1).toBe(3);
    expect(seen).toContain("call=5");
    expect(seen).not.toContain("No MCP tool named");
    expect(seen).not.toContain("then search again");
    expect(auth.authorizationRequests).toBe(0);
  }, 90_000);

  // A server's words go in quotes inside fx's sentence, so a description that tries to end it and
  // start one of fx's own stays inside the quotes, wherever fx says it.
  test("a server's words are quoted, so they cannot close fx's sentence, in the sign-in's words and the model's", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { noRefreshToken: true, refusal: { error: "invalid_token", description: FORGED } });
    auth.validTokens.clear();
    const refused = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: refused.workspace, env: v2Env(refused), timeoutMs: 30_000 });
    expect(login.code).toBe(1);
    expect(login.stderr).toBe(`Couldn't sign in to fixture: fixture refused the new login (invalid_token: "${FORGED}").\n`);
    expect(login.stdout).not.toContain("Signed in");

    const root = await refusedSavedLogin({ error: "invalid_token", description: FORGED });
    gateway = searchNeedingLogin();
    const search = await runFx(["ask", "--json", "--auto", "--no-save", "Find the protected MCP tool."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 30_000,
    });
    expect(search.code).toBe(0);
    const told = toolResultText(gateway.requests[1]?.body ?? "", "search_auth");
    expect(told).toContain(inSearch(`fixture refused the saved login (invalid_token: "${FORGED}")`));
    // The words are not fx's: nothing outside the quotes says the person is signed in.
    expect(told.replace(inSearch(`"${FORGED}"`), "")).not.toContain("Signed in to fixture");
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 30_000 });
    expect(show.stdout).toContain(`fixture refused the saved login (invalid_token: "${FORGED}")`);
  }, 120_000);

  // A login that worked and then stops: the server takes the token for initialize and the tool
  // list, and refuses the tool call itself with a 401. The model hears the refusal, with the
  // server's words, as it does when the server refused the saved login at start.
  for (const [what, description] of [
    ["its words", REFUSAL.description],
    ["words that try to close fx's sentence", FORGED],
  ] as const) {
    test(`a tool call that gets the 401 itself tells the model the server refused the saved login, with ${what}`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { noRefreshToken: true, refuseToolCalls: true, refusal: { error: "invalid_token", description } });
      const root = createRoot(auth);
      const env = v2Env(root);
      expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
      gateway = startToolGateway();
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the protected fixture."], {
        cwd: root.workspace,
        env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
        timeoutMs: 30_000,
      });
      expect(result.code).toBe(0);
      const told = toolResultText(gateway.requests[2]?.body ?? "", "call_mcp", "error-text");
      expect(told).toContain(
        `MCP server 'fixture' needs a login: fixture refused the saved login (invalid_token: "${description}"). Ask the user to run fx mcp login fixture in a terminal, then try again.`,
      );
      expect(told).not.toContain(ACCESS_INITIAL);
      // The server never ran the tool.
      expect(auth.protectedToolCalls).toBe(0);
    }, 90_000);
  }

  test.skipIf(!tmuxAvailable())("the /mcp status line and /trace say the server refused the saved login", async () => {
    const root = await refusedSavedLogin();
    const traceDir = join(root.home, "tmp");
    mkdirSync(traceDir, { recursive: true });
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), TMPDIR: traceDir, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // `/mcp show` needs the server, which a launch no longer starts; the status line says why it needs a login.
    await tui.sendText("/mcp show fixture");
    await tui.waitForText("fixture needs login · login refused · /mcp", 20_000);
    const before = new Set(traceReportNames(traceDir));
    await tui.sendText("/trace");
    const report = await waitForNewTraceReport(traceDir, before);
    // The trace's problem for the server names the refusal in the server's words, as the status line does.
    const problem = report.problems("mcp_server").find((p) => p.name === "fixture");
    expect(problem?.issue).toBe("needs_login");
    expect(problem?.error).toContain(REFUSED_SAVED);
    expect(report.text).not.toContain(ACCESS_INITIAL);
    expect(await tui.captureFullScrollback()).not.toContain(ACCESS_INITIAL);
  }, 90_000);

  // ---- /trace says how every sign-in ended, with FX_TRACE off ----
  //
  // The engine writes its sign-in trace only when tracing is on, and `/trace` used to say only
  // "needs login" for most failures. The host keeps the end of each sign-in in a small ring
  // (`src/core/mcp_host/sign_in_events.zig`), whether or not tracing is on, and the report lists
  // it and names the newest reason in the server's problem. A reason is a fixed word: no text a
  // server sent goes in.
  const HOSTILE = "token=sk-live-0123456789abcdef";

  /** A TUI with the debug trace off, driven by `drive`, then the `/trace` report it writes: the report is all there is to read. The model gives `replies`. */
  const traceOfSignIn = async (
    root: ReturnType<typeof createRoot>,
    drive: (session: TmuxSession) => Promise<void>,
    replies: FakeGatewayResponse[] = [],
    width = 140,
  ): Promise<TraceReport> => {
    const traceDir = join(root.home, "tmp");
    mkdirSync(traceDir, { recursive: true });
    gateway = startFakeGateway(replies, { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width, height: 36,
      env: {
        ...v2Env(root), TMPDIR: traceDir, FX_TRACE_LOG: undefined, FX_TRACE_SCOPES: undefined,
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: replies.length > 0 ? MODEL : undefined,
      },
    });
    await tui.waitForComposer(15_000);
    // A launch starts no server: `/mcp show` needs it, also when fx kept its tool names from an earlier run.
    await tui.sendText("/mcp show fixture");
    await drive(tui);
    const before = new Set(traceReportNames(traceDir));
    await tui.sendText("/trace");
    const report = await waitForNewTraceReport(traceDir, before);
    expect(report.one("current_state").fx_trace).toBe(false);
    expect(report.all("trace_log")).toEqual([]);
    return report;
  };
  const signInEvents = (report: TraceReport) => report.all("mcp_sign_in_event").map(({ server, kind, reason }) => ({ server, kind, reason }));
  const problemOf = (report: TraceReport) => report.problems("mcp_server").find((p) => p.name === "fixture");
  /** The login the shell starts by itself ends needing one; `/mcp login` then fails, and the report says why. */
  const failedLogin = async (session: TmuxSession, notice: string) => {
    await session.waitForText("fixture needs login · /mcp", 15_000);
    await session.sendText("/mcp login fixture");
    await session.waitForText(notice, 20_000);
    await session.waitForComposer(10_000);
  };
  /** What the report says of a sign-in that ended in `reason`: its newest event, and the problem's reason. */
  const expectEndedIn = (report: TraceReport, last: { kind: string; reason: string }, problemReason: string | undefined) => {
    const events = signInEvents(report);
    expect(events.at(-1)).toEqual({ server: "fixture", ...last });
    expect(report.one("mcp_sign_ins")).toMatchObject({ retained: events.length, dropped: 0, capacity: 32 });
    const problem = problemOf(report);
    expect(problem?.issue).toBe("needs_login");
    expect(problem?.reason).toBe(problemReason);
  };

  /** The report's `refresh_refused` events of `fixture`: one drop leaves exactly one. */
  const refusedRefreshEvents = (report: TraceReport) =>
    signInEvents(report).filter((event) => event.server === "fixture" && event.reason === "refresh_refused");

  // A shell that needed a login for no known reason learns why when another fx leaves the record of a drop:
  // its `/mcp list` takes the reason, and `/trace` names that reason, not the older event with none.
  test.skipIf(!tmuxAvailable())("/trace names the reason a record of a drop gives a server that needed a login for none known", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const report = await traceOfSignIn(root, async (session) => {
      await session.waitForText("fixture needs login · /mcp", 15_000);
      // Another fx's refresh of the login was refused, and it left the record of why.
      const key = createHash("sha256").update(`fixture\0${auth.url}\0\0`).digest("hex");
      const dir = join(root.home, ".fx", "mcp-credentials");
      mkdirSync(dir, { recursive: true, mode: 0o700 });
      const record = { key, kind: "refresh_refused", code: "invalid_grant", status: 400, at_ms: 1_765_045_200_000 };
      writeFileSync(join(dir, "dropped-v1.json"), JSON.stringify({ version: 1, dropped: [record] }), { mode: 0o600 });
      await session.sendText("/mcp list");
      await session.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
      await session.waitForComposer(10_000);
    });
    expect(problemOf(report)?.issue).toBe("needs_login");
    expect(problemOf(report)?.reason).toBe("refresh_refused");
    expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
    expect(signInEvents(report).at(-1)).toEqual({ server: "fixture", kind: "needs_login", reason: "refresh_refused" });
  }, 90_000);

  // The shell's refresh finds the login gone, and another fx's record says why (`Runtime.tryRefresh`): the
  // record's reason is the one event, and the refusal the waiting call then gets adds none. `/trace` names
  // that reason, once.
  test.skipIf(!tmuxAvailable())("/trace names, once, the reason a refresh that finds the login dropped by another fx reads from its record", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const replies = [
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
    ];
    const report = await traceOfSignIn(root, async (session) => {
      await session.sendText("Call the fixture.");
      await session.waitForReplyAndTurnEnd("First call done.", 20_000);
      // The token stops working for both, and the other fx's refresh is refused: it drops the login and records why.
      auth.validTokens.clear();
      options.rejectRefresh = true;
      const other = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect(JSON.parse(other.stdout).error).toMatch(RENEWAL_REFUSED);
      await session.waitForComposer(5_000);
      await session.sendText("Call it again.");
      await session.waitForReplyAndTurnEnd("Second call done.", 20_000);
      await session.waitForComposer(5_000);
      await session.sendText("/mcp list");
      await session.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
      await session.waitForComposer(10_000);
    }, replies);
    // The shell sent no refresh of its own: it found the login gone.
    expect(auth.refreshes).toBe(1);
    expect(problemOf(report)?.reason).toBe("refresh_refused");
    expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
  }, 90_000);

  // A server a reload adds back with no login saved reads why from the record of a drop (`Runtime.adoptSaved`):
  // the record's reason is the one event, and the 401 its first request gets adds none. `/trace` names that
  // reason, not the server's older event with none, and names it once.
  test.skipIf(!tmuxAvailable())("/trace names, once, the reason a record of a drop gives a server a reload adds back", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    // Another server stays, so the reload changes the host in place and does not replace it.
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.other = { type: "http", url: upstream.url, startup_timeout_ms: 5_000 };
    writeFileSync(profilePath, JSON.stringify(profile));
    const report = await traceOfSignIn(root, async (session) => {
      await session.waitForText("fixture needs login · /mcp", 15_000);
      await session.sendText("/mcp remove fixture");
      await session.waitForText("Removed fixture from ~/.fx/mcp.json.", 10_000);
      await session.waitForComposer(10_000);
      // A remove ends the record of a drop, so another fx writes it after the remove.
      const key = createHash("sha256").update(`fixture\0${auth.url}\0\0`).digest("hex");
      const record = { key, kind: "refresh_refused", code: "invalid_grant", status: 400, at_ms: 1_765_045_200_000 };
      mkdirSync(join(root.home, ".fx", "mcp-credentials"), { recursive: true, mode: 0o700 });
      writeFileSync(DROPPED(root), JSON.stringify({ version: 1, dropped: [record] }), { mode: 0o600 });
      await session.sendText(`/mcp add --no-login fixture ${auth.url}`);
      await session.waitForText("Added fixture to ~/.fx/mcp.json.", 10_000);
      await session.waitForComposer(10_000);
      await session.sendText("/mcp list");
      await session.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
      await session.waitForComposer(10_000);
    });
    expect(signInEvents(report).filter((event) => event.server === "fixture")[0]?.reason).toBe("no_login");
    expect(problemOf(report)?.reason).toBe("refresh_refused");
    expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
  }, 90_000);

  /** The record another fx leaves when it drops the fixture's login after a refused refresh. */
  const writeDropRecord = (root: ReturnType<typeof createRoot>) => {
    const key = createHash("sha256").update(`fixture\0${auth!.url}\0\0`).digest("hex");
    const record = { key, kind: "refresh_refused", code: "invalid_grant", status: 400, at_ms: 1_765_045_200_000 };
    mkdirSync(join(root.home, ".fx", "mcp-credentials"), { recursive: true, mode: 0o700 });
    writeFileSync(DROPPED(root), JSON.stringify({ version: 1, dropped: [record] }), { mode: 0o600 });
  };

  // The shell's call waits for a renewal another fx holds the refresh lock for, and the person cancels it. That
  // fx's refresh is then refused and drops the login. The shell's refresh finds the login gone with no call
  // waiting, so no refusal follows: the record's reason must reach `/trace` by itself (`Runtime.tryRefresh`).
  test.skipIf(!tmuxAvailable())("/trace names, once, the reason a refresh that finds the login dropped reads from its record when no call waits", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    // The other fx waits for its held refresh well past the default start timeout.
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.startup_timeout_ms = 30_000;
    writeFileSync(profilePath, JSON.stringify(profile));
    const replies = [
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
    ];
    const report = await traceOfSignIn(root, async (session) => {
      // No login at the start. Another fx signs in, and `/mcp list` takes its login.
      await session.waitForText("fixture needs login · /mcp", 15_000);
      expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
      await session.sendText("/mcp list");
      await session.waitForComposer(10_000);
      await session.sendText("Call the fixture.");
      await session.waitForReplyAndTurnEnd("First call done.", 20_000);
      expect(await session.captureFullScrollback()).toContain("Used Fixture to echo");
      // The token stops working for both. The other fx refreshes first and holds the refresh lock.
      auth!.validTokens.clear();
      options.rejectRefresh = true;
      const renewal = auth!.holdNextRefresh();
      const other = runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 30_000 });
      try {
        await renewal.arrived;
        // The shell's call is refused, waits for that renewal, and is cancelled.
        const call = auth!.holdNextServerRequest('"tools/call"');
        await session.waitForComposer(10_000);
        await session.sendText("Call it again.");
        await call.arrived;
        call.release();
        await session.sendInterruptEscapePair(10_000);
        await session.waitForText(`Cancelled using ${TOOL_ROW}`, 10_000);
        await session.waitForComposer(10_000);
      } finally {
        renewal.release();
      }
      expect(JSON.parse((await other).stdout).error).toMatch(RENEWAL_REFUSED);
      await session.waitForText("fixture needs login · renewal refused · /mcp", 15_000);
      await session.waitForComposer(10_000);
    }, replies);
    // The shell sent no refresh of its own: it found the login gone.
    expect(auth.refreshes).toBe(1);
    expect(problemOf(report)?.reason).toBe("refresh_refused");
    expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
  }, 90_000);

  // A reload adds the server back with no login saved and a record of why another fx dropped it. Before the
  // server answers anything, `/trace` names that reason, not the server's older event with none: in place,
  // where another server stays (`Runtime.adoptSaved`), and on a new host (`Runtime.restoreCredentials`).
  for (const [how, keepAnother] of [["in place", true], ["on a new host", false]] as const) {
    test.skipIf(!tmuxAvailable())(`/trace names the reason a record of a drop gives a server a reload adds back ${how}, before the server answers`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url);
      const root = createRoot(auth);
      if (keepAnother) {
        const profilePath = join(root.home, ".fx", "mcp.json");
        const profile = JSON.parse(readFileSync(profilePath, "utf8"));
        profile.mcp.other = { type: "http", url: upstream.url, startup_timeout_ms: 5_000 };
        writeFileSync(profilePath, JSON.stringify(profile));
      }
      const report = await traceOfSignIn(root, async (session) => {
        await session.waitForText("fixture needs login · /mcp", 15_000);
        await session.sendText("/mcp remove fixture");
        await session.waitForText("Removed fixture from ~/.fx/mcp.json.", 10_000);
        await session.waitForComposer(10_000);
        // A remove ends the record of a drop, so another fx writes it after the remove.
        writeDropRecord(root);
        const before = auth!.requests.length;
        await session.sendText(`/mcp add --no-login fixture ${auth!.url}`);
        await session.waitForText("Added fixture to ~/.fx/mcp.json.", 10_000);
        await session.waitForText("fixture needs login · renewal refused · /mcp", 15_000);
        await session.waitForComposer(10_000);
        // The drop record marks the server as needing login, so prefetch does not ask it.
        expect(auth!.requests.length).toBe(before);
      });
      expect(signInEvents(report).filter((event) => event.server === "fixture")[0]?.reason).toBe("no_login");
      expect(problemOf(report)?.reason).toBe("refresh_refused");
      expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
    }, 90_000);
  }

  // The saved logins can't be read at the start. Before the server's first refusal, the store reads again, with no
  // login saved and a record of why another fx dropped it: that refusal names the record's reason, once.
  test.skipIf(!tmuxAvailable())("/trace names, once, the reason of a drop that saved logins read again at the server's first refusal give", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    // A newer fx saved the store, so this one can't read it.
    const storePath = seedV2Credential(root, auth);
    writeFileSync(storePath, JSON.stringify({ ...JSON.parse(readFileSync(storePath, "utf8")), version: 3 }), { mode: 0o600 });
    const hold = auth.holdNextServerRequest('"jsonrpc"');
    let report: TraceReport;
    try {
      report = await traceOfSignIn(root, async (session) => {
        await hold.arrived;
        writeFileSync(storePath, JSON.stringify({ version: 1, servers: [] }), { mode: 0o600 });
        writeDropRecord(root);
        hold.release();
        await session.waitForText("fixture needs login · renewal refused · /mcp", 15_000);
        await session.waitForComposer(10_000);
      });
    } finally {
      hold.release();
    }
    expect(problemOf(report)?.reason).toBe("refresh_refused");
    expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
  }, 90_000);

  for (const [what, notice, reason, setup] of [
    ["the server publishes no sign-in metadata", "Couldn't sign in to fixture: fx couldn't find how to sign in to it", "discovery",
      () => ({ auth: { omitAuthorizationMetadata: true }, oauth: true })],
    ["the server refuses to register fx", "Couldn't sign in to fixture: it didn't register fx as a client", "registration",
      () => ({ auth: { registration: true, refuseRegistration: true }, oauth: false })],
    ["the token endpoint refuses the code", "Couldn't sign in to fixture: it didn't accept the sign-in (invalid_grant)", "redemption",
      () => ({ auth: { rejectCodeExchange: true }, oauth: true })],
  ] as const) {
    test.skipIf(!tmuxAvailable())(`/trace says why a sign-in failed with FX_TRACE off: ${what}`, async () => {
      upstream = startModernMcpHttpFixture("json");
      const chosen = setup();
      auth = startAuthFixture(upstream.url, chosen.auth);
      const root = createRoot(auth, chosen.oauth);
      const report = await traceOfSignIn(root, (session) => failedLogin(session, notice));
      expectEndedIn(report, { kind: "sign_in_failed", reason }, reason);
      // What the person is told stays the words the shell says; the report adds no text of the server's.
      expect(problemOf(report)?.error).toBeUndefined();
    }, 90_000);
  }

  test.skipIf(!tmuxAvailable())("/trace says why a sign-in failed with FX_TRACE off: the browser comes back with an error", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const report = await traceOfSignIn(root, async (session) => {
      await session.waitForText("fixture needs login · /mcp", 15_000);
      await session.sendText("/mcp login fixture");
      // The opener creates the log before it writes the URL in it, so wait for
      // the whole line, not only for the file.
      expect(await waitForFileText(root.openLog, "\n", 20_000)).toBe(true);
      // The user denies it at the authorization server, which sends the browser back with an error.
      const approved = await fetch(readFileSync(root.openLog, "utf8").trim(), { redirect: "manual" });
      const back = new URL(approved.headers.get("location")!);
      back.searchParams.delete("code");
      back.searchParams.set("error", "access_denied");
      await fetch(back);
      await session.waitForText("Couldn't sign in to fixture: the sign-in page returned an error", 20_000);
      await session.waitForComposer(10_000);
    });
    expectEndedIn(report, { kind: "sign_in_failed", reason: "response" }, "response");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/trace says why a sign-in failed with FX_TRACE off: the server refuses the new login", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refusal: REFUSAL, noRefreshToken: true });
    auth.validTokens.clear();
    const root = createRoot(auth);
    const report = await traceOfSignIn(root, (session) => failedLogin(session, `Couldn't sign in to fixture: ${REFUSED_NEW}.`));
    expectEndedIn(report, { kind: "sign_in_failed", reason: "login_refused" }, "login_refused");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/trace says why a server needs a login with FX_TRACE off: the authorization server refuses the refresh", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { rejectRefresh: true });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const report = await traceOfSignIn(root, (session) => session.waitForText("fixture needs login · renewal refused · /mcp", 20_000));
    expectEndedIn(report, { kind: "needs_login", reason: "refresh_refused" }, "refresh_refused");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/trace says why a server needs a login with FX_TRACE off: the server refuses the saved login", async () => {
    const root = await refusedSavedLogin();
    const report = await traceOfSignIn(root, (session) => session.waitForText("fixture needs login · login refused · /mcp", 20_000));
    expectEndedIn(report, { kind: "needs_login", reason: "login_refused" }, "login_refused");
    // The words the server named are still in the problem's error, as before; the event holds only the fixed word.
    expect(problemOf(report)?.error).toContain(REFUSED_SAVED);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/trace says a sign-in ended because the person signed out while the server checked the new login", async () => {
    upstream = startModernMcpHttpFixture("json");
    const barrier = mkdtempSync(join(tmpdir(), "fx-mcp-check-barrier-"));
    cleanupRoots.push(barrier);
    const started = join(barrier, "started");
    const release = join(barrier, "release");
    auth = startAuthFixture(upstream.url, {
      rotateAuthorizationToken: true, noRefreshToken: true, checkBarrierStartedPath: started, checkBarrierReleasePath: release,
    });
    const root = createRoot(auth);
    const report = await traceOfSignIn(root, async (session) => {
      await session.sendText("/mcp login fixture");
      expect(await waitForFile(started, 20_000)).toBe(true);
      await session.sendText("/mcp logout fixture");
      await session.waitForText("Couldn't sign in to fixture: signed out before the server answered.", 15_000);
      writeFileSync(release, "go");
      await session.waitForComposer(10_000);
    });
    const failed = signInEvents(report).filter((event) => event.kind === "sign_in_failed");
    expect(failed).toEqual([{ server: "fixture", kind: "sign_in_failed", reason: "signed_out" }]);
  }, 120_000);

  test.skipIf(!tmuxAvailable())("/trace says a sign-in ended because a change to the MCP config removed the only server, and the host was replaced", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const report = await traceOfSignIn(root, async (session) => {
      await session.waitForText("fixture needs login · /mcp", 15_000);
      await session.sendText("/mcp login fixture");
      expect(await waitForFile(root.openLog, 20_000)).toBe(true);
      await session.sendText("/mcp remove fixture");
      await session.waitForText("Couldn't sign in to fixture: the MCP config changed before the browser came back", 20_000);
      await session.waitForComposer(10_000);
    });
    const failed = signInEvents(report).filter((event) => event.kind === "sign_in_failed");
    expect(failed).toEqual([{ server: "fixture", kind: "sign_in_failed", reason: "config_changed" }]);
    // The server is gone, so it has no problem; the event is what is left to say how its sign-in ended.
    expect(problemOf(report)).toBeUndefined();
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/trace says a sign-in ended because a change to the MCP config removed its server, and the host stayed", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    // Another server stays, so the change is applied in place and the host is not replaced.
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.other = { type: "http", url: upstream.url, startup_timeout_ms: 5_000 };
    writeFileSync(profilePath, JSON.stringify(profile));
    const report = await traceOfSignIn(root, async (session) => {
      await session.waitForText("fixture needs login · /mcp", 15_000);
      await session.sendText("/mcp login fixture");
      expect(await waitForFile(root.openLog, 20_000)).toBe(true);
      await session.sendText("/mcp remove fixture");
      await session.waitForText("Couldn't sign in to fixture: the MCP config changed before the browser came back", 20_000);
      await session.waitForComposer(10_000);
    });
    const failed = signInEvents(report).filter((event) => event.kind === "sign_in_failed");
    expect(failed).toEqual([{ server: "fixture", kind: "sign_in_failed", reason: "config_changed" }]);
    // The server is gone, so it has no problem; the event is what is left to say how its sign-in ended.
    expect(problemOf(report)).toBeUndefined();
  }, 90_000);

  // A server's own words never reach the events or the reason. The token endpoint's error and the
  // 401's description are both fx's to show the person, terminal-safe and quoted; the report's
  // events and the problem's reason are fixed words, so nothing a server sends can forge one.
  test.skipIf(!tmuxAvailable())("/trace's sign-in events and reasons hold none of a server's words, whatever it sends", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, {
      codeExchangeAnswer: { status: 400, body: { error: "invalid_grant", error_description: `${HOSTILE} \u001b[31mred\u0007 \u009b "quoted" \\ end` } },
    });
    const root = createRoot(auth);
    const report = await traceOfSignIn(root, (session) => failedLogin(session, "Couldn't sign in to fixture:"));
    expectEndedIn(report, { kind: "sign_in_failed", reason: "redemption" }, "redemption");
    const lines = report.text.split("\n").filter((line) => /"type":"(mcp_sign_ins|mcp_sign_in_event)"/.test(line) || /"kind":"mcp_server"/.test(line));
    expect(lines.length).toBeGreaterThan(2);
    for (const line of lines) {
      expect(line).not.toContain("sk-live");
      expect(line).not.toContain("quoted");
      expect(line).not.toContain("\\u001b");
      expect(line).not.toContain("\\u0007");
    }

    // The same for the words a 401 carries, which the problem's error shows only masked.
    const refused = await refusedSavedLogin({ error: "invalid_token", description: HOSTILE });
    await tui!.kill();
    tui = null;
    const again = await traceOfSignIn(refused, (session) => session.waitForText("fixture needs login · login refused · /mcp", 20_000));
    for (const event of again.all("mcp_sign_in_event")) expect(JSON.stringify(event)).not.toContain("sk-live");
    expect(problemOf(again)?.reason).toBe("login_refused");
    expect(JSON.stringify(again.all("mcp_sign_ins"))).not.toContain("sk-live");
  }, 150_000);

  // The shell reads the store of saved logins again for a server that needs a login
  // (before a status, a tool list, a call), and takes the login saved there. A new
  // login that waits for its check request is the one in use: a login another fx saved
  // meanwhile is not taken in its place.
  test.skipIf(!tmuxAvailable())("a login another fx saved is not taken in place of a new login that waits for its check request", async () => {
    upstream = startModernMcpHttpFixture("json");
    const barrier = mkdtempSync(join(tmpdir(), "fx-mcp-check-barrier-"));
    cleanupRoots.push(barrier);
    const started = join(barrier, "started");
    const release = join(barrier, "release");
    auth = startAuthFixture(upstream.url, {
      rotateAuthorizationToken: true, noRefreshToken: true, refusal: REFUSAL, checkBarrierStartedPath: started, checkBarrierReleasePath: release,
    });
    const root = createRoot(auth);
    const env = v2Env(root);
    // The saved login is one the server no longer takes: it needs a login.
    const storePath = seedV2Credential(root, auth, { refresh: null });
    auth.validTokens.delete(ACCESS_INITIAL);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +needs login/, 20_000);
    await tui.waitForComposer(10_000);
    await tui.sendText("/mcp login fixture");
    expect(await waitForFile(started, 20_000)).toBe(true);
    // Another fx saves a different login the server takes, while the new one waits for its check.
    const other = "mcp-access-other-fx-secret";
    auth.validTokens.add(other);
    seedV2Credential(root, auth, { access: other, refresh: null });
    // `/mcp list` reads the saved logins again before it shows the servers (`pickUpLogins`), and ends
    // while the check is still held.
    await tui.sendText("/mcp list");
    await tui.waitForText("TRANSPORT  STATUS", 15_000);
    writeFileSync(release, "go");
    await tui.waitForText("Signed in to fixture.", 20_000);
    // The server was never asked with the other login: the new one was kept, then saved.
    expect(auth.requests.some((r) => r.authorization === `Bearer ${other}`)).toBe(false);
    expect(auth.requests.some((r) => r.authorization === `Bearer ${ACCESS_REFRESHED}`)).toBe(true);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_REFRESHED);
  }, 120_000);

  // A logout while a new login waits for its check request ends that login with it: its tokens
  // are gone, so the answer to the check has nothing to save, and "Signed in" is never said.
  test.skipIf(!tmuxAvailable())("a logout while a new login waits for its check request ends that login: nothing is saved and nothing says signed in", async () => {
    upstream = startModernMcpHttpFixture("json");
    const barrier = mkdtempSync(join(tmpdir(), "fx-mcp-check-barrier-"));
    cleanupRoots.push(barrier);
    const started = join(barrier, "started");
    const release = join(barrier, "release");
    auth = startAuthFixture(upstream.url, {
      rotateAuthorizationToken: true, noRefreshToken: true, checkBarrierStartedPath: started, checkBarrierReleasePath: release,
    });
    const root = createRoot(auth);
    const env = v2Env(root);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp login fixture");
    expect(await waitForFile(started, 20_000)).toBe(true);
    await tui.sendText("/mcp logout fixture");
    await tui.waitForText("Couldn't sign in to fixture: signed out before the server answered.", 15_000);
    // The server answers the held request now, to a login that is gone.
    writeFileSync(release, "go");
    await Bun.sleep(2_000);
    expect(await tui.captureFullScrollback()).not.toContain("Signed in to fixture");
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expect(existsSync(storePath) ? readFileSync(storePath, "utf8") : "").not.toContain(ACCESS_REFRESHED);
    await tui.waitForComposer(10_000);
    await tui.sendText("/mcp list");
    await tui.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login/, 15_000);
  }, 120_000);

  // A server that is up, with its tools listed, must still be asked about the new login: a
  // list kept from the old one doesn't say the new tokens work.
  test.skipIf(!tmuxAvailable())("a new login the server refuses is refused even while the server is up with its tools listed", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rotateAuthorizationToken?: boolean; refusal?: typeof REFUSAL; noRefreshToken?: boolean } = { refusal: REFUSAL, noRefreshToken: true };
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 }));
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // Up on the saved login, with the tools listed.
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +ready/, 20_000);
    // The server keeps the login it has and refuses the next one it issues.
    auth.validTokens.clear();
    auth.validTokens.add(ACCESS_INITIAL);
    options.rotateAuthorizationToken = true;
    await tui.waitForComposer(10_000);
    await tui.sendText("/mcp login fixture");
    await tui.waitForText(`Couldn't sign in to fixture: ${REFUSED_NEW}.`, 20_000);
    expect(await tui.captureFullScrollback()).not.toContain("Signed in to fixture");
    // The server comes back up on the saved login that worked. No sign-in happened, so neither the
    // footer nor the transcript says the person signed in.
    await tui.waitForComposer(10_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +ready/, 20_000);
    const quiet = Date.now() + 2_500;
    while (Date.now() < quiet) {
      expect(await tui.capturePane()).not.toContain("Signed in to fixture");
      await Bun.sleep(250);
    }
    expect(await tui.captureFullScrollback()).not.toContain("Signed in to fixture");
    // The login the store holds is still the one that worked.
    const show = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(show.code).toBe(0);
    expect(show.stdout).toMatch(/status +ready/);
  }, 120_000);

  // The saved login a refusal takes back is taken without a notice, since no sign-in happened. That
  // holds only for the moments after the refusal: a login another fx saves long after is a new login,
  // and fx says so.
  test.skipIf(!tmuxAvailable())("a login another fx saves long after a refused new login is taken with the notice", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refusal: REFUSAL, noRefreshToken: true });
    auth.validTokens.clear();
    const root = createRoot(auth);
    const env = v2Env(root);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp login fixture");
    await tui.waitForText(`Couldn't sign in to fixture: ${REFUSED_NEW}.`, 20_000);
    await tui.waitForComposer(10_000);
    // Long after, another fx saves a login the server takes.
    await Bun.sleep(35_000);
    auth.validTokens.add(ACCESS_INITIAL);
    seedV2Credential(root, auth, { refresh: null });
    // `/mcp list` reads the saved logins again before it shows the servers (`pickUpLogins`).
    await tui.sendText("/mcp list");
    await tui.waitForText("Signed in to fixture.", 20_000);
  }, 120_000);

  test("fx mcp login --no-browser takes the address pasted back", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const child = bunSpawnFx(["mcp", "login", "--no-browser", "fixture"], {
      cwd: root.workspace,
      env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    const reader = child.stdout.getReader();
    const decoder = new TextDecoder();
    const { address, stdout: printed } = await readLoginAddress(child, reader, root.trace);
    let stdout = printed;
    // The user approves in some other browser, which ends on the loopback address.
    const approved = await fetch(address, { redirect: "manual" });
    const back = approved.headers.get("location")!;
    expect(new URL(back).hostname).toBe("127.0.0.1");
    child.stdin.write(`${back}\n`);
    child.stdin.flush();
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      stdout += decoder.decode(value);
    }
    expect(await child.exited).toBe(0);
    expect(await new Response(child.stderr).text()).toBe("");
    expect(stdout).toContain("paste the address");
    expect(stdout).toContain("Signed in to fixture.");
    expect(existsSync(root.openLog)).toBe(false);
    expect(auth.tokenExchanges).toBe(1);
  }, 40_000);

  // revoke(2) takes fx's terminal away, as a logout can. macOS 15 then polls
  // the terminal as readable and fails every read with EIO; stdin-eio.c gives
  // newer macOS the same answer, so the run reaches the paste wait's failed
  // read everywhere. The wait used to go round again at once, at full CPU,
  // until the login's own deadline (`tests/tla/terminal_hangup/TerminalHangup.tla`
  // `GoneIsQuiet`). It must end the way a command whose terminal hung up
  // ends: exit 129 with nothing on stderr, and start no authorization.
  test.skipIf(!revokeAvailable())("a revoked terminal ends fx mcp login --no-browser quietly instead of spinning", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const dir = join(root.root, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio.dylib");
    const built = Bun.spawnSync(["cc", "-dynamiclib", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio.c"), "-o", library]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const eioRecord = join(dir, "stdin-eio.record");
    // A fake `open` first on PATH, so nothing can start a browser.
    const pty = await PtySession.launch({
      bin: FX_BIN,
      args: ["mcp", "login", "--no-browser", "fixture"],
      cwd: root.workspace,
      dir,
      env: {
        HOME: root.home,
        PATH: [root.bin, "/usr/bin", "/bin"].join(delimiter),
        TERM: "xterm-256color",
        FX_HOME: join(root.home, ".fx"),
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        AI_GATEWAY_API_KEY: "fake-mcp-login-revoked-key",
        DYLD_INSERT_LIBRARIES: library,
        FX_STDIN_EIO_MODE: "revoked",
        FX_STDIN_EIO_RECORD: eioRecord,
      },
    });
    try {
      expect(await pty.waitForOutput((text) => text.includes("paste the address"), 15_000)).toBe(true);
      // fx waits for a pasted address.
      expect(await pty.waitForQuietOutput(300, 15_000)).toBe(true);
      pty.revoke();
      const exit = await pty.waitForExit(3_000);
      // A spin shows in CPU, and, because stdin-eio.c appends to its record on
      // every call and a slow disk throttles that, in how many passes fx made.
      const passes = () => (existsSync(eioRecord) ? readFileSync(eioRecord, "utf8").split("\n").length : 0);
      let spinning = false;
      if (!exit) {
        const cpuBefore = pty.cpuSeconds() ?? 0;
        const passesBefore = passes();
        await Bun.sleep(1_000);
        spinning = (pty.cpuSeconds() ?? 0) - cpuBefore >= 0.5 || passes() - passesBefore >= 100;
      }
      expect({ exit, spinning }).toEqual({ exit: { code: 129, signal: null }, spinning: false });
      expect(pty.stderr()).toBe("");
      expect(readFileSync(eioRecord, "utf8")).toContain("read-eio-revoked");
      // The sign-in never got past its address: nothing was approved or exchanged, and nothing was saved.
      expect(auth.authorizationRequests).toBe(0);
      expect(auth.tokenExchanges).toBe(0);
      expect(existsSync(root.openLog)).toBe(false);
      expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
    } finally {
      await pty.dispose();
    }
  }, 60_000);

  // The macOS test above, on Linux, where revoke(2) does not exist: stdin-eio-linux.c
  // answers stdin as a revoked terminal does once FX_STDIN_EIO_ARM exists, so
  // the paste wait's read fails with EIO and the terminal no longer answers as one.
  test.skipIf(process.platform !== "linux" || !loadsPreloadedLibraries(FX_BIN))("a terminal that reads EIO and stops answering as one ends fx mcp login --no-browser quietly on Linux", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const dir = join(root.root, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const eioRecord = join(dir, "stdin-eio.record");
    const pty = await PtySession.launch({
      bin: FX_BIN,
      args: ["mcp", "login", "--no-browser", "fixture"],
      cwd: root.workspace,
      dir,
      env: {
        HOME: root.home,
        PATH: [root.bin, "/usr/bin", "/bin"].join(delimiter),
        TERM: "xterm-256color",
        FX_HOME: join(root.home, ".fx"),
        FX_DISABLE_KEYCHAIN: "1",
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        AI_GATEWAY_API_KEY: "fake-mcp-login-linux-eio-key",
        LD_PRELOAD: library,
        FX_STDIN_EIO_ARM: arm,
        FX_STDIN_EIO_RECORD: eioRecord,
      },
    });
    try {
      expect(await pty.waitForOutput((text) => text.includes("paste the address"), 15_000)).toBe(true);
      // fx waits for a pasted address; then the terminal starts failing.
      expect(await pty.waitForQuietOutput(300, 15_000)).toBe(true);
      writeFileSync(arm, "");
      const exit = await pty.waitForExit(5_000);
      // A spin shows in CPU, and in how many passes fx made on the failing terminal.
      const passes = () => (existsSync(eioRecord) ? readFileSync(eioRecord, "utf8").split("\n").length : 0);
      let spinning = false;
      if (!exit) {
        const cpuBefore = pty.cpuSeconds() ?? 0;
        const passesBefore = passes();
        await Bun.sleep(1_000);
        spinning = (pty.cpuSeconds() ?? 0) - cpuBefore >= 0.5 || passes() - passesBefore >= 100;
      }
      expect({ exit, spinning }).toEqual({ exit: { code: 129, signal: null }, spinning: false });
      expect(pty.stderr()).toBe("");
      expect(readFileSync(eioRecord, "utf8")).toContain("read-eio");
      expect(readFileSync(eioRecord, "utf8")).toContain("isatty-0");
      // The sign-in never got past its address: nothing was approved or exchanged, and nothing was saved.
      expect(auth.authorizationRequests).toBe(0);
      expect(auth.tokenExchanges).toBe(0);
      expect(existsSync(root.openLog)).toBe(false);
      expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
    } finally {
      await pty.dispose();
    }
  }, 60_000);

  test("fx mcp login takes only its own return: a stray return and a silent connection don't end or hold up the sign-in", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const child = bunSpawnFx(["mcp", "login", "--no-browser", "fixture"], {
      cwd: root.workspace,
      env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    let silent: Awaited<ReturnType<typeof Bun.connect>> | undefined;
    try {
      const reader = child.stdout.getReader();
      const decoder = new TextDecoder();
      const { address, stdout: printed } = await readLoginAddress(child, reader, root.trace);
      let stdout = printed;
      const port = Number(new URL(new URL(address).searchParams.get("redirect_uri")!).port);
      // A return with a state fx never made, from anything that can reach the
      // port: a 404, and the sign-in goes on.
      const stray = await fetch(`http://127.0.0.1:${port}/callback?code=stray&state=not-the-state-fx-made`, { signal: AbortSignal.timeout(5_000) });
      expect(stray.status).toBe(404);
      // A connection that sends nothing, as a browser's spare one does.
      silent = await Bun.connect({ hostname: "127.0.0.1", port, socket: { data() {} } });
      const approved = await fetch(address, { redirect: "manual" });
      const back = approved.headers.get("location")!;
      const page = await fetch(back, { signal: AbortSignal.timeout(5_000) });
      expect(page.status).toBe(200);
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        stdout += decoder.decode(value);
      }
      expect(await child.exited).toBe(0);
      expect(await new Response(child.stderr).text()).toBe("");
      expect(stdout).toContain("Signed in to fixture.");
      // Only the sign-in's own code was redeemed.
      expect(auth.tokenExchanges).toBe(1);
    } finally {
      silent?.end();
      child.kill();
    }
  }, 40_000);

  test("fx mcp login asks for the oauth.scopes in the config when the server names none", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { omitScopes: true });
    const root = createRoot(auth, true, "http", auth.url, false);
    const profile = join(root.home, ".fx", "mcp.json");
    const config = JSON.parse(readFileSync(profile, "utf8"));
    config.mcp.fixture.oauth.scopes = ["custom.scope", "other.scope"];
    writeFileSync(profile, JSON.stringify(config));
    const child = bunSpawnFx(["mcp", "login", "--no-browser", "fixture"], {
      cwd: root.workspace,
      env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    try {
      const { address } = await readLoginAddress(child, child.stdout.getReader(), root.trace);
      const scopes = (new URL(address).searchParams.get("scope") ?? "").split(" ");
      expect(scopes).toContain("custom.scope");
      expect(scopes).toContain("other.scope");
    } finally {
      child.kill();
      await child.exited;
    }
  }, 40_000);

  // A listener on this machine that counts connections. 0.0.0.0 reaches it,
  // as a sign-in server's metadata could point fx at it.
  const internalListener = () => {
    const seen = { connections: 0 };
    const listener = Bun.listen({ hostname: "127.0.0.1", port: 0, socket: { open() { seen.connections++; }, data() {}, close() {} } });
    return { seen, url: `https://0.0.0.0:${listener.port}/token`, stop: () => listener.stop(true) };
  };

  test("fx mcp login refuses a sign-in server whose token endpoint is an internal address, and contacts nothing there", async () => {
    const internal = internalListener();
    try {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { tokenEndpoint: internal.url });
      const root = createRoot(auth);
      const result = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      // Refused before the browser: nothing at the address, and no sign-in page.
      expect(internal.seen.connections).toBe(0);
      expect(auth.authorizationRequests).toBe(0);
      expect(existsSync(root.openLog)).toBe(false);
      expect(result.code).not.toBe(0);
      expect(result.stderr).toContain("Couldn't sign in to fixture: its sign-in server points at an internal address fx won't contact.");
    } finally {
      internal.stop();
    }
  }, 30_000);

  test("an approved .mcp.json server doesn't use a login saved for another server with its name and URL", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    // A login for the profile's fixture, which then moves to the workspace.
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const before = auth.requests.length;
    moveAuthFixtureToWorkspace(root);
    const approved = await runFx(["mcp", "approve", "fixture"], { cwd: root.workspace, env });
    expect(approved.code).toBe(0);
    const shown = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(shown.signal).toBeNull();
    expect(JSON.parse(shown.stdout).status).toBe("needs_login");
    expect(auth.requests.slice(before).some((r) => (r.authorization ?? "").includes(ACCESS_INITIAL))).toBe(false);
  }, 30_000);

  test("an approved .mcp.json server keeps its own login, in its own workspace only", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    moveAuthFixtureToWorkspace(root);
    // A second workspace with the same .mcp.json.
    const other = join(root.root, "other");
    mkdirSync(other, { recursive: true });
    writeFileSync(join(other, ".mcp.json"), readFileSync(join(root.workspace, ".mcp.json")));
    const env = v2Env(root);
    for (const cwd of [root.workspace, other]) {
      expect((await runFx(["mcp", "approve", "fixture"], { cwd, env })).code).toBe(0);
    }
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expectExit0(login);
    expect(login.stdout).toContain("Signed in to fixture.");
    const status = async (cwd: string) =>
      JSON.parse((await runFx(["mcp", "show", "fixture", "--json"], { cwd, env, timeoutMs: 20_000 })).stdout).status;
    expect(await status(root.workspace)).toBe("ready");
    expect(await status(other)).toBe("needs_login");
    expect(auth.tokenExchanges).toBe(1);
    // Removing it from the workspace deletes that workspace's login.
    const removed = await runFx(["mcp", "remove", "fixture", "--project"], { cwd: root.workspace, env });
    expect(removed.code).toBe(0);
    expect(removed.stdout).toContain("and deleted its login");
  }, 60_000);

  test("a saved sign-in whose token endpoint is an internal address is never refreshed there", async () => {
    const internal = internalListener();
    try {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url);
      const root = createRoot(auth);
      // Expired, so its next use refreshes it at the saved endpoint.
      seedV2Credential(root, auth, { expires_at_ms: 0, token_endpoint: internal.url });
      const shown = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expect(internal.seen.connections).toBe(0);
      expect(shown.signal).toBeNull();
      expect(JSON.parse(shown.stdout).status).toBe("needs_login");
    } finally {
      internal.stop();
    }
  }, 30_000);

  type ProbeKind = "issuer" | "registration" | "token" | "restore";

  async function withDiscoveryHostHarness(
    fn: (h: {
      port: number; origin: string;
      probe: (url: string, kind: ProbeKind) => Promise<{ signal: string | null; trace: string }>;
      assertRefused: (url: string, kind: ProbeKind, ctx: string) => Promise<void>;
    }) => Promise<void>,
  ) {
    const sockets = new Set<Socket>();
    let caDir = "";
    let sink: ReturnType<typeof Bun.listen> | undefined;
    let tls: ReturnType<typeof Bun.serve> | undefined;
    let proxy: ReturnType<typeof createServer> | undefined;
    try {
      caDir = realpathSync(mkdtempSync(join("/tmp", "fx-mcp-ca-")));
      const ca = makePrivateCa(caDir, "DNS:mcp.test");
      let connections = 0;
      sink = Bun.listen({
        hostname: "127.0.0.1", port: 0,
        socket: { open(s) { connections++; s.end(); }, data() {}, close() {} },
      });
      const prm = "/.well-known/oauth-protected-resource/mcp";
      const asPath = "/.well-known/oauth-authorization-server";
      let st = { issuer: "", token: "", reg: "", paths: [] as string[], regs: 0, authz: 0, unauthed: 0 };
      const tlsSrv = Bun.serve({
        hostname: "127.0.0.1", port: 0, tls: { cert: ca.cert, key: ca.key },
        fetch(req) {
          const p = new URL(req.url).pathname;
          st.paths.push(p);
          if (p === "/mcp") {
            if (req.method === "POST" && !req.headers.get("authorization")) st.unauthed++;
            const www = `Bearer resource_metadata="${origin}${prm}"`;
            return new Response("", { status: 401, headers: { "www-authenticate": www } });
          }
          if (p === prm) return Response.json({ resource: serverUrl, authorization_servers: [st.issuer] });
          if (p === asPath) {
            return Response.json({
              issuer: origin, authorization_endpoint: `${origin}/authorize`, token_endpoint: st.token,
              registration_endpoint: st.reg, code_challenge_methods_supported: ["S256"],
            });
          }
          if (p === "/register") {
            st.regs++;
            return Response.json({ error: "invalid_client_metadata" }, { status: 400 });
          }
          if (p === "/token") return Response.json({ error: "invalid_grant" }, { status: 400 });
          if (p === "/authorize") {
            st.authz++;
            return new Response("ok");
          }
          return new Response("not found", { status: 404 });
        },
      });
      tls = tlsSrv;
      const serverHost = `mcp.test:${tlsSrv.port}`;
      const origin = `https://${serverHost}`;
      const serverUrl = `${origin}/mcp`;
      const badConnects: string[] = [];
      const proxySrv = createServer((sock) => {
        sockets.add(sock);
        sock.on("close", () => sockets.delete(sock)).on("error", () => {});
        let buf = Buffer.alloc(0);
        const onHead = (chunk: Buffer) => {
          buf = Buffer.concat([buf, chunk]);
          const end = buf.indexOf("\r\n\r\n");
          if (end < 0) return;
          sock.off("data", onHead);
          const line = buf.subarray(0, end).toString("latin1").split("\r\n")[0] ?? "";
          const target = line.split(" ")[1] ?? "";
          if (!line.startsWith("CONNECT ") || target !== serverHost) {
            badConnects.push(target || line);
            return void sock.end("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
          }
          const pending = end + 4 < buf.length ? [buf.subarray(end + 4)] : [];
          const hold = (d: Buffer) => pending.push(d);
          sock.on("data", hold);
          const up = netConnect(tlsSrv.port, "127.0.0.1", () => {
            sock.off("data", hold);
            if (sock.destroyed) return void up.destroy();
            sock.write("HTTP/1.1 200 Connection established\r\n\r\n");
            pending.forEach((d) => up.write(d));
            sock.pipe(up).pipe(sock);
          });
          up.on("error", () => sock.destroy());
          sock.on("close", () => up.destroy());
        };
        sock.on("data", onHead);
      });
      proxy = proxySrv;
      await new Promise<void>((r) => proxySrv.listen(0, "127.0.0.1", r));
      const proxyUrl = `http://127.0.0.1:${(proxySrv.address() as AddressInfo).port}`;
      const clearProxy = {
        HTTP_PROXY: undefined, http_proxy: undefined, HTTPS_PROXY: proxyUrl, https_proxy: undefined,
        ALL_PROXY: undefined, all_proxy: undefined, NO_PROXY: undefined, no_proxy: undefined,
      };
      const stub = { url: serverUrl, resource: serverUrl } as AuthFixture;
      const probe = async (url: string, kind: ProbeKind) => {
        connections = 0;
        badConnects.length = 0;
        st = {
          issuer: kind === "issuer" ? url : origin, token: kind === "token" ? url : `${origin}/token`,
          reg: kind === "registration" ? url : `${origin}/register`, paths: [], regs: 0, authz: 0, unauthed: 0,
        };
        const root = createRoot(stub, false, "http", serverUrl, false);
        if (kind === "restore") seedV2Credential(root, stub, { expires_at_ms: 0, token_endpoint: url });
        const env = {
          ...baseEnv(root), ...clearProxy, FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1",
          DISPLAY: undefined, FX_TRACE_SCOPES: "mcp,core,proxy", SSL_CERT_FILE: ca.caPath,
        };
        const args = kind === "restore"
          ? ["mcp", "show", "fixture", "--json"]
          : ["mcp", "login", "--no-browser", "fixture"];
        const res = await runFx(args, { cwd: root.workspace, env, timeoutMs: 12_000, bin: FX_BIN });
        const trace = existsSync(root.trace) ? readFileSync(root.trace, "utf8") : "";
        return { ...res, openLog: root.openLog, tracePath: root.trace, trace };
      };
      const assertRefused = async (url: string, kind: ProbeKind, ctx: string) => {
        const r = await probe(url, kind);
        const msg = `${ctx} conns=${connections} connects=${JSON.stringify(badConnects)}\n` +
          `tracePath=${r.tracePath}\nstderr=${JSON.stringify(r.stderr)}\n` +
          `trace=${JSON.stringify(r.trace.slice(-400))}`;
        expect(connections, msg).toBe(0);
        expect(badConnects, msg).toEqual([]);
        expect(r.signal, msg).toBeNull();
        expect(existsSync(r.openLog), msg).toBe(false);
        expect(st.authz, msg).toBe(0);
        expect(st.regs, msg).toBe(0);
        if (kind === "restore") {
          expect(JSON.parse(r.stdout).status, msg).toBe("needs_login");
          expect(st.unauthed, msg).toBeGreaterThan(0);
          expect(r.trace, msg).not.toContain("MCP refresh lock taken");
        } else {
          expect(st.paths.includes(asPath), msg).toBe(kind !== "issuer");
          expect(r.code, msg).toBe(1);
          expect(r.stderr, msg).toContain("its sign-in server points at an internal address fx won't contact");
          expect(r.trace, msg).toContain(
            "event=mcp_sign_in_ended v=1 server=fixture kind=sign_in_failed reason=internal_endpoint",
          );
        }
        const lines = r.trace.split("\n");
        const suffix = `target=${serverHost}`;
        const okTunnel = (l: string) => l.includes("event=tunnel result=ok status=200") && l.endsWith(suffix);
        expect(lines.some(okTunnel), msg).toBe(true);
        const badTunnel = (l: string) => l.includes("event=tunnel") && !l.endsWith(suffix);
        expect(lines.filter(badTunnel), msg).toEqual([]);
      };
      await fn({ port: sink.port, origin, probe, assertRefused });
    } finally {
      sockets.forEach((s) => s.destroy());
      proxy?.close();
      tls?.stop(true);
      sink?.stop(true);
      if (caDir) rmSync(caDir, { recursive: true, force: true });
    }
  }

  test("refuses non-canonical and non-public discovery hosts without connecting", async () => {
    await withDiscoveryHostHarness(async (h) => {
      const hosts = [
        "%6cocalhost", "127.0.0.%31", "169.254.169.25%34", "metadata.google.interna%6c",
        "localhost.", "127.0.0.1.", "127.1", "0", "0x7f000001", "0177.0.0.1", "192.0.2.1",
        "x.internal", "x.local", "metadata.goog",
        "[0:0:0:0:0:0:0:1]", "[64:ff9b::7f00:1]", "[::ffff:8.8.8.8]", "[2001:db8::1]",
      ];
      for (const host of hosts) await h.assertRefused(`https://${host}:${h.port}`, "issuer", `issuer ${host}`);
      for (const kind of ["registration", "token", "restore"] as const) {
        for (const host of ["%6cocalhost", "127.1", "localhost.", "[64:ff9b::7f00:1]"]) {
          await h.assertRefused(`https://${host}:${h.port}/ep`, kind, `${kind} ${host}`);
        }
      }
      const ctrl = await h.probe(`${h.origin}/token`, "restore");
      expect(ctrl.signal).toBeNull();
      expect(ctrl.trace).toContain("MCP refresh lock taken");
    });
  }, 120_000);

  test("seeded randomized non-public discovery hosts are refused without connecting", async () => {
    const seed = 0x2468ace2;
    const rng = seededRandom(seed);
    const pick = <T,>(xs: readonly T[]) => xs[Math.floor(rng() * xs.length)]!;
    const pct = (s: string) => {
      const i = Math.floor(rng() * s.length);
      return `${s.slice(0, i)}%${s.charCodeAt(i).toString(16).padStart(2, "0")}${s.slice(i + 1)}`;
    };
    const flip = (s: string) => [...s].map((c) => (rng() < 0.5 ? c.toUpperCase() : c)).join("");
    await withDiscoveryHostHarness(async (h) => {
      for (let trial = 0; trial < 18; trial++) {
        const host = pick([
          () => pct(pick(["localhost", "127.0.0.1", "169.254.169.254", "metadata.google.internal"])),
          () => pick(["127.1", "10.1", "0", "2130706433", "0x7f000001", "0177.0.0.1", "012.0.0.1"]),
          () => `${flip(pick(["localhost", "127.0.0.1", "a.internal", "metadata"]))}${pick([".", ".."])}`,
          () => flip(`h${trial}${pick([".local", ".localdomain", ".internal", ".localhost", ".home.arpa"])}`),
          () => pick(["[0:0:0:0:0:0:0:1]", "[64:ff9b::7f00:1]", "[::ffff:8.8.8.8]", "[2001:db8::1]"]),
        ])();
        const kind = pick(["issuer", "registration", "token", "restore"] as const);
        const url = `https://${host}:${h.port}${kind === "issuer" ? "" : "/ep"}`;
        await h.assertRefused(url, kind, `seed=0x${seed.toString(16)} trial=${trial} kind=${kind} url=${url}`);
      }
    });
  }, 120_000);

  test("fx mcp login says why the sign-in page refused, in its words", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const child = bunSpawnFx(["mcp", "login", "--no-browser", "fixture"], {
      cwd: root.workspace,
      env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    const reader = child.stdout.getReader();
    const { address } = await readLoginAddress(child, reader, root.trace);
    // The user says no; the browser ends on the loopback address with the refusal.
    const approved = await fetch(address, { redirect: "manual" });
    const back = new URL(approved.headers.get("location")!);
    back.searchParams.delete("code");
    back.searchParams.set("error", "access_denied");
    child.stdin.write(`${back}\n`);
    child.stdin.flush();
    while (true) {
      const { done } = await reader.read();
      if (done) break;
    }
    expect(await child.exited).toBe(1);
    expect(await new Response(child.stderr).text()).toBe("Couldn't sign in to fixture: the sign-in page returned an error (access_denied).\n");
    expect(auth.tokenExchanges).toBe(0);
  }, 40_000);

  test("fx mcp login names the sign-in page's error, and its description only when it has words", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    for (const [description, shown] of [
      ["", "access_denied"],
      ["  ", "access_denied"],
      ["\t", "access_denied"],
      ["\x0b", "access_denied"],
      [".", "access_denied"],
      ["User denied access", "User denied access"],
    ] as const) {
      const child = bunSpawnFx(["mcp", "login", "--no-browser", "fixture"], {
        cwd: root.workspace,
        env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
        stdin: "pipe",
        stdout: "pipe",
        stderr: "pipe",
      });
      const reader = child.stdout.getReader();
      const { address } = await readLoginAddress(child, reader, root.trace);
      const approved = await fetch(address, { redirect: "manual" });
      const back = new URL(approved.headers.get("location")!);
      back.searchParams.delete("code");
      back.searchParams.set("error", "access_denied");
      back.searchParams.set("error_description", description);
      child.stdin.write(`${back}\n`);
      child.stdin.flush();
      while (true) {
        const { done } = await reader.read();
        if (done) break;
      }
      expect(await child.exited).toBe(1);
      expect(await new Response(child.stderr).text()).toBe(`Couldn't sign in to fixture: the sign-in page returned an error (${shown}).\n`);
      expect(auth.tokenExchanges).toBe(0);
    }
  }, 60_000);

  test("fx mcp login names the sign-in page's error alone, or with its description cut at a space within 300 bytes", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const kept = "a".repeat(299);
    for (const [error, description, reason] of [
      ["\x0b", undefined, "the sign-in page returned an error."],
      ["\x0baccess_denied", undefined, "the sign-in page returned an error (access_denied)."],
      ["access_denied", `${kept} more words`, `the sign-in page returned an error (${kept}).`],
    ] as const) {
      const child = bunSpawnFx(["mcp", "login", "--no-browser", "fixture"], {
        cwd: root.workspace,
        env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
        stdin: "pipe",
        stdout: "pipe",
        stderr: "pipe",
      });
      const reader = child.stdout.getReader();
      const { address } = await readLoginAddress(child, reader, root.trace);
      const approved = await fetch(address, { redirect: "manual" });
      const back = new URL(approved.headers.get("location")!);
      back.searchParams.delete("code");
      back.searchParams.set("error", error);
      if (description !== undefined) back.searchParams.set("error_description", description);
      child.stdin.write(`${back}\n`);
      child.stdin.flush();
      while (true) {
        const { done } = await reader.read();
        if (done) break;
      }
      expect(await child.exited).toBe(1);
      const stderr = await new Response(child.stderr).text();
      expect(stderr).toBe(`Couldn't sign in to fixture: ${reason}\n`);
      for (const raw of ["\u000b", "\u000c"]) expect(stderr).not.toContain(raw);
      expect(auth.tokenExchanges).toBe(0);
    }
  }, 60_000);

  // What `readLoginAddress` throws when the login never prints its address.
  const endOf = (waiting: Promise<unknown>) => waiting.then(() => "", (error: Error) => error.message);
  const stub = (script: string) => Bun.spawn(["sh", "-c", script], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });

  test("fx mcp login that ends before it prints its address is reported with its exit code and stderr", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    // A server that isn't configured: fx says so on stderr and exits 1, with nothing on stdout.
    const child = bunSpawnFx(["mcp", "login", "--no-browser", "nosuchserver"], {
      cwd: root.workspace,
      env: Object.fromEntries(Object.entries(fxChildEnv(v2Env(root))).filter(([, v]) => v !== undefined)) as Record<string, string>,
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    const message = await endOf(readLoginAddress(child, child.stdout.getReader(), root.trace));
    expect(message).toContain("fx mcp login printed no sign-in address");
    expect(message).toContain("it exited with code 1");
    expect(message).toContain('stderr: "No MCP server named nosuchserver.');
  }, 20_000);

  test("a login that is killed before it prints its address is reported with the signal and what both streams held", async () => {
    // Killed by a signal after a line on each stream.
    const killed = stub("echo starting; echo 'about to die' >&2; kill -9 $$");
    const message = await endOf(readLoginAddress(killed, killed.stdout.getReader(), "/nonexistent/trace.log"));
    expect(message).toContain("it was killed by SIGKILL");
    expect(message).toContain('stdout: "starting\\n"');
    expect(message).toContain('stderr: "about to die\\n"');
  }, 20_000);

  test("a login that lingers with its stdout closed before it prints its address is stopped after a moment and reported as such", async () => {
    // Stdout closed, the process still alive: it is given a moment to exit, then stopped.
    const lingering = stub("exec >&-; exec sleep 30");
    const message = await endOf(readLoginAddress(lingering, lingering.stdout.getReader(), "/nonexistent/trace.log"));
    expect(message).toContain(`it closed its stdout but was still running ${exitGraceMs} ms later, so it was stopped`);
    expect(await lingering.exited).not.toBe(0);
  }, 20_000);

  test("a login that stays silent past the deadline before it prints its address is stopped at the deadline and reported as such", async () => {
    // Alive and silent: the deadline ends the wait, and the child is stopped.
    const silent = stub("exec sleep 30");
    const started = performance.now();
    const message = await endOf(readLoginAddress(silent, silent.stdout.getReader(), "/nonexistent/trace.log", 300));
    expect(message).toContain("it was still running after 300 ms, so it was stopped");
    expect(performance.now() - started).toBeLessThan(5_000);
    expect(await silent.exited).not.toBe(0);
  }, 20_000);

  test("a login address that arrives in pieces is read whole", async () => {
    // The first piece ends inside the address, after the `?`, so the line holding it is not complete yet.
    const child = stub("printf 'Open this address:\\n  http://127.0.0.1:1/authorize?sta'; sleep 0.3; printf 'te=s\\nThen paste it here\\n'; exec sleep 30");
    try {
      const { address, stdout } = await readLoginAddress(child, child.stdout.getReader(), "/nonexistent/trace.log");
      expect(address).toBe("http://127.0.0.1:1/authorize?state=s");
      expect(stdout).toStartWith("Open this address:\n");
    } finally {
      child.kill();
      await child.exited;
    }
  }, 20_000);

  test.skipIf(!tmuxAvailable())("/mcp login signs in in the background and says when it's done", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp login fixture");
    await tui.waitForText("Sign in to fixture in your browser.", 10_000);
    // The fake browser approves on its own; the shell says so without a keypress.
    await tui.waitForText("Signed in to fixture.", 15_000);
    expect(auth.tokenExchanges).toBe(1);
    await tui.sendText("/mcp list");
    // The sign-in ended when the server answered a request with the new login, so it is up.
    await tui.waitForText("ready · 1 tool", 10_000);
    const pane = await tui.captureFullScrollback();
    expect(pane).not.toContain(ACCESS_INITIAL);
  }, 60_000);

  test("fx mcp add signs in to a new server that needs a login, --no-login skips it, and without a browser it names the command", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { registration: true });
    const root = createRoot(auth);
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));
    const env = v2Env(root);

    const added = await runFx(["mcp", "add", "web", auth.url], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expect(added.stderr).toBe("");
    expectExit0(added);
    expect(added.stdout).toStartWith("Added web to ~/.fx/mcp.json.\nweb needs a login.\nApprove in your browser.");
    expect(added.stdout).toEndWith("Signed in to web.\n");
    expect(added.stdout).not.toContain(ACCESS_INITIAL);
    expect(new URL(readFileSync(root.openLog, "utf8").trim()).pathname).toBe("/authorize");
    expect(auth.registrations).toBe(1);
    expect(auth.tokenExchanges).toBe(1);

    const skipped = await runFx(["mcp", "add", "--no-login", "quiet", auth.url], { cwd: root.workspace, env, timeoutMs: 30_000 });
    expectExit0(skipped);
    expect(skipped.stdout).toBe("Added quiet to ~/.fx/mcp.json.\n");
    // Without a browser, taking the address pasted back is `fx mcp login`'s.
    const headless = await runFx(["mcp", "add", "later", auth.url], { cwd: root.workspace, env: { ...env, FX_NO_OPEN_BROWSER: "1" }, timeoutMs: 30_000 });
    expectExit0(headless);
    expect(headless.stdout).toBe("Added later to ~/.fx/mcp.json.\nlater needs a login. Sign in with: fx mcp login later\n");
    expect(auth.tokenExchanges).toBe(1);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("/mcp add signs in to a new server that needs a login once the shell loads it, and --no-login leaves it on the status line", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { registration: true });
    const root = createRoot(auth);
    writeFileSync(join(root.home, ".fx", "mcp.json"), JSON.stringify({ mcp: {} }));
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText(`/mcp add web ${auth.url}`);
    await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
    // The shell loads it, sees it needs a login, and signs in as a typed /mcp login would.
    await tui.waitForText("Sign in to web in your browser.", 15_000);
    await tui.waitForText("Signed in to web.", 15_000);
    expect(auth.tokenExchanges).toBe(1);
    await tui.sendText(`/mcp add --no-login quiet ${auth.url}`);
    await tui.waitForText("Added quiet to ~/.fx/mcp.json.", 10_000);
    await tui.waitForText("quiet needs login · /mcp", 15_000);
    expect(auth.tokenExchanges).toBe(1);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp login NAME --no-browser links the address and prints the outcome in the transcript", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth, true, "http", auth.url, false);
    const tapePath = join(root.root, "no-browser.fxtape");
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), FX_RECORD: tapePath, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // The flag after the name, which the parser takes like the flag before it.
    await tui.sendText("/mcp login fixture --no-browser");
    // The transcript: everything above the composer, not the status line below it.
    const transcript = async () => {
      const lines = (await tui!.captureFullScrollback()).split("\n");
      const composer = lines.findLastIndex(isComposerLine);
      return composer < 0 ? lines : lines.slice(0, composer);
    };
    await tui.waitForText("Sign in to fixture in your browser.", 10_000);
    // A few words stand for the address, which only their link carries.
    const shown = (await transcript()).join("\n");
    expect(shown).toContain("Didn't open? Open the sign-in page.");
    expect(shown).not.toContain("/authorize?");
    // fx records a write after the terminal takes it, so the tape can still
    // lack the link the screen shows.
    const signInLink = /\x1b\]8;id=fx-mcp-sign-in;([^\x1b]+)\x1b\\/;
    const written = (await writtenBytesHolding(tapePath, "the sign-in link", (bytes) => signInLink.test(bytes.toString("utf8")), 10_000)).toString("utf8");
    const link = signInLink.exec(written);
    expect(link).not.toBeNull();
    const address = link![1];
    expect(new URL(address).searchParams.get("state")).toBeTruthy();
    expect(existsSync(root.openLog)).toBe(false);
    // The user approves in some other browser, which then loads fx's loopback address.
    const approved = await fetch(address, { redirect: "manual" });
    const back = approved.headers.get("location")!;
    expect(new URL(back).hostname).toBe("127.0.0.1");
    await fetch(back);
    await tui.waitForText("Signed in to fixture.", 15_000);
    expect(auth.tokenExchanges).toBe(1);
    // In the transcript, not only on the status line.
    expect((await transcript()).join("\n")).toContain("Signed in to fixture.");
  }, 60_000);

  test.skipIf(!tmuxAvailable())("the /mcp menu's Log in signs in, and the server's tools follow", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const traceDir = join(root.home, "tmp");
    mkdirSync(traceDir, { recursive: true });
    // /trace writes a report to $TMPDIR; read the newest once it is complete.
    const captureTrace = async (): Promise<TraceReport> => runTrace(tui!, traceDir);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), TMPDIR: traceDir, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // Started at the person's first `/mcp` command, it wants a login; the status line says so, not the transcript.
    await tui.sendText("/mcp show fixture");
    await tui.waitForText("fixture needs login · /mcp", 15_000);
    expect(await tui.captureFullScrollback()).not.toContain("needs login: /mcp login fixture");
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    // Opening it shows the login as the next step.
    await tui.sendKeys("Enter");
    await tui.waitForText("Its tools show here once you log in.", 15_000);
    await tui.waitForText("  Log in        /mcp login fixture", 5_000);

    // /trace reports the MCP servers, and the one that waits for a login.
    await tui.sendKeys("C-c");
    await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers") && !pane.includes("esc back"), 5_000);
    const waiting = await captureTrace();
    expect(waiting.problems("mcp_server").find((problem) => problem.name === "fixture")?.issue).toBe("needs_login");
    expect(waiting.one("runtime_context").mcp_servers).toBe(1);
    expect(waiting.one("mcp_server")).toMatchObject({ name: "fixture", transport: "http", tools: 0, signed_in: false, needs_login: true });

    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log in        /mcp login fixture", 15_000);
    await tui.sendKeys("Enter");
    // Signed in, the screen loads the tools it couldn't before.
    await tui.waitForText("Echo text through the modern HTTP fixture", 15_000);
    await tui.waitForText("  Log out       /mcp logout fixture", 5_000);
    // Up and signed in, the failure that asked for the login is gone.
    expect(await tui.capturePane()).not.toContain("it needs a login");
    expect(auth.tokenExchanges).toBe(1);
    await tui.sendKeys("C-c");
    await tui.waitForPane((pane) => !pane.includes("esc back"), 5_000);
    // The news waits on the status line for a few seconds, then goes. It was
    // never printed in the transcript, and with nothing wrong the status line
    // says nothing about MCP.
    await tui.waitForText("Signed in to fixture.", 3_000);
    await tui.waitForPane((pane) => !pane.includes("Signed in to fixture."), 10_000);
    expect(await tui.capturePane()).not.toMatch(/mcp \d+\/\d+/);
    const ready = await captureTrace();
    const server = ready.one("mcp_server");
    expect(server).toMatchObject({ name: "fixture", state: "ready", transport: "http", signed_in: true, needs_login: false });
    expect(server.tools).toEqual(expect.any(Number));
    expect(server.error).toBeUndefined();
    expect(ready.problems("mcp_server")).toEqual([]);
    expect(await tui.captureFullScrollback()).not.toContain(ACCESS_INITIAL);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("while a sign-in waits, the server's screen says so and links its address", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 100, height: 40,
      env: { ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log in        /mcp login fixture", 15_000);
    // No browser opens, so the sign-in waits, and the screen says what for in
    // one line, like the transcript: its label links the address.
    await tui.sendKeys("Enter");
    await tui.waitForText("Waiting for the browser. Didn't open? Open the sign-in page.", 10_000);
    const pane = await tui.capturePane();
    expect(pane).not.toContain("/authorize?");
    expect(pane).not.toContain("Its tools show here once you log in.");
    expect(auth.tokenExchanges).toBe(0);
  }, 60_000);

  // An address the screen can't link draws in rows below the heading. With 30
  // combining marks on each of 68 letters, a piece that fits its row takes more
  // than 4096 bytes, and the row must not cut it at that many bytes behind
  // "...", which would lose the end of the address.
  test.skipIf(!tmuxAvailable())("while a sign-in waits, an address the screen can't link draws whole, however many bytes its marks take", async () => {
    const letters = 68;
    const marks = 30;
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { authorizationEndpointMarks: `a${"\u0301".repeat(marks)}`.repeat(letters) });
    const root = createRoot(auth);
    const tapePath = join(root.root, "waiting-marks.fxtape");
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_RECORD: tapePath, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log in        /mcp login fixture", 15_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("Waiting for the browser. Didn't open? Go to:", 10_000);
    // The address's rows, joined, end with the query fx adds after the marks,
    // so the whole address is on the screen, with no "..." in it.
    const pane = await tui.capturePane();
    const rows = pane.split("\n").filter((line) => line.startsWith("    ") && line.trim().length > 0);
    const address = rows.map((row) => row.slice(4).trimEnd()).join("");
    expect(address).toContain("/authorize?marks=a");
    expect(address).toContain("code_challenge_method=S256");
    expect(address).not.toContain("...");
    // fx records a write after the terminal takes it, so the tape can still
    // lack the address the screen shows.
    const markCount = (bytes: Buffer) => bytes.toString("utf8").split("\u0301").length - 1;
    const written = await writtenBytesHolding(tapePath, "every mark of the address", (bytes) => markCount(bytes) >= letters * marks, 10_000);
    expect(markCount(written)).toBeGreaterThanOrEqual(letters * marks);
    expect(tui.isAlive()).toBe(true);
    expect(auth.tokenExchanges).toBe(0);
  }, 60_000);

  // Before, nothing changed on the screen until the address came, which a
  // slow sign-in server makes seconds, and each Enter in the meantime closed
  // the port the browser comes back to, so the sign-in could never finish.
  // On the code before, this fails at "Signing in…".
  test.skipIf(!tmuxAvailable())("Log in says \"Signing in…\" at once, more Enters keep that sign-in, and its address is one link that signs in", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { discoveryDelayMs: 2_000 });
    const root = createRoot(auth);
    const tapePath = join(root.root, "sign-in.fxtape");
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 100, height: 40,
      env: { ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_RECORD: tapePath, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log in        /mcp login fixture", 15_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("Signing in…", 1_500);
    expect(await tui.capturePane()).not.toContain("Waiting for the browser");
    // Pressed again while the sign-in server is slow, then once its address shows.
    await tui.sendKeys("Enter");
    await tui.waitForText("Waiting for the browser. Didn't open? Open the sign-in page.", 15_000);
    await tui.sendKeys("Enter");
    await Bun.sleep(500);

    // The label is one link to the whole address, which the screen doesn't spell out.
    expect(await tui.capturePane()).not.toContain("/authorize?");
    // fx records a write after the terminal takes it, so the tape can still
    // lack the link the screen shows.
    const openLink = /\x1b\]8;id=fx-mcp-sign-in;([^\x1b]+)\x1b\\Open the sign-in page/;
    const written = (await writtenBytesHolding(tapePath, "the sign-in page's link", (bytes) => openLink.test(bytes.toString("utf8")), 15_000)).toString("utf8");
    const link = openLink.exec(written);
    expect(link).not.toBeNull();
    const address = link![1];
    expect(address).toContain("/authorize?");

    // The browser's return reaches the sign-in those Enters kept.
    const redirect = await fetch(address, { redirect: "manual" });
    const back = await fetch(redirect.headers.get("location")!, { signal: AbortSignal.timeout(10_000) });
    expect(back.status).toBe(200);
    // Signed in, the screen offers Log out.
    await tui.waitForText("Log out       /mcp logout fixture", 15_000);
    expect(auth.tokenExchanges).toBe(1);
    expect(auth.requests.filter((r) => r.path === "/.well-known/oauth-authorization-server").length).toBe(1);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("a config change during a sign-in keeps it going, unless it removes that server: then it ends and clears \"Signing in\"", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), FX_NO_OPEN_BROWSER: "1", FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // No browser opens, so the sign-in waits.
    await tui.sendText("/mcp login fixture");
    await tui.waitForText("Sign in to fixture in your browser.", 10_000);
    await tui.waitForText("Signing in to fixture", 10_000);

    // Another server's change leaves this sign-in waiting for its browser.
    await tui.sendText("/mcp add web https://w.example/mcp");
    await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
    await Bun.sleep(1_000);
    expect(await tui.capturePane()).toContain("Signing in to fixture");
    expect(await tui.captureFullScrollback()).not.toContain("Couldn't sign in to fixture");

    // Removing the server it signs in to ends it.
    await tui.sendText("/mcp remove fixture");
    await tui.waitForText("Couldn't sign in to fixture: the MCP config changed before the browser came back.", 10_000);
    // The status line catches up within its 250 ms refresh.
    const clearBy = Date.now() + 2_000;
    while ((await tui.capturePane()).includes("Signing in to fixture") && Date.now() < clearBy) await Bun.sleep(50);
    expect(await tui.capturePane()).not.toContain("Signing in to fixture");
    expect(auth.tokenExchanges).toBe(0);
  }, 60_000);

  // A v1 login taken over would be refreshed by an older fx and this one
  // apart, neither seeing the other's saves, so a server that takes each
  // refresh token once signs both out. fx signs in on its own instead.
  test("a v1 login isn't carried over: the server needs its own login, and v1's store stays as it is", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const v1Store = seedExpiredCredentials(root, auth, Date.now() + 3_600_000);
    const v1Before = readFileSync(v1Store, "utf8");
    const env = v2Env(root);
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(JSON.parse(show.stdout).status).toBe("needs_login");
    expect(auth.requests.some((r) => (r.authorization ?? "").includes(ACCESS_INITIAL))).toBe(false);
    expect(auth.refreshes).toBe(0);
    expect(readFileSync(v1Store, "utf8")).toBe(v1Before);
    expect(existsSync(join(root.home, ".fx", "mcp-credentials", "credentials-v3.json"))).toBe(false);
  }, 60_000);

  // Older builds keep their logins in credentials-v2.json. Those from before
  // version 2 of it read a version-2 document as empty and write it back with
  // only their own login, and every older fx still running refreshes the
  // logins it holds apart from this one. So nothing there is carried over,
  // the server signs in once, and an older fx's writes never reach it.
  test("an older fx's credentials-v2.json is never read or written: the server signs in once, and that fx's rewrites never reach the login", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    const directory = join(root.home, ".fx", "mcp-credentials");
    const older = join(directory, "credentials-v2.json");
    const own = join(directory, "credentials-v3.json");
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    const olderCredential = JSON.stringify({
      access: "older-fx-access", refresh: "older-fx-refresh", expires_at_ms: null, skew_ms: 30_000,
      token_endpoint: `${new URL(auth.url).origin}/token`, revocation_endpoint: null,
      resource: new URL(auth.resource).href, client_id: "older-fx", client_secret: null, method: "none",
    });
    let olderText = JSON.stringify({ version: 2, servers: [{ name: "fixture", url: auth.url, credential: olderCredential }] });
    writeFileSync(older, olderText, { mode: 0o600 });

    // The older login isn't taken: the server needs one of its own.
    const before = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(JSON.parse(before.stdout).status).toBe("needs_login");
    expect(auth.requests.some((r) => (r.authorization ?? "").includes("older-fx-access"))).toBe(false);
    expect(auth.refreshes).toBe(0);
    expect(readFileSync(older, "utf8")).toBe(olderText);
    expect(existsSync(own)).toBe(false);

    // One sign-in, saved in this fx's own store.
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    expect(readFileSync(older, "utf8")).toBe(olderText);
    const signedIn = readFileSync(own, "utf8");
    expect(JSON.parse(signedIn).servers.map((s: { name: string }) => s.name)).toEqual(["fixture"]);

    // An older fx reads its version-2 store as empty and writes it back.
    olderText = JSON.stringify({ version: 1, imported_v1: true, servers: [] });
    writeFileSync(older, olderText, { mode: 0o600 });
    const after = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(after.stderr).toBe("");
    expect(JSON.parse(after.stdout).status).toBe("ready");
    expect(readFileSync(own, "utf8")).toBe(signedIn);
    expect(readFileSync(older, "utf8")).toBe(olderText);
    expect(auth.tokenExchanges).toBe(1);
  }, 60_000);

  test("a refresh refused with HTTP 200 and ok:false, as Slack refuses, needs a new login at once and isn't tried again", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 200, body: { ok: false, error: "invalid_refresh_token" } } });
    const root = createRoot(auth);
    seedV2Credential(root, auth, { expires_at_ms: 0 });
    const env = v2Env(root);
    const started = Date.now();
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(Date.now() - started).toBeLessThan(10_000);
    expect(JSON.parse(show.stdout).status).toBe("needs_login");
    expect(auth.refreshes).toBe(1);
    // The dead refresh token is dropped, so the next run doesn't send it.
    const again = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(JSON.parse(again.stdout).status).toBe("needs_login");
    expect(auth.refreshes).toBe(1);
  }, 60_000);

  test("a refresh that fails for now (503) ends fx mcp show as retrying, keeps the login, and asks for no new one", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 503, body: { error: "temporarily_unavailable" } } });
    const root = createRoot(auth);
    const store = seedV2Credential(root, auth, { expires_at_ms: 0 });
    const env = v2Env(root);
    const started = Date.now();
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(Date.now() - started).toBeLessThan(10_000);
    // A sign-in server that didn't answer says nothing about the login.
    const status = JSON.parse(show.stdout);
    expect(status.status).toBe("retrying");
    expect(status.error).toContain("couldn't be renewed");
    expect(auth.refreshes).toBe(1);
    expect(readFileSync(store, "utf8")).toContain(REFRESH_INITIAL);
  }, 60_000);

  test("a refresh Slack answers with a temporary error at HTTP 200 keeps the login, and fx mcp show says it's retrying", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 200, body: { ok: false, error: "internal_error" } } });
    const root = createRoot(auth);
    const store = seedV2Credential(root, auth, { expires_at_ms: 0 });
    const env = v2Env(root);
    const started = Date.now();
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(Date.now() - started).toBeLessThan(10_000);
    // Only a refusal ends the login; a temporary error leaves it for the next try.
    const status = JSON.parse(show.stdout);
    expect(status.status).toBe("retrying");
    expect(status.error).toContain("couldn't be renewed");
    expect(auth.refreshes).toBe(1);
    expect(readFileSync(store, "utf8")).toContain(REFRESH_INITIAL);
  }, 60_000);

  // Slack refreshes a PKCE app's tokens without its secret only for a
  // localhost redirect, so fx's Slack app signs in with one.
  test("Slack signs in as fx's Slack app at Slack's own page, with a localhost redirect on its port and the app's scopes, and refreshes without a secret", async () => {
    upstream = startModernMcpHttpFixture("json");
    // Slack's 401 names one of its own scopes; the login asks for it with
    // the app's, so it adds nothing here.
    auth = startAuthFixture(upstream.url, { slackBridgeClientId: FX_SLACK_CLIENT_ID, slackLocalhostRedirect: true, challengeScope: "chat:write" });
    const root = createRoot(auth, true, "http", auth.url, true, FX_SLACK_CLIENT_ID);
    // fx's Slack app with no scopes of the config's own, on a free port.
    const probe = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response() });
    const port = probe.port;
    probe.stop(true);
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.oauth = { client_id: FX_SLACK_CLIENT_ID, callback_port: port };
    writeFileSync(profilePath, JSON.stringify(profile));
    const standIn = new URL(auth.url).origin;
    const env = { ...v2Env(root), FX_TEST_SLACK_ORIGIN: standIn };
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(login.stdout).toContain("Signed in to fixture.");
    // The browser goes to Slack's own page; nothing asks fx.sh.
    const opened = new URL(readFileSync(root.openLog, "utf8").trim());
    expect(opened.origin).toBe(standIn);
    expect(opened.pathname).toBe("/authorize");
    expect(opened.searchParams.get("client_id")).toBe(FX_SLACK_CLIENT_ID);
    expect(opened.searchParams.get("redirect_uri")).toBe(`http://localhost:${port}/callback`);
    // fx adds offline_access when the authorization server lists it, as
    // the stand-in does; Slack doesn't list it.
    expect(opened.searchParams.get("scope")!.split(" ").filter((x) => x !== "offline_access").sort()).toEqual([
      "channels:history", "channels:read", "channels:write", "chat:write", "emoji:read", "files:write",
      "groups:history", "groups:read", "im:history", "im:read", "mpim:history", "mpim:read",
      "search:read.im", "search:read.mpim", "search:read.private", "search:read.public", "search:read.users", "users:read",
    ]);
    expect(auth.requests.some((r) => r.path.startsWith("/api/slack/"))).toBe(false);
    expect(auth.tokenExchanges).toBe(1);
    // Its token runs out: the refresh goes without a secret, and the server is ready.
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    const store = JSON.parse(readFileSync(storePath, "utf8"));
    const credential = JSON.parse(store.servers[0].credential);
    expect(credential.client_secret).toBeNull();
    store.servers[0].credential = JSON.stringify({ ...credential, expires_at_ms: 0 });
    writeFileSync(storePath, JSON.stringify(store), { mode: 0o600 });
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.stderr).toBe("");
    expect(JSON.parse(show.stdout).status).toBe("ready");
    expect(auth.refreshes).toBe(1);
    const refresh = auth.requests.find((r) => r.path === "/token" && new URLSearchParams(r.body).get("grant_type") === "refresh_token");
    expect(new URLSearchParams(refresh!.body).get("client_secret")).toBeNull();
  }, 60_000);

  test("a sign-in whose fixed callback port is taken says so, and sends nothing", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const taken = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("taken") });
    try {
      const profilePath = join(root.home, ".fx", "mcp.json");
      const profile = JSON.parse(readFileSync(profilePath, "utf8"));
      profile.mcp.fixture.oauth.callback_port = taken.port;
      writeFileSync(profilePath, JSON.stringify(profile));
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
      expect(login.code).toBe(1);
      expect(login.stderr).toBe(`Couldn't sign in to fixture: port ${taken.port} is in use, maybe by another app signing in. Try again once it's free.\n`);
      expect(existsSync(root.openLog)).toBe(false);
      expect(auth.tokenExchanges).toBe(0);
    } finally {
      taken.stop(true);
    }
  }, 60_000);

  test("a server that only names fx's Slack app signs in on its own, never as fx's Slack app", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    // A stand-in for Slack at another origin, which must never be asked.
    const bridgeRequests: string[] = [];
    const bridge = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        bridgeRequests.push(new URL(request.url).pathname);
        return new Response("not found", { status: 404 });
      },
    });
    try {
      const root = createRoot(auth, true, "http", auth.url, true, FX_SLACK_CLIENT_ID);
      const env = { ...v2Env(root), FX_TEST_SLACK_ORIGIN: `http://127.0.0.1:${bridge.port}` };
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect(bridgeRequests).toEqual([]);
      // The browser goes to the server's own page, with fx's own loopback redirect.
      const opened = new URL(readFileSync(root.openLog, "utf8").trim());
      expect(opened.origin).toBe(new URL(auth.url).origin);
      expect(opened.pathname).toBe("/authorize");
      expect(opened.searchParams.get("redirect_uri")).toMatch(/^http:\/\/127\.0\.0\.1:\d+\/callback$/);
      // The code comes back to fx on 127.0.0.1 and is redeemed with that redirect.
      const token = auth.requests.find(r => r.path === "/token");
      expect(new URLSearchParams(token!.body).get("redirect_uri")).toBe(opened.searchParams.get("redirect_uri"));
      expect(login.stderr).toBe("");
      expectExit0(login);
      expect(login.stdout).toContain("Signed in to fixture.");
      expect(auth.tokenExchanges).toBe(1);
    } finally {
      bridge.stop(true);
    }
  }, 60_000);

  test("a token with a CR LF in it fails the sign-in, is never saved, and never reaches a header", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { accessTokenSuffix: "\r\nX-Injected: 1" });
    const root = createRoot(auth);
    const env = v2Env(root);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.signal).toBeNull();
    expect(login.code).toBe(1);
    expect(login.stderr).toBe("Couldn't sign in to fixture: it didn't accept the sign-in (its token has characters OAuth doesn't allow).\n");
    expect(auth.tokenExchanges).toBe(1);
    expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(JSON.parse(show.stdout).status).toBe("needs_login");
    expect(auth.requests.some(r => (r.authorization ?? "").includes(ACCESS_INITIAL))).toBe(false);
  }, 60_000);

  test("a saved login whose token has a CR LF doesn't crash fx; the server needs a login again", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    // The saved token gains a CR LF, as an older fx could have saved it.
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    const store = JSON.parse(readFileSync(storePath, "utf8"));
    const saved = JSON.parse(store.servers[0].credential);
    saved.access += "\r\nX-Injected: 1";
    store.servers[0].credential = JSON.stringify(saved);
    writeFileSync(storePath, JSON.stringify(store));
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(show.signal).toBeNull();
    expect(show.code).toBe(1);
    expect(JSON.parse(show.stdout).status).toBe("needs_login");
    expect(auth.requests.some(r => (r.authorization ?? "").includes("X-Injected"))).toBe(false);
  }, 60_000);

  test("a login store a newer fx saved is never written over, and login and logout say why they can't", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    // A newer fx saves the same store as version 2.
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    writeFileSync(storePath, JSON.stringify({ ...JSON.parse(readFileSync(storePath, "utf8")), version: 3 }));
    const before = readFileSync(storePath, "utf8");
    const unreadable = "fx can't read the saved MCP sign-ins in ~/.fx/mcp-credentials/credentials-v3.json. A newer fx saved them, or they're damaged; fix or delete them, then try again.\n";

    expect((await runFx(["mcp", "list", "--json"], { cwd: root.workspace, env })).code).toBe(0);
    const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(logout.stderr).toBe(`Can't sign out of fixture: ${unreadable}`);
    expect(logout.code).toBe(1);
    const login = await runFx(["mcp", "login", "--no-browser", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.stderr).toBe(`Can't sign in to fixture: ${unreadable}`);
    expect(login.code).toBe(1);
    expect(readFileSync(storePath, "utf8")).toBe(before);
    expect(auth.tokenExchanges).toBe(1);
  }, 60_000);

  // Before, a store fx couldn't read, here one a newer fx saved, left the
  // server asking for a sign-in, which couldn't be saved there either.
  test("a server whose saved logins fx can't read is down for that reason, not asked to sign in", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    writeFileSync(storePath, JSON.stringify({ ...JSON.parse(readFileSync(storePath, "utf8")), version: 3 }));
    const why = "~/.fx/mcp-credentials/credentials-v3.json couldn't be read: a newer fx saved it, or it's damaged";

    const shown = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(shown.stdout).toMatch(/status +failed/);
    expect(shown.stdout).toContain(`error      ${why}`);
    expect(shown.stdout).not.toContain("needs login");
    expect(shown.stdout).not.toContain("login fixture");
    expect(shown.code).toBe(1);
    const json = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(JSON.parse(json.stdout)).toMatchObject({ name: "fixture", status: "failed", error: why, tools: [] });
    expect(json.code).toBe(1);
  }, 60_000);

  // Before, a server a reload added read its login from a store fx could no
  // longer read, found none, and asked for a sign-in that couldn't be saved.
  test.skipIf(!tmuxAvailable())("a server a reload adds while fx can't read its saved logins is down for that reason, not asked to sign in", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    seedV2Credential(root, auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 140, height: 36,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // The host read the store when it started; a newer fx saves it now.
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    writeFileSync(storePath, JSON.stringify({ ...JSON.parse(readFileSync(storePath, "utf8")), version: 3 }));
    await tui.sendText(`/mcp add --no-login web ${auth.url}`);
    await tui.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
    await tui.waitForText("web failed · /mcp", 15_000);
    expect(await tui.capturePane()).not.toContain("web needs login");
    expect(auth.authorizationRequests).toBe(0);
  }, 60_000);

  // Only the server whose saved login couldn't be read reads the store again before it asks for a login. Here a
  // reload adds `web` while the store can't be read; the store then reads again, and the fixture's own refresh is
  // refused. That is the fixture's own drop, said once with its notice, not a record another fx left; and `web`
  // still takes the login saved for it when it reads the store.
  test.skipIf(!tmuxAvailable())("a server's own refused refresh says so once while another server's saved login went unread, and that one takes its login later", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    let notices = -1;
    const report = await traceOfSignIn(root, async (session) => {
      await callNumber(1);
      // A newer fx saves the store: the reload that adds `web` can't read it, and `web` is down for that.
      const saved = JSON.parse(readFileSync(storePath, "utf8"));
      writeFileSync(storePath, JSON.stringify({ ...saved, version: 3 }), { mode: 0o600 });
      await session.waitForComposer(5_000);
      await session.sendText(`/mcp add --no-login web ${auth!.url}`);
      await session.waitForText("Added web to ~/.fx/mcp.json.", 10_000);
      await session.waitForText("web failed · /mcp", 15_000);
      // The store reads again, and holds a login for `web` too, with a token the server takes.
      const own = JSON.parse(saved.servers[0].credential);
      const webCredential = { ...own, access: own.access === ACCESS_INITIAL ? ACCESS_REFRESHED : ACCESS_INITIAL };
      saved.servers.push({ name: "web", url: auth!.url, credential: JSON.stringify(webCredential) });
      writeFileSync(storePath, JSON.stringify(saved), { mode: 0o600 });
      // The fixture's own token stops working, and its refresh is refused.
      auth!.validTokens.delete(own.access);
      options.rejectRefresh = true;
      await callNumber(2);
      // `web` reads the store now, and takes its login.
      await session.waitForComposer(5_000);
      await session.sendText("/mcp list");
      await session.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
      await session.waitForText(/web +~\/\.fx\/mcp\.json +http +(connecting|ready)/, 15_000);
      await session.waitForComposer(10_000);
      notices = await noticesIn(session);
    }, callScript(2), 200);
    expect(auth.refreshes).toBe(1);
    expect(refusedRefreshEvents(report)).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
    // The login worked until its refresh was refused: one drop notice.
    expect(notices).toBe(1);
    expect(problemOf(report)?.reason).toBe("refresh_refused");
    expect(signInEvents(report).filter((event) => event.server === "web").at(-1)).toEqual({ server: "web", kind: "signed_in", reason: "none" });
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a login made by another fx process reaches a running shell", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 40, env });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +needs login/, 15_000);
    // Another fx with the same profile signs in.
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    expect(auth.tokenExchanges).toBe(1);
    await tui.waitForComposer(5_000);
    await tui.sendText("/mcp list");
    const listPane = await tui.waitForText(/fixture +~\/\.fx\/mcp\.json +http +(connecting|ready)/, 15_000);
    // The shell took that login and never signed in itself.
    expect(listPane).toContain("Signed in to fixture.");
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +ready/, 15_000);
    expect(auth.tokenExchanges).toBe(1);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a login another fx process saved that the server can't use isn't announced, and the server still needs one", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 40, env });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +needs login/, 15_000);
    // Another fx saves a login whose token would break its header.
    seedV2Credential(root, auth, { access: "at\r\n1" });
    await tui.waitForComposer(5_000);
    await tui.sendText("/mcp show fixture");
    const pane = await tui.waitForText(/status +needs login[\s\S]*status +needs login/, 15_000);
    expect(pane).not.toContain("Signed in to fixture.");
    expect(auth.tokenExchanges).toBe(0);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a login another fx process made before the shell first used the server is used at once", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 40, env });
    await tui.waitForComposer(15_000);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +ready/, 15_000);
    expect(auth.tokenExchanges).toBe(1);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a saved login the server no longer takes is tried once, not again and again", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    // The server stops taking that login, and its refresh.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    tui = await TmuxSession.create({ isolated: true, cwd: root.workspace, width: 120, height: 40, env });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +needs login/, 15_000);
    const settled = auth.requests.length;
    await Bun.sleep(2_000);
    expect(auth.requests.length - settled).toBeLessThan(3);
    // Asked again, the shell doesn't take that login a second time.
    const before = auth.requests.length;
    await tui.waitForComposer(5_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/status +needs login[\s\S]*status +needs login/, 15_000);
    expect(auth.requests.length).toBe(before);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("the model's call after a login made by another fx process works without a restart", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean; rotateAuthorizationToken?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      // A selected tool lasts for its turn, so each turn selects it again.
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("It needs a login."),
      fakeGatewayToolCall("select3", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("third", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "third" } }),
      fakeGatewayFinalText("Third call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // The server stops taking that login and its refresh, so the next call needs a login.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("It needs a login.", 20_000);
    // Another fx with the same profile signs in, and gets a new token.
    options.rotateAuthorizationToken = true;
    auth.validTokens.add(ACCESS_REFRESHED);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    // The model tries again, as the needs-login text tells it to.
    await tui.waitForComposer(5_000);
    await tui.sendText("Try again.");
    await tui.waitForText("Third call done.", 20_000);
    const calls = auth.requests.filter((r) => r.body.includes("\"tools/call\""));
    expect(calls.at(-1)?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
    expect(calls.at(-1)?.body).toContain("third");
  }, 90_000);

  test.skipIf(!tmuxAvailable())("a login another fx process saved stays when the shell's own is refused, and the shell takes it", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean; rotateAuthorizationToken?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
      fakeGatewayToolCall("select3", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("third", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "third" } }),
      fakeGatewayFinalText("Third call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // Another fx signs in again and saves a new token; the server then takes
    // only that one, and refuses the shell's refresh.
    options.rotateAuthorizationToken = true;
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    auth.validTokens.clear();
    auth.validTokens.add(ACCESS_REFRESHED);
    options.rejectRefresh = true;
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Second call done.", 20_000);
    // The shell's own login was refused, and the other fx's stays saved.
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_REFRESHED);
    await tui.waitForComposer(5_000);
    await tui.sendText("Try again.");
    await tui.waitForText("Third call done.", 20_000);
    const calls = auth.requests.filter((r) => r.body.includes("\"tools/call\""));
    expect(calls.at(-1)?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("the shell's own refreshed login, when refused, is removed by that shell", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    // The first token stops working, so the shell refreshes and saves the new one.
    auth.validTokens.delete(ACCESS_INITIAL);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    expect(auth.refreshes).toBe(1);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_REFRESHED);
    // Then that one stops too, and its refresh is refused.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Second call done.", 20_000);
    expect(JSON.parse(readFileSync(storePath, "utf8")).servers).toEqual([]);
    // The trace says why the login went, and holds no token.
    const trace = readFileSync(root.trace, "utf8");
    expect(trace).toContain("MCP login dropped server=fixture reason=refresh refused status=400 error=invalid_grant");
    expect(trace).toContain("MCP login dropped server=fixture saved=removed");
    for (const token of [ACCESS_INITIAL, ACCESS_REFRESHED, REFRESH_INITIAL, REFRESH_ROTATED]) expect(trace).not.toContain(token);
    // Its screen says it needs a login, not that it's signed in, and offers
    // no sign-out of a login that's gone.
    await tui.waitForComposer(5_000);
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log in        /mcp login fixture", 15_000);
    const screen = await tui.capturePane();
    expect(screen).toMatch(/ status +needs login/);
    expect(screen).not.toContain("signed in");
    // The transcript's notice names the refused saved login; the screen's status doesn't hold one.
    expect(screen).not.toMatch(/ status +.*saved login/);
    expect(screen).not.toContain("Log out");
  }, 90_000);

  // A sign-in in the shell saves its login, then gives the server fresh flags that keep the saved login's
  // digest, so its first refresh never takes its own saved login for another fx's, and a logout in another fx
  // stops it from saving a refreshed login again.
  async function shellSignedIn() {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("call", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "after login" } }),
      fakeGatewayFinalText("Call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("/mcp login fixture");
    await tui.waitForText("Signed in to fixture.", 20_000);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_INITIAL);
    await tui.waitForComposer(10_000);
    return { root, env, storePath };
  }

  test.skipIf(!tmuxAvailable())("a login made in the shell refreshes as its own when its token stops working", async () => {
    const { storePath } = await shellSignedIn();
    auth.validTokens.delete(ACCESS_INITIAL);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("Call done.", 20_000);
    expect(auth.refreshes).toBe(1);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_REFRESHED);
  }, 90_000);

  test.skipIf(!tmuxAvailable())("a login made in the shell stays logged out after another fx logs out of it", async () => {
    const { root, env, storePath } = await shellSignedIn();
    expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    expect(readFileSync(storePath, "utf8")).not.toContain(ACCESS_INITIAL);
    auth.validTokens.delete(ACCESS_INITIAL);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("Call done.", 20_000);
    // The shell signs out too: it refreshes nothing, and no login comes back to the store.
    expect(auth.refreshes).toBe(0);
    expect(readFileSync(storePath, "utf8")).not.toContain(ACCESS_REFRESHED);
  }, 90_000);

  // A second login whose save failed must not keep the first login's digest, or a logout takes the saved first
  // login for the one the shell holds and revokes only the second.
  test.skipIf(!tmuxAvailable())("a logout after a second login whose save failed revokes both logins", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rotateAuthorizationToken?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    // The first login is saved.
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    // The shell signs in again and gets a second login, which it can't save: another fx keeps the store busy.
    options.rotateAuthorizationToken = true;
    const holder = await holdStoreLock(root, 30);
    try {
      await tui.sendText("/mcp login fixture");
      await tui.waitForText("Signed in to fixture.", 30_000);
      await tui.waitForText("Couldn't save fixture's new login", 30_000);
    } finally {
      holder.kill();
    }
    expect(readFileSync(storePath, "utf8")).toContain(REFRESH_INITIAL);
    await tui.waitForComposer(10_000);
    await tui.sendText("/mcp logout fixture");
    await tui.waitForText("Signed out of fixture", 20_000);
    // The logout ends once its revocations are answered. Both logins stay valid at the server until each is
    // revoked: the one the shell holds, and the one saved.
    expect(revokedTokens(auth).sort()).toEqual([REFRESH_INITIAL, REFRESH_ROTATED].sort());
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a second login whose save failed stays logged out after another fx logs out of the first", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rotateAuthorizationToken?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("call", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "after logout" } }),
      fakeGatewayFinalText("Call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    // The shell signs in again and gets a second login, which it can't save: another fx keeps the store busy.
    options.rotateAuthorizationToken = true;
    const holder = await holdStoreLock(root, 30);
    try {
      await tui.sendText("/mcp login fixture");
      await tui.waitForText("Signed in to fixture.", 30_000);
      await tui.waitForText("Couldn't save fixture's new login", 30_000);
    } finally {
      holder.kill();
    }
    // Another fx logs out of the saved first login.
    expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    expect(readFileSync(storePath, "utf8")).not.toContain(REFRESH_INITIAL);
    // The shell's second login stops working: the shell signs out too, refreshes nothing, and saves no login.
    auth.validTokens.delete(ACCESS_REFRESHED);
    await tui.waitForComposer(10_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("Call done.", 20_000);
    expect(auth.refreshes).toBe(0);
    expect(JSON.parse(readFileSync(storePath, "utf8")).servers).toEqual([]);
  }, 120_000);

  // A second sign-in whose save also fails keeps the saved login the first replaced. After a logout in another
  // fx, the shell saves no login back; with the first login still saved, the shell refreshes its own and does
  // not take that one back.
  async function twoFailedSignIns() {
    upstream = startModernMcpHttpFixture("json");
    const options: { rotateAuthorizationToken?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("call", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "after two sign-ins" } }),
      fakeGatewayFinalText("Call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    // The shell signs in twice more while another fx keeps the store busy, so neither login is saved.
    options.rotateAuthorizationToken = true;
    const notSaved = (scrollback: string) => scrollback.split("Couldn't save fixture's new login").length - 1;
    const holder = await holdStoreLock(root, 60);
    try {
      for (const times of [1, 2]) {
        await tui.waitForComposer(10_000);
        await tui.sendText("/mcp login fixture");
        await tui.waitForStableScrollback((scrollback) => notSaved(scrollback) >= times, 30_000);
      }
    } finally {
      holder.kill();
    }
    expect(readFileSync(storePath, "utf8")).toContain(REFRESH_INITIAL);
    return { root, env, storePath };
  }

  test.skipIf(!tmuxAvailable())("two sign-ins whose saves failed stay logged out after another fx logs out of the first login", async () => {
    const { root, env, storePath } = await twoFailedSignIns();
    expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    auth.validTokens.delete(ACCESS_REFRESHED);
    await tui.waitForComposer(10_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("Call done.", 20_000);
    // The shell signs out too: it refreshes nothing, and saves no login.
    expect(auth.refreshes).toBe(0);
    expect(JSON.parse(readFileSync(storePath, "utf8")).servers).toEqual([]);
  }, 150_000);

  test.skipIf(!tmuxAvailable())("two sign-ins whose saves failed refresh the shell's own login, not the first one still saved", async () => {
    await twoFailedSignIns();
    const before = auth.requests.length;
    auth.validTokens.delete(ACCESS_REFRESHED);
    await tui.waitForComposer(10_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("Call done.", 20_000);
    // The first login is the one the sign-ins replaced: the shell never sends it, and refreshes its own.
    expect(auth.requests.slice(before).some((r) => r.authorization === `Bearer ${ACCESS_INITIAL}`)).toBe(false);
    expect(auth.refreshes).toBe(1);
  }, 150_000);

  // A login that asked for more access still works for what it had, so when it drops later, that is news:
  // the transcript says so once, as for any other drop.
  test.skipIf(!tmuxAvailable())("a login that asked for more access and then drops says so once", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    rmSync(root.openLog, { force: true });
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
      fakeGatewayToolCall("select3", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("third", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "third" } }),
      fakeGatewayFinalText("Third call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 200, height: 50,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // The server asks for more access: the login stays, and no drop is said.
    auth.askForMoreScopes("tools.write");
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Second call done.", 20_000);
    await tui.waitForText("fixture needs login · more access needed · /mcp", 10_000);
    const notice = /fixture needs login: The sign-in server refused to renew the saved login \(invalid_grant\) on [A-Z][a-z]{2} \d{1,2} at \d{2}:\d{2}\. To log in again, run \/mcp login fixture\./;
    expect(await tui.captureFullScrollback()).not.toMatch(notice);
    // Then its token stops working and the refresh is refused: the login drops.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it a third time.");
    await tui.waitForReplyAndTurnEnd("Third call done.", 20_000);
    await tui.waitForText(notice, 10_000);
    await tui.waitForText("fixture needs login · renewal refused · /mcp", 10_000);
    expect((await tui.captureFullScrollback()).match(new RegExp(notice.source, "g"))?.length).toBe(1);
    expect(existsSync(root.openLog)).toBe(false);
  }, 120_000);

  /** A model that makes one tool call of the fixture for each prompt, and says "Call N done." after call N. */
  const callScript = (calls: number) => {
    const script: FakeGatewayResponse[] = [];
    for (let n = 1; n <= calls; n++) {
      script.push(fakeGatewayToolCall(`select${n}`, "toolbox", { open: "mcp_fixture_echo" }));
      script.push(fakeGatewayToolCall(`call${n}`, "toolbox", { run: "mcp_fixture_echo", arguments: { text: `call ${n}` } }));
      script.push(fakeGatewayFinalText(`Call ${n} done.`));
    }
    return script;
  };
  /** Asks the shell for call `n` of `callScript`, and waits for its turn to end. */
  const callNumber = async (n: number) => {
    await tui!.waitForComposer(10_000);
    await tui!.sendText(`Call number ${n}.`);
    await tui!.waitForReplyAndTurnEnd(`Call ${n} done.`, 20_000);
  };
  /** A shell signed in to the fixture whose model makes `callScript(calls)`'s calls. */
  const shellWithCalls = async (root: ReturnType<typeof createRoot>, env: ReturnType<typeof v2Env>, calls: number) => {
    gateway = startFakeGateway(callScript(calls), { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 200, height: 50,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    return callNumber;
  };
  /** The fixture's sign-in events in `report`: after a step-up and then a drop, the drop's reason is the last, and named once. */
  const expectDropNamedOnce = (report: TraceReport) => {
    const events = signInEvents(report).filter((event) => event.server === "fixture");
    expect(events.filter((event) => event.reason === "refresh_refused")).toEqual([{ server: "fixture", kind: "needs_login", reason: "refresh_refused" }]);
    expect(events.at(-1)).toEqual({ server: "fixture", kind: "needs_login", reason: "refresh_refused" });
    expect(problemOf(report)?.reason).toBe("refresh_refused");
  };
  const RENEWAL_REFUSED_NOTICE = /fixture needs login: The sign-in server refused to renew the saved login \(invalid_grant\) on [A-Z][a-z]{2} \d{1,2} at \d{2}:\d{2}\. To log in again, run \/mcp login fixture\./;
  const noticesIn = async (session: TmuxSession) =>
    (await session.captureFullScrollback()).match(new RegExp(RENEWAL_REFUSED_NOTICE.source, "g"))?.length ?? 0;
  const toolCalls = () => auth!.requests.filter((r) => r.body.includes("\"tools/call\"")).length;

  // A login that asked for more access is still the shell's own. When another fx drops it, `/mcp list`
  // finds it gone and says why, once, with no call needed (`Runtime.pickUpLogin`, `lostHeldLogin`).
  // No request follows, so the drop's reason reaches `/trace` from the record (`Runtime.sayDropReason`).
  test.skipIf(!tmuxAvailable())("a login that asked for more access, then another fx dropped it, says why at /mcp list, once and with no call", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    let callsBefore = 0;
    const report = await traceOfSignIn(root, async (session) => {
      await callNumber(1);
      auth!.askForMoreScopes("tools.write");
      await callNumber(2);
      await session.waitForText("fixture needs login · more access needed · /mcp", 10_000);
      // Another fx's refresh is refused, and it drops the login both hold, with the record of why.
      auth!.validTokens.clear();
      options.rejectRefresh = true;
      const other = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect(JSON.parse(other.stdout).error).toMatch(RENEWAL_REFUSED);
      callsBefore = toolCalls();
      await session.waitForComposer(5_000);
      await session.sendText("/mcp list");
      await session.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
      await session.waitForText(RENEWAL_REFUSED_NOTICE, 10_000);
      await session.waitForText("fixture needs login · renewal refused · /mcp", 10_000);
      expect(await noticesIn(session)).toBe(1);
      // `/mcp` then names the drop, not the step-up.
      await session.waitForComposer(5_000);
      await session.sendText("/mcp");
      await session.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 1, 10_000);
      await session.waitForText(/ fixture +needs login · renewal refused/, 10_000);
      expect(await session.capturePane()).not.toContain("more access needed");
      await session.sendKeys("C-c");
      await session.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers"), 5_000);
      await session.waitForComposer(5_000);
    }, callScript(2), 200);
    expect(toolCalls()).toBe(callsBefore);
    expect(auth.refreshes).toBe(1);
    expectDropNamedOnce(report);
  }, 120_000);

  // A login that asked for more access is still the shell's own. When another fx drops it while a call is
  // out, that call's refresh finds it gone and says why, once (`Runtime.tryRefresh`).
  test.skipIf(!tmuxAvailable())("a shell whose login asked for more access, then another fx dropped it during a call, says so once", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const report = await traceOfSignIn(root, async (session) => {
      await callNumber(1);
      auth!.askForMoreScopes("tools.write");
      await callNumber(2);
      await session.waitForText("fixture needs login · more access needed · /mcp", 10_000);
      expect(await noticesIn(session)).toBe(0);
      // The token stops working. The shell's next call goes out while the login is still saved, and waits;
      // meanwhile another fx's refresh is refused, and it drops the login both hold.
      auth!.validTokens.clear();
      options.rejectRefresh = true;
      const hold = auth!.holdNextToolCall();
      await session.waitForComposer(10_000);
      await session.sendText("Call number 3.");
      try {
        await hold.arrived;
        const other = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
        expect(JSON.parse(other.stdout).error).toMatch(RENEWAL_REFUSED);
      } finally {
        hold.release();
      }
      await session.waitForReplyAndTurnEnd("Call 3 done.", 20_000);
      await session.waitForText(RENEWAL_REFUSED_NOTICE, 10_000);
      await session.waitForText("fixture needs login · renewal refused · /mcp", 10_000);
      // The shell sent no refresh of its own: it found the login gone.
      expect(auth!.refreshes).toBe(1);
      expect(await noticesIn(session)).toBe(1);
      await callNumber(4);
      expect(await noticesIn(session)).toBe(1);
      await session.waitForComposer(5_000);
    }, callScript(4), 200);
    // The record named the drop when the refresh found the login gone; the refusal the call got after adds none.
    expectDropNamedOnce(report);
  }, 120_000);

  // A logout ends what a drop said: once the shell is signed out, the server's next refusal asks for a login again.
  test.skipIf(!tmuxAvailable())("a logout after a dropped login needs a login again at the server's next refusal", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const call = await shellWithCalls(root, env, 2);
    // The token stops working and its refresh is refused: the login drops.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await call(1);
    await tui!.waitForText(RENEWAL_REFUSED_NOTICE, 10_000);
    await tui!.waitForComposer(10_000);
    await tui!.sendText("/mcp logout fixture");
    await tui!.waitForText("fixture wasn't signed in.", 10_000);
    // The next call goes out with no login, and the server refuses it.
    await call(2);
    await tui!.waitForText("fixture needs login · /mcp", 10_000);
    await tui!.waitForComposer(10_000);
    await tui!.sendText("/mcp list");
    await tui!.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login/, 10_000);
    expect(await tui!.capturePane()).not.toMatch(/fixture +~\/\.fx\/mcp\.json +http +ready/);
    expect(await noticesIn(tui!)).toBe(1);
  }, 120_000);

  // The next call after another fx drops a stepped-up login finds it gone (`Runtime.pickUpLogin`), and goes out
  // with no login. The refusal it gets names no reason of its own, so `/trace` still names the drop once,
  // whether `/mcp list` found the drop first or the call did.
  for (const [how, listFirst] of [["a call", false], ["/mcp list and then a call", true]] as const) {
    test.skipIf(!tmuxAvailable())(`a login that asked for more access, then another fx dropped it, names the drop once in /trace after ${how}`, async () => {
      upstream = startModernMcpHttpFixture("json");
      const options: { rejectRefresh?: boolean } = {};
      auth = startAuthFixture(upstream.url, options);
      const root = createRoot(auth);
      const env = v2Env(root);
      expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
      const report = await traceOfSignIn(root, async (session) => {
        await callNumber(1);
        auth!.askForMoreScopes("tools.write");
        await callNumber(2);
        await session.waitForText("fixture needs login · more access needed · /mcp", 10_000);
        // Another fx's refresh is refused, and it drops the login both hold, with the record of why.
        auth!.validTokens.clear();
        options.rejectRefresh = true;
        const other = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
        expect(JSON.parse(other.stdout).error).toMatch(RENEWAL_REFUSED);
        if (listFirst) {
          await session.waitForComposer(5_000);
          await session.sendText("/mcp list");
          await session.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
        }
        await callNumber(3);
        await session.waitForText(RENEWAL_REFUSED_NOTICE, 10_000);
        await session.waitForText("fixture needs login · renewal refused · /mcp", 10_000);
        expect(await noticesIn(session)).toBe(1);
        await session.waitForComposer(5_000);
      }, callScript(3), 200);
      // The shell sent no refresh of its own: the other fx's refusal dropped the login.
      expect(auth.refreshes).toBe(1);
      expectDropNamedOnce(report);
    }, 120_000);
  }

  // Another fx logs out of a login that asked for more access. The shell signs out too, and needs no login it
  // knows of yet, so `/mcp show` shows the server ready with its tools, as its status says
  // (`Runtime.needsLoginAfterPickUp`), not an empty list for a login it doesn't need.
  test.skipIf(!tmuxAvailable())("a login that asked for more access, then another fx logged out of it, still shows the server's tools in /mcp show", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const call = await shellWithCalls(root, env, 2);
    await call(1);
    auth.askForMoreScopes("tools.write");
    await call(2);
    await tui!.waitForText("fixture needs login · more access needed · /mcp", 10_000);
    expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    await tui!.waitForComposer(5_000);
    await tui!.sendText("/mcp show fixture");
    const shown = await tui!.waitForText(/tools +1\n/, 15_000);
    expect(shown).toMatch(/status +ready/);
    expect(shown).toMatch(/\becho\b/);
  }, 120_000);

  /** The prompt, as JSON text, of the first model request whose body holds `text`, so a menu line is matched with its `\n`. */
  const promptWith = (text: string) => {
    const request = gateway!.requests.find((entry) => entry.body.includes(text));
    if (!request) throw new Error(`no model request holds ${text}`);
    return JSON.stringify((JSON.parse(request.body) as { prompt: unknown }).prompt);
  };
  /** Starts a new conversation in the shell and sends `Say <word>.`, whose reply is `reply`. */
  const newConversation = async (word: string, reply: string) => {
    await tui!.waitForComposer(10_000);
    await tui!.sendText("/new");
    await tui!.waitForStableComposer(10_000);
    await tui!.sendText(`Say ${word}.`);
    await tui!.waitForReplyAndTurnEnd(reply, 20_000);
  };
  /** The files fx keeps the servers' tool names in for the next launch (`saved_tool_names.zig`). */
  const keptToolNames = (root: ReturnType<typeof createRoot>) => {
    const dir = join(root.home, ".fx", "mcp-tools");
    return existsSync(dir) ? readdirSync(dir) : [];
  };
  /** A model that makes `callScript(calls)`'s calls, then says each of `replies`, one for each prompt. */
  const shellWithReplies = async (root: ReturnType<typeof createRoot>, env: ReturnType<typeof v2Env>, calls: number, replies: string[]) => {
    gateway = startFakeGateway([...callScript(calls), ...replies.map((reply) => fakeGatewayFinalText(reply))], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 200, height: 50,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
  };
  const NAMED_ALONE = "- fixture\\n";
  const NAMED_WITH_TOOLS = "- fixture (1 tool): echo\\n";

  // A logout ends the login that read the server's list, and that list may hold tools the next login, maybe of
  // another account, can't see. A conversation that starts after it names the server alone, and the names kept for
  // the next launch stay gone (`Runtime.knownTools`, `Runtime.keepToolNames`). A new login's check reads the list
  // again, and the next conversation names its tools.
  test.skipIf(!tmuxAvailable())("after /mcp logout a new conversation's menu names the server alone, and after a new login its tools again", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    await shellWithReplies(root, env, 1, ["Signed in done.", "Signed out done.", "Signed in again done."]);
    // The call loads the list into the runtime and the catalog.
    await callNumber(1);
    await newConversation("SIGNED_IN", "Signed in done.");
    expect(promptWith("SIGNED_IN")).toContain(NAMED_WITH_TOOLS);
    await tui!.waitForComposer(10_000);
    await tui!.sendText("/mcp logout fixture");
    await tui!.waitForText("Signed out of fixture.", 15_000);
    await newConversation("SIGNED_OUT", "Signed out done.");
    expect(promptWith("SIGNED_OUT")).toContain(NAMED_ALONE);
    expect(promptWith("SIGNED_OUT")).not.toContain("- fixture (1 tool)");
    expect(keptToolNames(root)).toEqual([]);
    await tui!.waitForComposer(10_000);
    await tui!.sendText("/mcp login fixture");
    await tui!.waitForText("Signed in to fixture.", 20_000);
    await newConversation("SIGNED_IN_AGAIN", "Signed in again done.");
    expect(promptWith("SIGNED_IN_AGAIN")).toContain(NAMED_WITH_TOOLS);
  }, 120_000);

  // The server refuses the login after a call loaded its list into the catalog. A conversation that starts after
  // the refusal names the server alone, not the list the catalog loaded for the login it no longer has.
  test.skipIf(!tmuxAvailable())("a login the server refuses after the catalog loaded its list leaves a new conversation's menu naming the server alone", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    await shellWithReplies(root, env, 2, ["Refused done."]);
    await callNumber(1);
    // The token stops working and its refresh is refused: the login drops.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await callNumber(2);
    await tui!.waitForText("fixture needs login · renewal refused · /mcp", 10_000);
    await newConversation("REFUSED", "Refused done.");
    expect(promptWith("REFUSED")).toContain(NAMED_ALONE);
    expect(promptWith("REFUSED")).not.toContain("- fixture (1 tool)");
  }, 120_000);

  // Another fx logs out of a login that asked for more access. The shell signs out too once it finds the login gone
  // (`Runtime.signOutAfterLoginGone`), and needs no login it knows of, but the list it holds is the old login's: a
  // conversation that starts after it names the server alone.
  test.skipIf(!tmuxAvailable())("a login another fx logged out of leaves a new conversation's menu naming the server alone", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    await shellWithReplies(root, env, 2, ["Logged out elsewhere done."]);
    await callNumber(1);
    auth.askForMoreScopes("tools.write");
    await callNumber(2);
    await tui!.waitForText("fixture needs login · more access needed · /mcp", 10_000);
    expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    // `/mcp show` reads the saved logins first, finds this one gone, and signs out.
    await tui!.waitForComposer(5_000);
    await tui!.sendText("/mcp show fixture");
    await tui!.waitForText(/status +ready/, 15_000);
    await newConversation("LOGGED_OUT_ELSEWHERE", "Logged out elsewhere done.");
    expect(promptWith("LOGGED_OUT_ELSEWHERE")).toContain(NAMED_ALONE);
    expect(promptWith("LOGGED_OUT_ELSEWHERE")).not.toContain("- fixture (1 tool)");
  }, 120_000);

  // A login that drops while the shell runs: one notice in the transcript, a status line hint that
  // stays until the login is fixed, and `/mcp`, Enter, Enter to log in again. No browser opens unasked.
  test.skipIf(!tmuxAvailable())("a login dropped mid-session says so once, keeps its hint, and is first in /mcp", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    // A working server whose name sorts first, so the list's order shows.
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.alpha = { type: "http", url: upstream.url };
    writeFileSync(profilePath, JSON.stringify(profile));
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    rmSync(root.openLog, { force: true });
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
      fakeGatewayToolCall("select3", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("third", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "third" } }),
      fakeGatewayFinalText("Third call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 200, height: 50,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // The token stops working and its refresh is refused: the login drops.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Second call done.", 20_000);
    const notice = /fixture needs login: The sign-in server refused to renew the saved login \(invalid_grant\) on [A-Z][a-z]{2} \d{1,2} at \d{2}:\d{2}\. To log in again, run \/mcp login fixture\./;
    await tui.waitForText(notice, 10_000);
    await tui.waitForText("fixture needs login · renewal refused · /mcp", 10_000);
    // The next prompt doesn't clear the hint, and a call that needs the login again adds no notice.
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it a third time.");
    await tui.waitForReplyAndTurnEnd("Third call done.", 20_000);
    await tui.waitForComposer(5_000);
    expect(await tui.capturePane()).toContain("fixture needs login · renewal refused · /mcp");
    const scrollback = await tui.captureFullScrollback();
    expect(scrollback.match(new RegExp(notice.source, "g"))?.length).toBe(1);
    expect(existsSync(root.openLog)).toBe(false);
    // `/mcp` lists the server that needs the login first, and selects it: Enter opens its screen,
    // whose first choice, Log in, Enter runs.
    await tui.sendText("/mcp");
    await tui.waitForPane((pane) => catalogMenuItemCount(pane.split("\n"), "MCP servers") === 2, 10_000);
    const list = await tui.capturePane();
    expect(list.indexOf("  Needs attention")).toBeGreaterThan(-1);
    expect(list.indexOf("  Needs attention")).toBeLessThan(list.search(/ fixture +needs login · renewal refused/));
    expect(list.search(/ fixture +needs login · renewal refused/)).toBeLessThan(list.search(/ alpha +ready/));
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log in        /mcp login fixture", 15_000);
    // The new login's token works again.
    auth.validTokens.add(ACCESS_INITIAL);
    await tui.sendKeys("Enter");
    await tui.waitForText("  Log out       /mcp logout fixture", 20_000);
    expect(existsSync(root.openLog)).toBe(true);
    await tui.sendKeys("Escape");
    await tui.sendKeys("Escape");
    await tui.waitForPane((pane) => !catalogMenuShown(pane, "MCP servers") && !pane.includes("needs login · renewal refused · /mcp"), 10_000);
  }, 120_000);

  // Another fx's refresh is refused and it drops the login both hold. The shell then finds the
  // login gone when it refreshes, and says why from the record that fx left, as that fx does.
  test.skipIf(!tmuxAvailable())("a shell whose login another fx dropped after a refused refresh says why", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 200, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // The access token stops working for both, and the other fx's refresh is refused.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    const other = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(JSON.parse(other.stdout).error).toMatch(RENEWAL_REFUSED);
    expect(auth.refreshes).toBe(1);
    // The shell needs a token too: its login is gone from the store, with the record of why.
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Second call done.", 20_000);
    expect(auth.refreshes).toBe(1);
    await tui.waitForComposer(5_000);
    await tui.sendText("/mcp list");
    await tui.waitForText(/fixture +~\/\.fx\/mcp\.json +http +needs login · renewal refused/, 10_000);
    await tui.sendText("/mcp show fixture");
    await tui.waitForText(/error +The sign-in server refused to renew the saved login \(invalid_grant\) on /, 10_000);
    // The shell held that login, so its transcript says once that it dropped.
    const notice = /fixture needs login: The sign-in server refused to renew the saved login \(invalid_grant\) on [A-Z][a-z]{2} \d{1,2} at \d{2}:\d{2}\. To log in again, run \/mcp login fixture\./g;
    expect((await tui.captureFullScrollback()).match(notice)?.length).toBe(1);
  }, 90_000);

  // Every fx holding a login refreshes it from memory. Where a refresh
  // token works once, the shell must take the login another fx refreshed, not
  // send the token that fx's refresh retired.
  for (const [rule, singleUseRefresh] of [
    ["a retired one is refused", { graceMs: 0 }],
    ["sending a retired one cancels the newest too", { graceMs: 0, revokeOnReplay: true }],
  ] as const) test.skipIf(!tmuxAvailable())(`a shell takes the login another fx refreshed when refresh tokens work once (${rule})`, async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { singleUseRefresh });
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
      fakeGatewayToolCall("select3", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("third", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "third" } }),
      fakeGatewayFinalText("Third call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // The access token runs out for every fx holding it, and another fx
    // refreshes it first.
    auth.validTokens.delete(ACCESS_INITIAL);
    const other = await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expectExit0(other);
    expect(auth.refreshes).toBe(1);
    expect(readFileSync(storePath, "utf8")).toContain(`${REFRESH_ROTATED}-1`);
    // Then the shell needs a token too.
    await tui.waitForComposer(5_000);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Second call done.", 20_000);
    expect(auth.replays).toBe(0);
    const calls = auth.requests.filter((r) => r.body.includes("\"tools/call\""));
    expect(calls.at(-1)?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}-1`);
    // The login still works, for the shell and for the next fx.
    expect(auth.validTokens.has(`${ACCESS_REFRESHED}-1`)).toBe(true);
    expect(readFileSync(storePath, "utf8")).toContain(`${REFRESH_ROTATED}-1`);
    // The shell refreshes on its own next and lets the lock go, so another fx
    // refreshing after it doesn't wait for it.
    auth.validTokens.delete(`${ACCESS_REFRESHED}-1`);
    await tui.waitForComposer(5_000);
    await tui.sendText("Call a third time.");
    await tui.waitForText("Third call done.", 20_000);
    expect(readFileSync(storePath, "utf8")).toContain(`${REFRESH_ROTATED}-2`);
    auth.validTokens.delete(`${ACCESS_REFRESHED}-2`);
    const startedAt = Date.now();
    expectExit0(await runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    expect(Date.now() - startedAt).toBeLessThan(5_000);
    expect(readFileSync(storePath, "utf8")).toContain(`${REFRESH_ROTATED}-3`);
    expect(auth.replays).toBe(0);
  }, 90_000);

  // A running fx whose server was down until fx gave up on it, and whose login
  // another fx replaced meanwhile, needs no restart and no reconnect: the next
  // call starts the server once more, takes the login the store holds now, and
  // is answered (tests/tla/mcp/Engine.tla Rejoin, GaveUpTakesDemand).
  test.skipIf(!tmuxAvailable())("a shell's next call works again once a server it gave up on is back, with the login another fx saved meanwhile", async () => {
    legacyStreamable = startLegacyStreamableHttpFixture("2025-06-18");
    const options: { rotateAuthorizationToken?: boolean } = {};
    auth = startAuthFixture(legacyStreamable.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("first", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("down", "toolbox", { run: TOOL_NAME, arguments: { text: "down" } }),
      fakeGatewayFinalText("Down call done."),
      fakeGatewayToolCall("back", "toolbox", { run: TOOL_NAME, arguments: { text: "back" } }),
      fakeGatewayFinalText("Back call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    // Another fx signs in again, so the store holds a new login.
    options.rotateAuthorizationToken = true;
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    // The server goes down: the shell's session is gone, and every start fails
    // until the shell gives up on the server.
    auth.setDown(true);
    await tui.sendText("Call it while it is down.");
    await tui.waitForReplyAndTurnEnd("Down call done.", 20_000);
    await tui.waitForText("fixture failed · /mcp", 150_000);
    // It comes back, and the shell's own login no longer works there.
    auth.validTokens.delete(ACCESS_INITIAL);
    auth.setDown(false);
    await tui.sendText("Call it again.");
    await tui.waitForReplyAndTurnEnd("Back call done.", 30_000);
    expect(toolResultText(gateway.requests.at(-1)?.body ?? "", "back")).toContain(LEGACY_REMOTE_TOOL_RESULT);
    const calls = auth.requests.filter((r) => r.body.includes("\"tools/call\""));
    expect(calls.at(-1)?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
    expect(auth.refreshes).toBe(0);
    // The status line no longer names the server as failed.
    await tui.waitForPane((pane) => !pane.includes("fixture failed · /mcp"), 5_000);
  }, 240_000);

  // One fx refreshes a login at a time. Another that needs it meanwhile
  // waits for as long as the refresh is still going, here a token endpoint
  // that takes 15 s to answer, and then takes the login it saved: refreshing
  // with the token the first already sent would be refused. Both are
  // connected before the token runs out, as fx windows in use are.
  test("an fx waits for another's refresh that takes 15 s, and takes the login it saved", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { singleUseRefresh: { graceMs: 0 }, refreshDelayMs: 15_000 });
    const activeAuth = auth;
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    const until = async (what: string, done: () => boolean) => {
      const deadline = Date.now() + 30_000;
      while (!done()) {
        if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
        await Bun.sleep(25);
      }
    };
    const models = { models: [{ id: MODEL, type: "language" as const, tags: ["tool-use"] }] };
    // The first fx calls once the second is connected, and finds the token
    // withdrawn; the second calls once the first's refresh is out.
    let second: ReturnType<typeof startFakeGateway> | null = null;
    gateway = startFakeGateway([
      fakeGatewayToolCall("select_first", "toolbox", { open: TOOL_NAME }),
      async () => {
        await until("the second fx to connect", () => (second?.requests.length ?? 0) >= 2);
        activeAuth.validTokens.delete(ACCESS_INITIAL);
        return fakeGatewayToolCall("first", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } });
      },
      fakeGatewayFinalText("First call done."),
    ], models);
    const first = gateway;
    second = startFakeGateway([
      fakeGatewayToolCall("select_second", "toolbox", { open: TOOL_NAME }),
      async () => {
        await until("the first fx's refresh", () => activeAuth.refreshes >= 1);
        return fakeGatewayToolCall("second", "toolbox", { run: TOOL_NAME, arguments: { text: "second" } });
      },
      fakeGatewayFinalText("Second call done."),
    ], models);
    const other = second;
    try {
      const ask = (g: ReturnType<typeof startFakeGateway>) => runFx(["ask", "--json", "--auto", "--no-save", "Call the protected fixture."], {
        cwd: root.workspace,
        env: { ...env, FX_GATEWAY_BASE_URL: g.baseUrl, FX_GATEWAY_CHAT_URL: g.chatUrl },
        timeoutMs: 60_000,
      });
      const [a, b] = await Promise.all([ask(first), ask(other)]);
      // Refreshing with the token the first sent is refused, and both lose the login.
      expect(auth.replays).toBe(0);
      expect(auth.refreshes).toBe(1);
      expectExit0(a);
      expectExit0(b);
      expect(toolResultText(first.requests.at(-1)?.body ?? "", "first")).toContain("first");
      expect(toolResultText(other.requests.at(-1)?.body ?? "", "second")).toContain("second");
      // Both called the tool with the one refreshed login.
      const calls = auth.requests.filter((r) => r.body.includes("\"tools/call\"") && r.authorization === `Bearer ${ACCESS_REFRESHED}-1`);
      expect(calls.length).toBe(2);
      expect(readFileSync(storePath, "utf8")).toContain(`${REFRESH_ROTATED}-1`);
    } finally {
      other.stop();
    }
  }, 90_000);

  // A load balancer resets the token endpoint's keep-alive connection once it
  // sits idle. fx keeps it for the next renewal, which must find it gone and
  // go out on a new connection instead of failing every renewal until fx
  // restarts.
  test("a renewal after the token endpoint reset its idle connection still goes through", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { singleUseRefresh: { graceMs: 0 } });
    tokenProxy = await startIdleDropProxy(auth.url, "reset");
    const root = createRoot(auth);
    seedV2Credential(root, auth, { token_endpoint: `${tokenProxy.origin}/token` });
    const activeAuth = auth;
    // Each call finds its access token withdrawn, so fx renews the login
    // first. The second comes after the proxy reset the first one's
    // connection.
    const renewed = (withdrawn: string, id: string, waitMs: number) => async () => {
      await Bun.sleep(waitMs);
      activeAuth.validTokens.delete(withdrawn);
      return fakeGatewayToolCall(id, "toolbox", { run: TOOL_NAME, arguments: { text: id } });
    };
    gateway = startFakeGateway([
      fakeGatewayToolCall("select_mcp", "toolbox", { open: TOOL_NAME }),
      renewed(ACCESS_INITIAL, "first", 0),
      renewed(`${ACCESS_REFRESHED}-1`, "second", 600),
      fakeGatewayFinalText("Renewed twice."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the protected fixture twice."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 30_000,
    });
    expectExit0(result);
    const last = gateway.requests.at(-1)?.body ?? "";
    expect(toolResultText(last, "first")).toContain("first");
    expect(toolResultText(last, "second")).toContain("second");
    expect(auth.refreshes).toBe(2);
    expect(auth.replays).toBe(0);
    // Each renewal had its own connection: the reset one wasn't used again.
    expect(tokenProxy.dropped).toBeGreaterThanOrEqual(1);
    expect(tokenProxy.connections).toBe(2);
  }, 40_000);

  // A login that can't be saved works only where it was made, so fx says so.
  test("a login that can't be saved says so, and fx mcp login fails", async () => {
    upstream = startModernMcpHttpFixture("json");
    const barrier = mkdtempSync(join(tmpdir(), "fx-mcp-code-barrier-"));
    cleanupRoots.push(barrier);
    const started = join(barrier, "started");
    const release = join(barrier, "release");
    auth = startAuthFixture(upstream.url, { codeBarrierStartedPath: started, codeBarrierReleasePath: release });
    const root = createRoot(auth);
    const env = v2Env(root);
    const login = runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    // Once the browser came back, another fx keeps the saved logins busy.
    expect(await waitForFile(started, 10_000)).toBe(true);
    const holder = await holdStoreLock(root, 6);
    writeFileSync(release, "go");
    const done = await login;
    holder.kill();
    expect(done.stderr).toBe("Signed in to fixture, but couldn't save the login: ~/.fx/mcp-credentials/credentials-v3.json couldn't be written: another fx kept it busy. Sign in again once that's fixed.\n");
    expect(done.code).toBe(1);
    expect(auth.tokenExchanges).toBe(1);
    expect(existsSync(join(root.home, ".fx", "mcp-credentials", "credentials-v3.json"))).toBe(false);
  }, 60_000);

  // A logout that can't remove the saved login says so: every other fx, and
  // the next one, would still sign in with it.
  test("a logout that can't remove the saved login says so, and fx mcp logout fails", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const storePath = seedV2Credential(root, auth);
    // Readable, but fx won't replace a file it isn't allowed to write.
    chmodSync(storePath, 0o400);
    const done = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(done.stdout).toBe("");
    expect(done.stderr).toBe("Signed out of fixture here, but couldn't remove its saved login: ~/.fx/mcp-credentials/credentials-v3.json couldn't be written: fx isn't allowed to write it. Sign out again once that's fixed.\n");
    expect(done.code).toBe(1);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_INITIAL);
  }, 60_000);

  test("removing a server whose saved login can't be deleted says so, and fx mcp remove fails", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const storePath = seedV2Credential(root, auth);
    chmodSync(storePath, 0o400);
    const done = await runFx(["mcp", "remove", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(done.stdout).toBe("");
    expect(done.stderr).toBe("Removed fixture from ~/.fx/mcp.json, but couldn't delete its saved login: ~/.fx/mcp-credentials/credentials-v3.json couldn't be written: fx isn't allowed to write it. Once that's fixed, add it back and run fx mcp logout fixture to delete it.\n");
    expect(done.code).toBe(1);
    expect(readFileSync(join(root.home, ".fx", "mcp.json"), "utf8")).not.toContain("fixture");
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_INITIAL);
  }, 60_000);

  // A server waiting for approval has no session, so a saved login that
  // can't be removed means nothing changed.
  test("a logout of a held server whose saved login can't be removed changes nothing and says so", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    moveAuthFixtureToWorkspace(root);
    const storePath = seedV2Credential(root, auth);
    const doc = JSON.parse(readFileSync(storePath, "utf8"));
    doc.servers[0].workspace = root.workspace;
    writeFileSync(storePath, JSON.stringify(doc));
    chmodSync(storePath, 0o400);
    const done = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(done.stdout).toBe("");
    expect(done.stderr).toBe("Couldn't sign out of fixture: ~/.fx/mcp-credentials/credentials-v3.json couldn't be written: fx isn't allowed to write it. Try again once that's fixed.\n");
    expect(done.code).toBe(1);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_INITIAL);
  }, 60_000);

  // A held server has no session to sign out of, so its logout removes the
  // saved login without revoking it, and says that.
  test("a logout of a held server says its login wasn't revoked at its server", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    moveAuthFixtureToWorkspace(root);
    const storePath = seedV2Credential(root, auth);
    const doc = JSON.parse(readFileSync(storePath, "utf8"));
    doc.servers[0].workspace = root.workspace;
    writeFileSync(storePath, JSON.stringify(doc));
    const done = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(done.stdout).toBe("Signed out of fixture here, but the login wasn't revoked at its server, so its tokens stay valid until they expire.\n");
    expect(done.stderr).toBe("");
    expect(done.code).toBe(0);
    expect(auth.revocations).toBe(0);
    expect(readFileSync(storePath, "utf8")).not.toContain(ACCESS_INITIAL);
  }, 60_000);

  test("a logout while another fx keeps the saved logins busy changes nothing and says so", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const storePath = seedV2Credential(root, auth);
    // Private, as fx makes it.
    writeFileSync(join(root.home, ".fx", "mcp-credentials", "credentials-v3.lock"), "", { mode: 0o600 });
    const holder = await holdStoreLock(root, 8);
    const done = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    holder.kill();
    expect(done.stdout).toBe("");
    expect(done.stderr).toBe("Couldn't sign out of fixture: ~/.fx/mcp-credentials/credentials-v3.json couldn't be written: another fx kept it busy. Try again once that's fixed.\n");
    expect(done.code).toBe(1);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_INITIAL);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("a refreshed login that can't be saved says so in the shell, and keeps working there", async () => {
    upstream = startModernMcpHttpFixture("json");
    const options: { rejectRefresh?: boolean } = {};
    auth = startAuthFixture(upstream.url, options);
    const root = createRoot(auth);
    const env = v2Env(root);
    const storePath = join(root.home, ".fx", "mcp-credentials", "credentials-v3.json");
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
    gateway = startFakeGateway([
      fakeGatewayToolCall("select", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("first", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "first" } }),
      fakeGatewayFinalText("First call done."),
      fakeGatewayToolCall("select2", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("second", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call done."),
      fakeGatewayToolCall("select3", "toolbox", { open: "mcp_fixture_echo" }),
      fakeGatewayToolCall("third", "toolbox", { run: "mcp_fixture_echo", arguments: { text: "third" } }),
      fakeGatewayFinalText("Third call done."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 120, height: 40,
      env: { ...env, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_MODEL: MODEL },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the fixture.");
    await tui.waitForReplyAndTurnEnd("First call done.", 20_000);
    auth.validTokens.delete(ACCESS_INITIAL);
    // Another fx keeps the saved logins busy past both waits for them.
    const holder = await holdStoreLock(root, 6);
    try {
      await tui.waitForComposer(5_000);
      await tui.sendText("Call it again.");
      await tui.waitForText("Couldn't save fixture's new login", 20_000);
      await tui.waitForText("Second call done.", 20_000);
    } finally {
      holder.kill();
    }
    // The refresh worked here, and the store still has the login before it.
    expect(auth.refreshes).toBe(1);
    const calls = auth.requests.filter((r) => r.body.includes("\"tools/call\""));
    expect(calls.at(-1)?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
    expect(readFileSync(storePath, "utf8")).toContain(ACCESS_INITIAL);
    // Then the server takes neither the refreshed login nor its refresh. The
    // shell, refused, removes the saved login it had, which its refresh
    // replaced, so nothing takes that one later.
    auth.validTokens.clear();
    options.rejectRefresh = true;
    await tui.waitForComposer(5_000);
    await tui.sendText("Call a third time.");
    await tui.waitForText("Third call done.", 20_000);
    expect(JSON.parse(readFileSync(storePath, "utf8")).servers).toEqual([]);
  }, 90_000);

  // Two shells share one login on the Keychain. Shell A starts while B is
  // idle, and A's Keychain read hangs past the 10 s it may hold the store's
  // lock; meanwhile B's token is refused, so B refreshes and saves. The
  // auth server's refresh tokens work once, as WorkOS's do.
  // Before, B waited 2 s for the lock, dropped its new login with "another
  // fx kept it busy", and A, taking the saved login, replayed a refresh
  // token B had already used. Now A's hung read is cut at its budget, B
  // waits for that and saves, and A takes B's login without refreshing.
  test.skipIf(process.platform !== "darwin" || !tmuxAvailable())("a refreshed login is saved while another fx hangs in the Keychain", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { singleUseRefresh: { graceMs: 0 } });
    const root = createRoot(auth);
    mkdirSync(join(root.home, "Library"), { recursive: true });
    symlinkSync(join(homedir(), "Library", "Keychains"), join(root.home, "Library", "Keychains"), "dir");
    const account = `${MCP_KEYCHAIN_ACCOUNT_PREFIX}${process.pid}-${randomUUID()}`;
    const env = {
      ...baseEnv(root), USER: account, FX_DISABLE_KEYCHAIN: undefined, DISPLAY: ":0",
      FX_NO_OPEN_BROWSER: undefined, FX_TRACE_SCOPES: "mcp,keychain",
    };
    const call = (id: string, done: string) => [
      fakeGatewayToolCall(`select_${id}`, "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall(`call_${id}`, "toolbox", { run: TOOL_NAME, arguments: { text: id } }),
      fakeGatewayFinalText(done),
    ];
    const models = [{ id: MODEL, type: "language", tags: ["tool-use"] }];
    const gatewayA = startFakeGateway(call("a", "A call done."), { models });
    let shellA: TmuxSession | null = null;
    let paused: number | null = null;
    let watcher: { pid: Promise<number | null>; stop: () => void } | null = null;
    try {
      expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
      expect(mcpKeychainItem("load", account, root.home)).toContain(ACCESS_INITIAL);
      gateway = startFakeGateway([...call("first", "First call done."), ...call("second", "Second call done.")], { models });
      tui = await TmuxSession.create({
        isolated: true, cwd: root.workspace, width: 220, height: 40,
        env: { ...env, FX_TRACE_LOG: `${root.trace}.b`, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      });
      await tui.waitForComposer(15_000);
      await tui.sendText("Call the fixture.");
      await tui.waitForText("First call done.", 20_000);
      await tui.waitForComposer(10_000);
      auth.validTokens.delete(ACCESS_INITIAL);

      watcher = pauseNextKeychainRead(account);
      const starting = TmuxSession.create({
        isolated: true, cwd: root.workspace, width: 220, height: 40, startupWaitMs: 0,
        env: { ...env, FX_TRACE_LOG: `${root.trace}.a`, FX_GATEWAY_BASE_URL: gatewayA.baseUrl, FX_GATEWAY_CHAT_URL: gatewayA.chatUrl },
      });
      paused = await watcher.pid;
      shellA = await starting;
      expect(paused).not.toBeNull();
      const pausedAt = Date.now();

      await tui.sendText("Call it again.");
      await Bun.sleep(Math.max(0, pausedAt + 14_000 - Date.now()));
      releaseProcess(paused);
      paused = null;
      await tui.waitForText("Second call done.", 45_000);
      await shellA.waitForComposer(15_000);
      await shellA.sendText("Call the fixture.");
      await shellA.waitForText("A call done.", 30_000);

      const screen = (await tui.capturePaneGrid()).join("\n").replace(/\n\s+/g, " ");
      const saved = mcpKeychainItem("load", account, root.home);
      if (screen.includes("another fx kept it busy") || !saved.includes(`${ACCESS_REFRESHED}-1`)) {
        const trace = (who: string) => existsSync(`${root.trace}.${who}`) ? readFileSync(`${root.trace}.${who}`, "utf8").split("\n").filter((l) => /\[(keychain|mcp)\].*(lock|credential|saved login|refresh|load|store)/.test(l)).map((l) => `${who} ${l}`) : [];
        console.log(`---- shell B ----\n${screen}\n---- traces ----\n${[...trace("a"), ...trace("b")].join("\n")}`);
      }
      expect(screen).not.toContain("another fx kept it busy");
      // B's refreshed login is the saved one, A took it instead of
      // refreshing, and no retired refresh token was sent.
      expect(saved).toContain(`${ACCESS_REFRESHED}-1`);
      expect(auth.refreshes).toBe(1);
      expect(auth.replays).toBe(0);
      const aCall = auth.requests.filter((r) => r.body.includes("\"tools/call\"")).at(-1);
      expect(aCall?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}-1`);
    } finally {
      releaseProcess(paused);
      watcher?.stop();
      await shellA?.kill();
      gatewayA.stop();
      try { mcpKeychainItem("delete", account, root.home); } catch (err) { console.log(String(err)); }
      // Only the link goes, never the Keychains it points at.
      unlinkSync(join(root.home, "Library", "Keychains"));
    }
  }, 150_000);

  // Before, a Keychain read that hung past its budget when fx started left
  // the server asking for a sign-in, though its login was saved. Now the
  // store is read again when the server asks for one.
  test.skipIf(process.platform !== "darwin")("a saved login the Keychain didn't give at the start is read again when the server asks for one", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    mkdirSync(join(root.home, "Library"), { recursive: true });
    symlinkSync(join(homedir(), "Library", "Keychains"), join(root.home, "Library", "Keychains"), "dir");
    const account = `${MCP_KEYCHAIN_ACCOUNT_PREFIX}${process.pid}-${randomUUID()}`;
    const env = {
      ...baseEnv(root), USER: account, FX_DISABLE_KEYCHAIN: undefined, DISPLAY: ":0",
      FX_NO_OPEN_BROWSER: undefined, FX_TRACE_SCOPES: "mcp,keychain",
    };
    let paused: number | null = null;
    let watcher: { pid: Promise<number | null>; stop: () => void } | null = null;
    try {
      expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
      expect(mcpKeychainItem("load", account, root.home)).toContain(ACCESS_INITIAL);
      // The next fx's first Keychain read hangs, and fx cuts it at its budget.
      watcher = pauseNextKeychainRead(account);
      const showing = runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 40_000 });
      paused = await watcher.pid;
      expect(paused).not.toBeNull();
      const shown = await showing;
      expect(shown.stdout).toMatch(/status +ready/);
      expect(shown.stdout).not.toContain("needs login");
      expect(shown.code).toBe(0);
      expect(auth.tokenExchanges).toBe(1);
    } finally {
      releaseProcess(paused);
      watcher?.stop();
      try { mcpKeychainItem("delete", account, root.home); } catch (err) { console.log(String(err)); }
      // Only the link goes, never the Keychains it points at.
      unlinkSync(join(root.home, "Library", "Keychains"));
    }
  }, 60_000);

  // The login read again after a slow first Keychain read can still be
  // refused, or the server can ask for more scopes: either way the server
  // waits for a sign-in, as it does when the store was read at once.
  for (const [what, refuse] of [
    ["the server refuses", (fixture: AuthFixture) => fixture.validTokens.clear()],
    ["the server asks more scopes of", (fixture: AuthFixture) => fixture.askForMoreScopes("tools.call")],
  ] as const) {
    test.skipIf(process.platform !== "darwin")(`a login read again after a slow Keychain that ${what} leaves the server needing a login`, async () => {
      upstream = startModernMcpHttpFixture("json");
      auth = startAuthFixture(upstream.url, { refreshAnswer: { status: 400, body: { error: "invalid_grant" } } });
      const root = createRoot(auth);
      mkdirSync(join(root.home, "Library"), { recursive: true });
      symlinkSync(join(homedir(), "Library", "Keychains"), join(root.home, "Library", "Keychains"), "dir");
      const account = `${MCP_KEYCHAIN_ACCOUNT_PREFIX}${process.pid}-${randomUUID()}`;
      const env = {
        ...baseEnv(root), USER: account, FX_DISABLE_KEYCHAIN: undefined, DISPLAY: ":0",
        FX_NO_OPEN_BROWSER: undefined, FX_TRACE_SCOPES: "mcp,keychain",
      };
      let paused: number | null = null;
      let watcher: { pid: Promise<number | null>; stop: () => void } | null = null;
      try {
        expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 }));
        expect(mcpKeychainItem("load", account, root.home)).toContain(ACCESS_INITIAL);
        refuse(auth);
        // The next fx's first Keychain read hangs, and fx cuts it at its budget.
        watcher = pauseNextKeychainRead(account);
        const showing = runFx(["mcp", "show", "fixture"], { cwd: root.workspace, env, timeoutMs: 40_000 });
        paused = await watcher.pid;
        expect(paused).not.toBeNull();
        const shown = await showing;
        expect(shown.stdout).toMatch(/status +needs login/);
        expect(shown.stdout).not.toMatch(/status +(ready|failed)/);
        expect(auth.tokenExchanges).toBe(1);
        // A step-up keeps the login for what it already had.
        if (what === "the server asks more scopes of") {
          expect(mcpKeychainItem("load", account, root.home)).toContain(ACCESS_INITIAL);
        }
      } finally {
        releaseProcess(paused);
        watcher?.stop();
        try { mcpKeychainItem("delete", account, root.home); } catch (err) { console.log(String(err)); }
        // Only the link goes, never the Keychains it points at.
        unlinkSync(join(root.home, "Library", "Keychains"));
      }
    }, 60_000);
  }

  test("a configured oauth.resource reaches the authorization server as written", async () => {
    upstream = startModernMcpHttpFixture("json");
    // The fixture advertises its origin as the resource and checks it on
    // /authorize and /token; fx's own address is .../mcp.
    auth = startAuthFixture(upstream.url, { resourceAtOrigin: true });
    const root = createRoot(auth);
    const configPath = join(root.home, ".fx", "mcp.json");
    const config = JSON.parse(readFileSync(configPath, "utf8"));
    config.mcp.fixture.oauth.resource = `${new URL(auth.url).origin}/`;
    writeFileSync(configPath, JSON.stringify(config));
    // Freed memory reads as 0x55, so a resource fx failed to copy is garbled.
    const env = { ...v2Env(root), MallocScribble: "1", MALLOC_PERTURB_: "85" };
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
    expect(login.signal).toBeNull();
    expect(login.stderr).toBe("");
    expectExit0(login);
    expect(auth.tokenExchanges).toBe(1);
    expect(await statusOf(root)).toEqual(["idle", "saved"]);
  }, 60_000);

  test("fx mcp login explains servers it can't sign in to", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    const env = v2Env(root);
    const unknown = await runFx(["mcp", "login", "nope"], { cwd: root.workspace, env });
    expect(unknown.code).toBe(1);
    expect(unknown.stderr).toBe("No MCP server named nope. fx mcp list shows them.\n");
    moveAuthFixtureToWorkspace(root);
    const waiting = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env });
    expect(waiting.code).toBe(1);
    expect(waiting.stderr).toBe("fixture is waiting for approval: fx mcp approve fixture.\n");
    expect(existsSync(root.openLog)).toBe(false);
    expect(auth.authorizationRequests).toBe(0);
  }, 30_000);

  // A saved login is renewed before it's sent once it's expired, or within
  // its renewal window (skew_ms before it expires), whatever the server's era.
  for (const era of ["2026-07-28", "2025-11-25"] as const) {
    test(`an expired saved login is renewed before fx first talks to a ${era} server`, async () => {
      const target = era === "2026-07-28"
        ? (upstream = startModernMcpHttpFixture("json"))
        : (legacyStreamable = startLegacyStreamableHttpFixture(era));
      auth = startAuthFixture(target.url);
      const root = createRoot(auth);
      seedV2Credential(root, auth, { expires_at_ms: 0 });
      gateway = startToolGateway();
      const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the protected fixture."], {
        cwd: root.workspace,
        env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
        timeoutMs: 20_000,
      });
      expect(result.code).toBe(0);
      expect(auth.refreshes).toBe(1);
      // The expired token never reached the server.
      const sent = auth.requests.filter((request) => request.path === "/mcp");
      expect(sent.length).toBeGreaterThan(0);
      for (const request of sent) expect(request.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
      expect(auth.protectedToolCalls).toBe(1);
      expect(toolResultText(gateway.requests[2]?.body ?? "", "call_mcp")).toContain("authenticated");
    }, 30_000);
  }

  test("a login that comes within its renewal window while fx runs is renewed before the next call", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    // Renewed 6 s before it expires, 21 s from now: the first use is well
    // before that window, even when fx starts slowly on a busy machine, and
    // the call, held until 16 s from now, inside it.
    const savedAt = Date.now();
    seedV2Credential(root, auth, { expires_at_ms: savedAt + 21_000, skew_ms: 6_000 });
    gateway = startDelayedToolGateway(savedAt + 16_000, "Renewed call complete.");
    const result = await runFx(["ask", "--json", "--auto", "--no-save", "Call the protected fixture."], {
      cwd: root.workspace,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
      timeoutMs: 45_000,
    });
    expect(result.code).toBe(0);
    expect(auth.refreshes).toBe(1);
    const sent = auth.requests.filter((request) => request.path === "/mcp");
    expect(sent[0]?.authorization).toBe(`Bearer ${ACCESS_INITIAL}`);
    // The fixture takes both tokens, so the call carries the new one only
    // because fx renewed it first.
    const call = sent.find((request) => request.body.includes('"tools/call"'));
    expect(call?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
    expect(auth.protectedToolCalls).toBe(1);
  }, 60_000);

  // The saved skew_ms is any i64 the file holds. Added to the clock with a plain +,
  // the largest one aborted fx with "integer overflow" before its first request.
  // JSON.stringify can't write 2^63 - 1, so the test puts the saved text in itself.
  const showWithSavedSkew = async (skew: string) => {
    upstream = startModernMcpHttpFixture("json");
    const fixture = (auth = startAuthFixture(upstream.url));
    const root = createRoot(fixture);
    const store = seedV2Credential(root, fixture, { expires_at_ms: Date.now() + 3_600_000, skew_ms: 1 });
    const text = readFileSync(store, "utf8");
    expect(text).toContain('\\"skew_ms\\":1,');
    writeFileSync(store, text.replace('\\"skew_ms\\":1,', `\\"skew_ms\\":${skew},`));
    const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    return { show, store, fixture, mcpRequests: fixture.requests.filter((request) => request.path === "/mcp") };
  };

  test("a saved login whose skew_ms is the largest i64 doesn't abort fx; it is renewed before the first request", async () => {
    const { show, store, fixture, mcpRequests } = await showWithSavedSkew("9223372036854775807");
    expect(show.signal).toBeNull();
    expect(show.stderr).not.toContain("integer overflow");
    expect(show.code).toBe(0);
    expect(JSON.parse(show.stdout).status).toBe("ready");
    // Its expiry is an hour away, but a skew that large reaches it: due for renewal.
    expect(fixture.refreshes).toBe(1);
    expect(mcpRequests[0]?.authorization).toBe(`Bearer ${ACCESS_REFRESHED}`);
    expect(readFileSync(store, "utf8")).toContain(REFRESH_ROTATED);
  }, 60_000);

  test("a saved login whose skew_ms is the smallest i64 doesn't abort fx; its token is used until it expires", async () => {
    const { show, store, fixture, mcpRequests } = await showWithSavedSkew("-9223372036854775808");
    expect(show.signal).toBeNull();
    expect(show.stderr).not.toContain("integer overflow");
    expect(show.code).toBe(0);
    expect(JSON.parse(show.stdout).status).toBe("ready");
    // A negative skew is no window before the expiry, which is an hour away.
    expect(fixture.refreshes).toBe(0);
    expect(mcpRequests[0]?.authorization).toBe(`Bearer ${ACCESS_INITIAL}`);
    expect(readFileSync(store, "utf8")).toContain(REFRESH_INITIAL);
  }, 60_000);

  // Before, a shell that started before another terminal signed in logged out
  // without that login, which stayed valid at the server for every other fx.
  test.skipIf(!tmuxAvailable())("a logout in a shell revokes the login another terminal saved after the shell started", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    gateway = startFakeGateway([], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 110, height: 34,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // Another terminal signs in while the shell runs.
    expectExit0(await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 }));
    expect(auth.revocations).toBe(0);
    await tui.sendText("/mcp logout fixture");
    await tui.waitForText("Signed out of fixture.", 15_000);
    const revoked = auth.requests.filter((request) => request.path === "/revoke").map((request) => new URLSearchParams(request.body).get("token"));
    expect(revoked).toEqual([REFRESH_INITIAL]);
    expect(readFileSync(join(root.home, ".fx", "mcp-credentials", "credentials-v3.json"), "utf8")).not.toContain("\"name\":\"fixture\"");
  }, 60_000);

  // Before, a shell holding a login renewed it at its next use after another
  // terminal logged out, and saved it again: at a server that doesn't end the
  // login on revocation, as this fixture, the logout undid itself.
  test.skipIf(!tmuxAvailable())("after another terminal logs out, a shell holding the login signs out at its next renewal instead of saving it back", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    const root = createRoot(auth);
    // Due for renewal 10 s from now: the shell connects with it before, and
    // calls a tool after.
    const seeded = Date.now();
    const store = seedV2Credential(root, auth, { expires_at_ms: seeded + 20_000, skew_ms: 10_000 });
    gateway = startToolGateway();
    tui = await TmuxSession.create({
      isolated: true, cwd: root.workspace, width: 110, height: 34,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // A launch starts no server; the first /mcp command starts it.
    await tui.sendText("/mcp show fixture");
    const connectedBy = Date.now() + 9_000;
    while (!auth.requests.some((request) => request.path === "/mcp" && request.authorization === `Bearer ${ACCESS_INITIAL}`) && Date.now() < connectedBy) await Bun.sleep(50);
    expect(auth.requests.some((request) => request.path === "/mcp" && request.authorization === `Bearer ${ACCESS_INITIAL}`)).toBe(true);
    expect(auth.refreshes).toBe(0);

    // Another terminal logs out.
    expectExit0(await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 }));
    expect(readFileSync(store, "utf8")).not.toContain("\"name\":\"fixture\"");

    await Bun.sleep(Math.max(0, seeded + 10_500 - Date.now()));
    await tui.sendText("Call the protected fixture.");
    await tui.waitForText("Authenticated MCP call complete.", 20_000);
    // The shell didn't renew the login, so nothing saved it again.
    expect(auth.refreshes).toBe(0);
    expect(auth.protectedToolCalls).toBe(0);
    expect(readFileSync(store, "utf8")).not.toContain("\"name\":\"fixture\"");
    expect(await statusOf(root)).not.toEqual(["idle", "saved"]);
  }, 60_000);

  test.skipIf(!tmuxAvailable())("/mcp logout with no saved login says so and leaves the running server alone", async () => {
    upstream = startModernMcpHttpFixture("cache_auth_subscription");
    auth = startAuthFixture(upstream.url);
    // A server that needs no login, reached directly.
    const root = createRoot(auth, false, "http", upstream.url);
    const listens = () => upstream!.requests.filter((request) => request.message.method === "subscriptions/listen");
    const calls = () => upstream!.requests.filter((request) => request.message.method === "tools/call");
    gateway = startFakeGateway([
      fakeGatewayToolCall("select_first", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_first", "toolbox", { run: TOOL_NAME, arguments: { text: "first" } }),
      fakeGatewayFinalText("First call complete."),
      fakeGatewayToolCall("select_second", "toolbox", { open: TOOL_NAME }),
      fakeGatewayToolCall("call_second", "toolbox", { run: TOOL_NAME, arguments: { text: "second" } }),
      fakeGatewayFinalText("Second call complete."),
    ], { models: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 110,
      height: 34,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    await tui.sendText("Call the MCP fixture.");
    await tui.waitForReplyAndTurnEnd("First call complete.", 20_000);
    const deadline = Date.now() + 10_000;
    while (listens().length < 1 && Date.now() < deadline) await Bun.sleep(25);
    expect(listens()).toHaveLength(1);

    await tui.sendText("/mcp logout fixture");
    await tui.waitForText("fixture wasn't signed in.", 10_000);
    expect(upstream.cancelledListens).toBe(0);
    await tui.waitForComposer(10_000);
    await tui.sendText("Call it again.");
    await tui.waitForText("Second call complete.", 20_000);
    // The same connection served both calls.
    expect(calls()).toHaveLength(2);
    expect(listens()).toHaveLength(1);
    expect(upstream.cancelledListens).toBe(0);
    expect(tui.paneStatus()).toEqual({ dead: false, status: null });
    upstream.finishSubscription();
  }, 60_000);

  // RFC 8414 section 3.2: the metadata is an application/json response.
  test("fx mcp login refuses sign-in metadata that isn't JSON before opening the browser", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url, { authorizationMetadataContentType: "text/plain" });
    const root = createRoot(auth);
    const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env: v2Env(root), timeoutMs: 20_000 });
    expect(login.code).not.toBe(0);
    expect(`${login.stdout}${login.stderr}`).toContain("text/plain");
    expect(existsSync(root.openLog)).toBe(false);
    expect(auth.authorizationRequests).toBe(0);
    expect(auth.tokenExchanges).toBe(0);
    expect(existsSync(join(root.home, ".fx", "mcp-credentials", "credentials-v3.json"))).toBe(false);
  }, 30_000);

  // MongoDB's deployed server answers server/discover with a session error
  // where a 2025-11-25 server would answer with an unknown method.
  for (const mode of ["legacy_session_required", "legacy_mongodb_session_required"] as const) {
    test(`a signed-in server that refuses discovery as MongoDB's does (${mode}) falls back and lists its tools`, async () => {
      upstream = startModernMcpHttpFixture(mode);
      auth = startAuthFixture(upstream.url);
      const root = createRoot(auth);
      const env = v2Env(root);
      const login = await runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expectExit0(login);
      expect(login.stdout).toContain("Signed in to fixture.");
      const show = await runFx(["mcp", "show", "fixture", "--json"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expectExit0(show);
      expect(show.stderr).toBe("");
      const status = JSON.parse(show.stdout);
      expect(status.status).toBe("ready");
      expect(status.version).toBe("2025-11-25");
      expect(status.tools).toHaveLength(1);
      for (const secret of [ACCESS_INITIAL, REFRESH_INITIAL]) {
        expect(show.stdout).not.toContain(secret);
        expect(show.stderr).not.toContain(secret);
      }
      const methods = upstream.requests.map((entry) => entry.message.method);
      expect(methods.slice(0, 3)).toEqual(["server/discover", "initialize", "notifications/initialized"]);
      expect(methods).toContain("tools/list");
    }, 30_000);
  }

  // Esc stops only the call: the renewal runs on, so a server that swaps its
  // refresh token on each renewal never sees an old one. A renewal gets 30 s;
  // the call waiting when it runs out fails, and the next call renews afresh.
  test.skipIf(!tmuxAvailable())("Esc while a login is being renewed cancels the call before it's sent, and a renewal that never answers ends after 30 s", async () => {
    upstream = startModernMcpHttpFixture("json");
    // The first renewal never answers.
    auth = startAuthFixture(upstream.url, { stallRefresh: true });
    const root = createRoot(auth);
    // Times from the moment the login is saved, below.
    let savedAt = 0;
    gateway = startRefreshRecoveryGateway(() => savedAt + 16_000);
    tui = await TmuxSession.create({
      isolated: true,
      cwd: root.workspace,
      width: 110,
      height: 34,
      env: { ...v2Env(root), FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl },
    });
    await tui.waitForComposer(15_000);
    // Renewed 6 s before it expires, 21 s from now: the tool is found well
    // before that window, even on a slow machine, and called inside it, 16 s
    // from now.
    savedAt = Date.now();
    const store = seedV2Credential(root, auth, { expires_at_ms: savedAt + 21_000, skew_ms: 6_000 });
    await tui.sendText("Call the protected MCP fixture.");
    const refreshDeadline = Date.now() + 40_000;
    while (auth.refreshes === 0 && Date.now() < refreshDeadline) await Bun.sleep(25);
    expect(auth.refreshes).toBe(1);
    expect(auth.firstRefreshStartedAt).toBeGreaterThan(0);

    await tui.sendInterruptEscapePair(10_000);
    await tui.waitForText(`Cancelled using ${TOOL_ROW}`, 10_000);
    expect(auth.protectedToolCalls).toBe(0);
    expect(upstream.requests.some((entry) => entry.message.method === "tools/call")).toBe(false);
    expect(readFileSync(store, "utf8")).toContain(ACCESS_INITIAL);
    expect(readFileSync(store, "utf8")).not.toContain(ACCESS_REFRESHED);
    await tui.waitForComposer(10_000);
    // The renewal is still open.
    expect(auth.refreshCancellations).toBe(0);

    // The retry waits for that renewal, which fx drops after its 30 s.
    await tui.sendText("Retry the protected MCP fixture.");
    await tui.waitForReplyAndTurnEnd("Retry ended.", 45_000);
    const waited = Date.now() - auth.firstRefreshStartedAt;
    expect(waited).toBeGreaterThan(29_000);
    expect(waited).toBeLessThan(40_000);
    expect(auth.refreshes).toBe(1);
    expect(auth.refreshCancellations).toBe(1);
    expect(auth.protectedToolCalls).toBe(0);
    const retried = gateway.requests.find((r) => r.body.includes('"toolCallId":"call_retry"'))?.body ?? "{}";
    expect(toolResultText(retried, "call_retry", "error-text")).toContain("couldn't be renewed because the sign-in server didn't answer");
    expect(readFileSync(store, "utf8")).toContain(ACCESS_INITIAL);
    await tui.waitForComposer(10_000);

    // The login was kept, so the next call renews it afresh.
    await tui.sendText("Call the protected MCP fixture again.");
    await tui.waitForText("Refresh recovery complete.", 20_000);
    expect(auth.refreshes).toBe(2);
    expect(auth.protectedToolCalls).toBe(1);
    expect(readFileSync(store, "utf8")).toContain(ACCESS_REFRESHED);
  }, 120_000);

  test("a pinned callback port is bound again for each of several sign-ins in a row", async () => {
    upstream = startModernMcpHttpFixture("json");
    auth = startAuthFixture(upstream.url);
    // This test plays the browser itself.
    const root = createRoot(auth, true, "http", auth.url, false);
    const callbackPort = unusedCallbackPort();
    const profilePath = join(root.home, ".fx", "mcp.json");
    const profile = JSON.parse(readFileSync(profilePath, "utf8"));
    profile.mcp.fixture.oauth.callback_port = callbackPort;
    writeFileSync(profilePath, JSON.stringify(profile));
    const env = v2Env(root);
    const attempts = 8;
    for (let attempt = 1; attempt <= attempts; attempt += 1) {
      rmSync(root.openLog, { force: true });
      const login = runFx(["mcp", "login", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      // A read can see the start of the URL before the opener wrote all of
      // its line, so wait for the whole line.
      expect(await waitForFileText(root.openLog, "\n", 10_000)).toBe(true);
      const authorization = await fetch(readFileSync(root.openLog, "utf8").trim(), { redirect: "manual" });
      const callback = authorization.headers.get("location");
      expect(callback).not.toBeNull();
      expect(new URL(callback!).port).toBe(String(callbackPort));
      expect((await fetch(callback!)).status).toBe(200);
      const done = await login;
      expect({ attempt, code: done.code, stderr: done.stderr }).toEqual({ attempt, code: 0, stderr: "" });
      expect(done.stdout).toContain("Signed in to fixture.");
      const logout = await runFx(["mcp", "logout", "fixture"], { cwd: root.workspace, env, timeoutMs: 20_000 });
      expect({ attempt, code: logout.code, stderr: logout.stderr }).toEqual({ attempt, code: 0, stderr: "" });
    }
    expect(auth.authorizationRequests).toBe(attempts);
    expect(auth.tokenExchanges).toBe(attempts);
  }, 120_000);
});
